# Capture

How Observer records the two tracks, and how to check that it does.

## How capture works

- **System audio**: a global stereo Core Audio process tap on a private
  aggregate device clocked by the default output device. The IO block only
  copies frames into a lock-free ring; resampling to 16 kHz mono and WAV
  writing happen on a writer queue. Observer's own process is not excluded from
  the tap: on macOS 27.2 a tap that excludes the process that owns the
  aggregate device never runs its IO block. Observer plays no audio, so the
  result is the same.
- **Microphone**: `AVAudioEngine` on the default input with the macOS 27
  `installAudioTap(onBus:bufferSize:format:tapProvider:)`.
- **Timeline**: every buffer carries a timestamp on a clock that keeps counting
  during sleep. Each track records its `startOffsetSeconds` from the session
  start, and any gap (device switch, sample-rate change, sleep, stall) is padded
  with silence, so frame *n* of either file is at `startOffsetSeconds + n/16000`.
- **Robustness**: default input/output changes, output sample-rate changes,
  engine configuration changes, sleep/wake and stalled sources rebuild the
  affected source and keep appending to the same file. Events go to
  `capture.log`.
- **Crash tolerance**: the WAV header is rewritten after every append (about
  every 100 ms) and the file is fsynced every 5 seconds, so a killed app leaves
  playable files. `capture-state.json` records the pid and track offsets. On
  the next launch the app finds sessions still marked `recorded: running`
  whose process is gone, repairs the WAV headers and marks them done
  ("recovered after interruption").
- **Permissions**: the app asks for the microphone only when you start a
  recording. System audio has no status API; an all-zero system track is
  reported as "system audio probably not permitted".

## Check that capture works

```sh
scripts/verify-capture.sh
```

`scripts/verify-capture.sh [seconds]` builds the app if needed, records for about 12 seconds while `say -v Satu`
speaks a Finnish phrase, and prints PASS or FAIL per track with a hint. The
first run shows the microphone and system-audio prompts; choose Allow.

`scripts/silent-capture-check.sh OUT [SECONDS] [PHRASE] [-- --store]` does the
same with the speakers muted (the process tap records before the volume is
applied) and restores the mute state afterwards. `OBSERVER_APP=DIR/Observer.app`
uses a bundle built with `scripts/build-app.sh DIR` instead of `build/`.

The self-test can also be run directly. Always start it with `open`, so macOS
attributes the permissions to Observer.app and not to your terminal:

```sh
open -n -W build/Observer.app --args --self-test --seconds 10 --out /tmp/obs-check [--no-prompt] [--store]
cat /tmp/obs-check/result.json
```

- `--no-prompt`: if microphone access is not yet decided, write
  `{"needsPermission": true, ...}` and exit without asking. (If the microphone
  is already decided, the system-audio tap is still created, and that can show
  the system-audio prompt once.)
- `--store`: record into a real session of the active profile under
  `$OBSERVER_HOME` (pass it with `open --env OBSERVER_HOME=...`).
