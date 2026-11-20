<img src="assets/icon.svg" width="64" height="64" alt="">

# Observer

A personal macOS menu bar app that records meetings as two tracks (your
microphone and the system audio), and later transcribes the Finnish speech,
summarises it with a local LLM and ingests the result into gbrain (a personal
knowledge-brain CLI), with one isolated gbrain installation per profile. All
inference runs on OpenAI-compatible endpoints you host. The one exception is
speaker diarization, which runs inside the app with Core ML.

The repository holds the Swift package: the capture module, the processing
pipeline (speaker diarization, transcription, summary, gbrain ingestion), the
`observer` CLI and the menu bar app.

## First run

1. Build the app and start the development speech-to-text server:

   ```sh
   scripts/build-app.sh               # -> build/Observer.app
   scripts/dev-stt-server.sh start    # http://127.0.0.1:8178/v1
   open build/Observer.app
   ```

   Observer lives in the menu bar (a waveform icon). It asks for nothing at
   launch. `observer doctor` (`swift run observer doctor`, or
   `.build/debug/observer doctor` after `swift build`) checks the endpoints,
   the gbrain binary, the diarization models and every profile's brain.
   The diarization models are not downloaded automatically. If doctor reports
   them missing, fetch them once (about 21 MB from Hugging Face) with
   `observer speakers models --download`; without them the other side of a
   meeting is transcribed as one speaker, "Muut".
2. **Allow Local Network access once.** The LLM gateway
   (`agentgateway.dokploy.internal`, a LAN address) is reached from inside the
   app bundle, so macOS's Local Network privacy applies to it; the CLI is not
   affected because Terminal already has it. If processing fails with "The
   Internet connection appears to be offline", or the panel says macOS blocked
   the local network, switch Observer on under System Settings › Privacy &
   Security › Local Network, then press Retry on the session.
3. **Record.** Click the icon, type an optional title and press *Start
   recording* (⌘R). The icon turns into a red dot with the elapsed time, and
   the panel shows a level meter per track. If the system meter stays empty for
   a few seconds, nothing is playing or system audio recording is not allowed.
   Press *Stop recording*: processing (diarization, transcription, summary,
   gbrain) starts in the background, one session at a time, with the stage and
   progress in the panel. Failures show the error and a retry button.
   Recordings and processing interrupted by a crash or Quit resume at the next
   launch (Quit also stops a running gbrain command, so no brain stays locked).
   **Wear headphones if you can.** Without them the microphone also hears the
   other side. Echo suppression removes that echo only when both tracks are
   recognised nearly word for word at the same moment, and it keeps anything
   it is unsure about, so some echo can remain in the transcript as your own
   words (see Processing pipeline).
4. **Results.** Each session row has *Open Summary*, *Open Transcript*, *Name
   Speakers…*, *Show in Finder* and *Retry Processing* in its ⋯ menu. The
   session window shows the summary, decisions, action items and open
   questions (written in Finnish, under English section headings) and the
   transcript. On the *Speakers* tab, naming a speaker saves
   their voice print in the profile, relabels the transcript and summary, and
   updates the gbrain page. The files are in
   `~/Library/Application Support/Observer/profiles/<profile>/sessions/` (see
   Layout below).
5. **Threads.** Copy a chat thread and press *Save as Thread* in the panel; it
   is summarised and saved to gbrain like a meeting.
6. **Profiles.** Settings › Profiles › *Add a profile*: a new brain created by
   Observer, or an existing gbrain (the folder that contains `.gbrain`).
   Profiles are isolated: separate sessions, voice prints and brain. Switch the
   active profile in the panel (not while recording). The same from the CLI:
   `observer profiles add work --name "Työ"` and `observer profiles use work`.
   Removing a profile keeps its folder `profiles/<id>/`; the id cannot be used
   again until that folder is moved away, so a new profile never inherits old
   sessions or voice prints.
7. **Query a profile's brain** (gbrain runs in the profile's isolated
   environment):

   ```sh
   observer brain --profile work -- query "mitä päätettiin julkaisusta?"
   observer brain --profile work -- search "Kuusamo"
   observer brain --profile work -- get meetings/2026-11-20-viikkopalaveri-3fa9c1
   ```

Settings › Health runs the doctor checks (speech-to-text server, LLM gateway,
gbrain, the active brain, diarization models, microphone permission, system
audio). Settings › General has *Launch at login* and *Notify when processing
finishes*; both are off, and macOS registers or asks only when you switch them
on.

To review the UI without clicking, render it off-screen with sample data:

```sh
build/Observer.app/Contents/MacOS/Observer --render-snapshots /tmp/observer-snapshots
```

This writes PNGs of the panel (idle, recording, processing, failed, microphone
denied), each Settings section and a session window's tabs, in light and dark.
It draws an off-screen `NSHostingView`; `--renderer image` uses SwiftUI's
`ImageRenderer` instead, which shows text fields, menus and toggles as
placeholders on macOS.

## Layout

| Path | What |
| --- | --- |
| `Sources/ObserverCore` | Configuration, profiles, session store, processing pipeline (no UI frameworks) |
| `Sources/ObserverCore/Resources/llm` | LLM prompts and schema (copies of `eval/llm`; a test keeps them identical) |
| `Sources/ObserverDiarization` | FluidAudio-backed diarizer (`LocalSpeakerDiarizer`) and its model store |
| `Sources/ObserverCapture` | `MeetingRecorder`: mic + system audio to 16 kHz mono WAV, crash recovery |
| `Sources/ObserverUI` | The app's view models (testable, with fakes), SwiftUI views and the snapshot renderer |
| `Sources/ObserverApp` | Menu bar app entry point (`Observer.app`), the headless `--self-test`, `--resource-check`, `--diarization-check` and `--render-snapshots` |
| `Sources/observer` | CLI: `profiles`, `sessions`, `process`, `speakers`, `import-audio`, `capture-text`, `brain`, `config`, `doctor` |
| `scripts/build-app.sh` | Release build, bundle and signing |
| `scripts/verify-capture.sh` | Morning check of both tracks (plays sound) |
| `scripts/silent-capture-check.sh` | Capture check with the speakers muted |
| `scripts/dev-stt-server.sh` | Local Finnish speech-to-text server for development |

Data lives in `~/Library/Application Support/Observer/`, or in `$OBSERVER_HOME`:

```
config.json
app-preferences.json                                          app-only toggles (notifications), last system-audio result
models/diarization/speaker-diarization/                      diarization models (shared, not user data)
profiles/<profile>/gbrain/                                  default GBRAIN_HOME of the profile
profiles/<profile>/voiceprints/voiceprints.json             named voices of this profile only
profiles/<profile>/sessions/<yyyyMMdd-HHmmss>-<kind>-<id>/
    meta.json  mic.wav  system.wav  capture.log  capture-state.json   recording
    source.txt                                                        text sessions
    speaker-ranges.json                                               optional, hand-made speaker ranges
    diarization.json                                                  speakers found in system.wav
    transcript.json  transcript.md                                    transcribed
    notes.json  summary.md                                            summarized
    page.md  ingest.json                                              ingested
locks/gbrain-<hash>.lock                                     serialises gbrain calls per brain
locks/pipeline.lock                                          one pipeline run at a time (app and CLI)
```

While a track is being transcribed, the request body (a copy of the audio) is
staged next to it in the session folder as `.stt-upload-*.multipart` and
removed afterwards; a run removes any left by a crash.

## Build and test

Requires macOS 27 and Xcode 27 (Swift 6.4).

```sh
swift build
OBSERVER_HOME=/tmp/observer-dev TMPDIR=/tmp/observer-dev-tmp swift test
scripts/build-app.sh            # -> build/Observer.app, signed with "Apple Development"
codesign --verify --deep --strict build/Observer.app
```

The tests never touch `~/Library/Application Support/Observer` or `~/.gbrain`:
gbrain is replaced by a fake script, and the model-backed diarizer test is
opt-in through environment variables.

`build-app.sh` signs with `OBSERVER_SIGN_IDENTITY` (default `Apple Development`)
and bundle id `dev.ture.observer`. macOS ties the microphone and system-audio
grants to that pair, so keep both unchanged.

## Check that capture works

```sh
scripts/verify-capture.sh
```

It builds the app if needed, records for about 12 seconds while `say -v Satu`
speaks a Finnish phrase, and prints PASS or FAIL per track with a hint. The
first run shows the microphone and system-audio prompts; choose Allow.

`scripts/silent-capture-check.sh OUT [SECONDS] [PHRASE] [-- --store]` does the
same with the speakers muted (the process tap records before the volume is
applied) and restores the mute state afterwards.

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

## CLI

```sh
swift run observer profiles list | use <id> | remove <id>
swift run observer profiles add <id> [--name N] [--gbrain-home PATH] [--unmanaged]
    [--provider-base-url URL] [--provider-key-file F] [--embedding-model M] [--embedding-dimensions N]
swift run observer profiles set <id> <key> <value>
swift run observer sessions list [--profile <id>]
swift run observer sessions show <session> [--profile <id>]
swift run observer import-audio --mic F --system F [--title T] [--started-at ISO8601] [--profile <id>]
swift run observer capture-text --kind slackThread|note [--title T] (--file F | --stdin | --clipboard)
swift run observer process <session> [--profile <id>] [--from transcribed|summarized|ingested]
swift run observer speakers list <session> [--profile <id>]
swift run observer speakers name <session> <number> "<Name>" [--profile <id>]
swift run observer speakers voiceprints | forget <id-or-name> [--profile <id>]
swift run observer speakers models [--download]
swift run observer brain [--profile <id>] -- <gbrain arguments>
swift run observer config show | set <key> <value>
swift run observer doctor [--deep]
```

A session can be named by its full id, `latest`, or a unique part of the id.

There is no `record` command on purpose: a recording started from a terminal
would have its permissions attributed to the terminal app.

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

## Processing pipeline

`observer process` runs the stages that are not done yet, in order, and
records each stage's state (`pending`, `running`, `done`, `failed` with the
error) in `meta.json`. A finished session is left alone; a failed stage runs
again on the next call; `--from` forces a stage and the ones after it. Only one
pipeline runs at a time, across the app and the CLI (`locks/pipeline.lock`):
the model servers take one request at a time, and two runs must not work on
the same session. A run that had to wait reloads the session and skips what
the other finished.

1. **transcribed** (meetings): first the system track is diarized (see
   [Speakers](#speakers)). Then each track goes to the speech-to-text endpoint
   (`stt.baseURL`, OpenAI `POST /audio/transcriptions`, `verbose_json`;
   a text-only answer becomes one segment). Times are shifted by the track's
   start offset. The microphone is labelled with `userDisplayName` (default
   "Minä"), system audio "Muut". Echo suppression removes the other
   participants' words that the microphone picked up from the speakers. It
   needs both text and timing evidence: at least four words in a row that
   match the system track at about the same moment (or a whole system
   utterance of three or more words), or, for a microphone segment of one to
   three words, an identical system segment with the same start and end. So a
   reply such as "joo" or "se on niin" during or after the other side's turn
   is kept. Removed text is listed under `dropped` in `transcript.json`.
   Speech the user repeats word for word while the other person says it is
   removed too, and echo that the recogniser hears differently on the two
   tracks stays in the transcript. With
   speaker ranges (from diarization, or a hand-made `speaker-ranges.json`,
   which takes precedence and skips diarization) the track is cut into those
   ranges (file time, seconds) and each range is transcribed on its own and
   labelled with its speaker.
   `transcript.md` uses gbrain's anchor format, `**Name** (HH:MM:SS): text`.
2. **summarized**: the LLM (`llm.*`, thinking off, strict JSON schema) writes
   Finnish notes: summary, decisions, action items, open questions, people and
   topics, resolving relative dates against the meeting date. Empty sections
   are left out of `summary.md` and the page, and "none" placeholders from the
   model are dropped. Transcripts over
   about 25,000 words, and any answer that is cut off or not valid JSON, go
   through map-reduce. Text sessions use the thread prompt.
3. **ingested**: the page is put into the profile's gbrain
   (`put --force`, then `embed --stale`, and for meetings
   `extract timeline --from-meetings`). Meeting pages are `type: meeting`
   under `meetings/`, saved threads `type: slack` under `slack/saved/`, notes
   `type: note` under `notes/`. The slug is stored in `meta.json` on the first
   ingestion, so re-ingesting updates the same page.

## Speakers

Before transcription, the system track of a meeting is diarized on this
machine (FluidAudio's offline pyannote community-1 pipeline on Core ML, about
300 times faster than real time). The result goes to `diarization.json`:
speaker turns, per-speaker embeddings, the speech-to-text ranges planned from
the turns (same-speaker turns merged, at most 28 s each) and each speaker's
voice-print similarities. Speakers are labelled "Puhuja 1..N" in order of
first appearance, or with a name when their voice matches a voice print of
the session's profile (cosine similarity at least `diarization.matchThreshold`,
0.75, and at least 8 s of speech). The microphone track is always the user.

Diarization never fails a session. If it fails (for example missing models),
finds no speech or finds one speaker, the system track is transcribed whole,
labelled "Muut" (or the matching voice print's name for a single speaker), and
a warning is printed and kept in the stage note and in `diarization.json`.
A later run reuses `diarization.json` (so names survive `--from transcribed`)
and only re-matches voice prints; delete the file to diarize again.

```sh
observer speakers list latest
observer speakers name latest 2 "Aino Virtanen"
observer process latest          # updates the gbrain page
```

`speakers name` enrols (or, for an existing name, reinforces) a voice print in
the session's profile when the speaker has at least
`diarization.minimumEnrolSeconds` (20 s) of speech, relabels the speaker in
`transcript.json`/`.md`, replaces "Puhuja N" in `notes.json`/`summary.md`,
re-renders `page.md` and sets `ingested` back to pending. Later meetings of
the same profile then recognise the voice. Voice prints are kept per profile in
`profiles/<id>/voiceprints/` and are never read for another profile.

The models (about 21 MB) are loaded from `models/diarization/` under the data
root, shared by all profiles. They are downloaded from Hugging Face only when
you run `observer speakers models --download`; that is the only network access
diarization makes. With `diarization.autoDownload` set to true (default false)
the first meeting processed downloads them instead. Settings:
`diarization.enabled` (default true), `diarization.modelDirectory`,
`diarization.autoDownload`, `diarization.matchThreshold`,
`diarization.minimumMatchSeconds`, `diarization.minimumEnrolSeconds`
(`observer config set diarization.enabled false`). The CLI prints FluidAudio's
`[Profiling]` timing lines on stderr; they are harmless.

Known limits: interjections shorter than about 1.5 s are mostly not
attributed and may not be transcribed; a participant with only about 10 s of
speech can be merged into another speaker; similar synthetic voices can merge,
and one real speaker is occasionally split in two.

`Observer.app --diarization-check --audio FILE --out REPORT` diarizes a file
from inside the signed bundle (with `$OBSERVER_HOME`'s settings).

## Licences and attribution

- [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.4, Apache-2.0
  (includes fastcluster, BSD, and VBx, Apache-2.0).
- Speaker diarization models from
  [FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml)
  (pyannote community-1 segmentation, WeSpeaker embedding and PLDA), licensed
  CC-BY-4.0.
- [swift-argument-parser](https://github.com/apple/swift-argument-parser), Apache-2.0.

## gbrain profiles

Every gbrain call starts from an empty environment holding only `HOME`,
`PATH`, `TMPDIR`, `LANG`, `GBRAIN_HOME` (the parent of the `.gbrain` data
directory), `GBRAIN_COORDINATION_HOME`, the switches that turn off update
checks and autopilot, and the provider URL and key (`OLLAMA_BASE_URL`,
`OLLAMA_API_KEY`, read from the key file at that moment). It runs in the
profile's gbrain home with default signal handling. Calls for one brain are
serialised, also across the app and the CLI.

A brain is **managed** when Observer creates it: on first ingestion it runs
`gbrain init` (PGLite, `ollama:<embeddingModel>` at `embeddingDimensions`,
default qwen3-embedding-4b at 2560 through the `llm` endpoint), applies the
migrations without the autopilot job, and turns off self-upgrade, automatic
upkeep and the conversation archive. A marker file `.observer-brain.json` in
the gbrain home records this. A gbrain home that already holds a `.gbrain`
without the marker, or a profile added with `--unmanaged`, is **unmanaged**:
Observer never initialises or migrates it and only puts pages, embeds and
extracts. For such a brain `OLLAMA_BASE_URL` is passed only when the profile
sets `providerBaseURL`, so the brain's own provider setting applies (an
existing brain with 1024-dimension vectors must not get the raw gateway).
Pages carry `facts_backstop: false` unless the profile sets `factsBackstop`
to true.

Two profiles can never share a brain. Their gbrain homes are compared after
resolving symlinks and ignoring letter case, so another spelling of the same
folder is rejected, and the marker names the profile that created the brain:
Observer refuses to write a brain whose marker names another profile.

`observer brain -- <args>` runs any other gbrain command the same way, for
example `observer brain -- search-exact "Kuusamo" --json`.

## Development servers

`scripts/dev-stt-server.sh start|stop|status` runs a local Finnish
speech-to-text server on `http://127.0.0.1:8178/v1` (whisper.cpp with the
Finnish-NLP large-v3 model behind `eval/stt/serve/openai_adapter.py`). The
summariser uses the LLM endpoint in `llm.baseURL`. `observer doctor` checks
both, the prompts, the gbrain binary and every profile's brain.
