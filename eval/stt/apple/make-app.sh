#!/usr/bin/env bash
# Wraps the built apple-stt binary in a minimal app bundle so that macOS (TCC) treats it as
# its own "responsible process" for the speech-recognition permission. Needed only for the
# sfspeech engine (SFSpeechRecognizer): run from a terminal or an agent host, the
# permission request is attributed to that host app, which has no
# NSSpeechRecognitionUsageDescription, and the process is killed. SpeechAnalyzer +
# DictationTranscriber needs no permission at all.
#
# Usage:
#   ./make-app.sh                                   # builds .build/AppleSTT.app
#   open -W .build/AppleSTT.app --args authorize    # click "Allow" in the dialog once
#   open -W .build/AppleSTT.app --args transcribe --engine sfspeech ... (absolute paths;
#     stdout goes nowhere, so read the output files)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
swift build -c release --package-path "$here" --scratch-path "$here/.build"
app="$here/.build/AppleSTT.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$here/.build/release/apple-stt" "$app/Contents/MacOS/apple-stt"
cp "$here/Sources/apple-stt/Info.plist" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string apple-stt" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :LSBackgroundOnly bool true" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "$app"
