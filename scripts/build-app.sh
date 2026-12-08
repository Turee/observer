#!/bin/sh
# Builds Observer.app: release build of the ObserverApp target, bundle assembly
# and code signing.
#
# macOS keys the microphone and system-audio grants to the pair
# (bundle id dev.ture.observer, signing identity). Do not change either, or
# the user has to grant access again.
#
# Usage: scripts/build-app.sh [output-dir]   (default: <repo>/build)
# Env:   OBSERVER_SIGN_IDENTITY   signing identity (default: "Apple Development"; "-" signs ad hoc)
#        OBSERVER_VERSION         version shown in the app (default: the latest release)
set -eu

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$repo/build}"
app="$out/Observer.app"
identity="${OBSERVER_SIGN_IDENTITY:-Apple Development}"
bundle_id="dev.ture.observer"

cd "$repo"
swift build -c release --product ObserverApp
bin="$(swift build -c release --show-bin-path)/ObserverApp"
[ -x "$bin" ] || { echo "error: $bin was not built" >&2; exit 1; }

# release-please rewrites the default on this line to the latest release.
version="${OBSERVER_VERSION:-0.2.0}" # x-release-please-version
build_number="$(git -C "$repo" rev-list --count HEAD 2>/dev/null || echo 1)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/Observer"

# SwiftPM resource bundles: ObserverCore's (LLM prompts and schema) and
# ObserverAgent's (the reviewer's and the review chat's prompts). They go in
# Contents/Resources, where PromptLibrary and ReviewPrompts look for them
# (SwiftPM's Bundle.module would look in the bundle root, which codesign
# rejects as unsealed content). Each is signed with the same identity first,
# inside-out.
for name in Observer_ObserverCore Observer_ObserverAgent; do
    resources="$(dirname "$bin")/$name.bundle"
    [ -d "$resources" ] || { echo "error: $resources was not built" >&2; exit 1; }
    cp -R "$resources" "$app/Contents/Resources/"
    codesign --force --sign "$identity" --timestamp=none "$app/Contents/Resources/$name.bundle"
done

# The app icon (assets/icon.svg rendered by scripts/make-icon.sh).
cp "$repo/assets/Observer.icns" "$app/Contents/Resources/Observer.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>$bundle_id</string>
	<key>CFBundleName</key>
	<string>Observer</string>
	<key>CFBundleDisplayName</key>
	<string>Observer</string>
	<key>CFBundleExecutable</key>
	<string>Observer</string>
	<key>CFBundleIconFile</key>
	<string>Observer</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleShortVersionString</key>
	<string>$version</string>
	<key>CFBundleVersion</key>
	<string>$build_number</string>
	<key>LSMinimumSystemVersion</key>
	<string>27.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSMicrophoneUsageDescription</key>
	<string>Observer records your microphone so your side of a meeting can be transcribed locally.</string>
	<key>NSAudioCaptureUsageDescription</key>
	<string>Observer records system audio so the other participants in a meeting can be transcribed locally.</string>
	<key>NSLocalNetworkUsageDescription</key>
	<string>Observer sends transcripts to the language model server you configured on your local network. Nothing leaves your network.</string>
	<key>NSAppTransportSecurity</key>
	<dict>
		<key>NSAllowsArbitraryLoads</key>
		<true/>
	</dict>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist" >/dev/null
# NSAllowsArbitraryLoads: the speech-to-text and LLM endpoints are user-configured
# and usually plain http on this machine or the LAN (for example
# http://127.0.0.1:11434/v1); App Transport Security would block
# them inside the bundle. The app connects to nothing but the configured endpoints.

# No hardened runtime, matching the capture probe (a hardened runtime would also
# need the com.apple.security.device.audio-input entitlement).
codesign --force --sign "$identity" --identifier "$bundle_id" --timestamp=none "$app"
codesign --verify --deep --strict --verbose=2 "$app"
codesign -dv --verbose=2 "$app" 2>&1 | grep -E '^(Identifier|Authority|TeamIdentifier)=' | head -3
echo "built $app"
