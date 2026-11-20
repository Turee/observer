#!/bin/sh
# Morning capture check: records the microphone and system audio with the real
# Observer.app for about 12 seconds while a Finnish phrase plays, then prints
# PASS or FAIL per track.
#
# This PLAYS SOUND through the speakers and may show the microphone and
# system-audio permission prompts (answer "Allow"). Run it yourself, at the Mac.
#
# Usage: scripts/verify-capture.sh [seconds]
set -eu

repo="$(cd "$(dirname "$0")/.." && pwd)"
app="$repo/build/Observer.app"
exe="$app/Contents/MacOS/Observer"
seconds="${1:-12}"
phrase="Hyvää huomenta. Tämä on Observerin äänitesti. Kokous alkaa kello kymmenen, ja asialistalla on kolme kohtaa."

# Build when the bundle is missing or older than any source file.
if [ ! -x "$exe" ] || [ -n "$(find "$repo/Sources" "$repo/Package.swift" -newer "$exe" -print -quit)" ]; then
    echo "building Observer.app..."
    "$repo/scripts/build-app.sh" >/dev/null
fi

out="$(mktemp -d "${TMPDIR:-/tmp}/observer-verify.XXXXXX")"
echo "self-test output: $out"
echo "If macOS asks for microphone or system audio access, choose Allow."

# Start through LaunchServices (`open`) so macOS attributes the permissions to
# Observer.app rather than to this terminal. -n starts a fresh instance even if
# another Observer is running.
open -n -W "$app" --args --self-test --seconds "$seconds" --out "$out" &
open_pid=$!

# Wait (up to 3 minutes, to leave time for the permission prompts) until both
# tracks are capturing, then play the phrase twice.
waited=0
while [ "$waited" -lt 180 ]; do
    if [ -f "$out/capture.log" ] && grep -q "system: first audio" "$out/capture.log" \
        && { grep -q "mic: first audio" "$out/capture.log" || grep -q "microphone permission denied" "$out/capture.log"; }; then
        break
    fi
    if [ -f "$out/result.json" ] || ! kill -0 "$open_pid" 2>/dev/null; then
        break
    fi
    sleep 1
    waited=$((waited + 1))
done

if [ ! -f "$out/result.json" ]; then
    sleep 1
    say -v Satu "$phrase" || say "$phrase" || true
    sleep 1
    say -v Satu "$phrase" || true
fi
wait "$open_pid" || true

result="$out/result.json"
if [ ! -f "$result" ]; then
    echo "FAIL  no result.json was written. See $out/capture.log (if any) and Console.app for Observer."
    exit 1
fi

value() { plutil -extract "$1" raw -o - "$result" 2>/dev/null || echo ""; }

failures=0
mic_auth="$(value microphoneAuthorizationAfter)"
[ -n "$mic_auth" ] || mic_auth="$(value microphoneAuthorization)"

# Microphone
mic_frames="$(value tracks.mic.frames)"
mic_silent="$(value tracks.mic.silent)"
mic_peak="$(value tracks.mic.peak)"
if [ "$mic_auth" != "granted" ]; then
    echo "FAIL  mic: microphone permission is '$mic_auth'."
    echo "      Hint: System Settings > Privacy & Security > Microphone: enable Observer, then rerun."
    failures=$((failures + 1))
elif [ -z "$mic_frames" ] || [ "$mic_frames" = "0" ]; then
    echo "FAIL  mic: no audio frames were recorded."
    echo "      Hint: check the default input device in System Settings > Sound > Input, and $out/capture.log."
    failures=$((failures + 1))
elif [ "$mic_silent" = "true" ]; then
    echo "FAIL  mic: recorded $mic_frames frames but they are silent (peak $mic_peak)."
    echo "      Hint: the input may be muted or the wrong device; the phrase should reach the mic from the speakers."
    failures=$((failures + 1))
else
    echo "PASS  mic: $mic_frames frames, peak $mic_peak, rms $(value tracks.mic.rms)"
fi

# System audio
sys_frames="$(value tracks.system.frames)"
sys_zero="$(value tracks.system.allZero)"
sys_silent="$(value tracks.system.silent)"
sys_peak="$(value tracks.system.peak)"
if [ -z "$sys_frames" ] || [ "$sys_frames" = "0" ]; then
    echo "FAIL  system: no system audio frames were recorded."
    echo "      Hint: see $out/capture.log for the tap error; replugging or switching the output device can help."
    failures=$((failures + 1))
elif [ "$sys_zero" = "true" ]; then
    echo "FAIL  system: every sample is zero: system audio is probably not permitted."
    echo "      Hint: System Settings > Privacy & Security > Screen & System Audio Recording >"
    echo "            System Audio Recording Only: enable Observer, then rerun."
    failures=$((failures + 1))
elif [ "$sys_silent" = "true" ]; then
    echo "FAIL  system: captured audio but almost silent (peak $sys_peak)."
    echo "      Hint: the phrase may not have played: check that 'say -v Satu' works and the output is not muted."
    failures=$((failures + 1))
else
    echo "PASS  system: $sys_frames frames, peak $sys_peak, rms $(value tracks.system.rms)"
fi

echo "details: $result and $out/capture.log (recordings: mic.wav, system.wav)"
[ "$failures" -eq 0 ]
