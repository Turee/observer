<img src="assets/icon.svg" width="64" height="64" alt="">

# Observer

A personal macOS menu bar app that records meetings as two tracks (your
microphone and the system audio), and later transcribes the Finnish speech,
summarises it with a local LLM and writes the result as a page to a memory
engine. The engine included is gbrain (a personal knowledge brain, `gbrain
serve --http`), one server per profile; others can be added (see [Adding a
memory engine](#adding-a-memory-engine)). All inference runs on
OpenAI-compatible endpoints you host. The one
exception is speaker diarization, which runs inside the app with Core ML.

The repository holds the Swift package: the capture module, the processing
pipeline (speaker diarization, transcription, summary, writing the page to
gbrain), the `observer` CLI and the menu bar app.

## First run

1. Build the app and start the development speech-to-text server:

   ```sh
   scripts/build-app.sh               # -> build/Observer.app
   scripts/dev-stt-server.sh start    # http://127.0.0.1:8178/v1
   open build/Observer.app
   ```

   Observer lives in the menu bar (an eye with three stalks). It asks for nothing at
   launch. `observer doctor` (`swift run observer doctor`, or
   `.build/debug/observer doctor` after `swift build`) checks the chat and
   speech-to-text providers, the diarization models and every profile's
   gbrain connection.
   The diarization models are not downloaded automatically. If doctor reports
   them missing, fetch them once (about 21 MB from Hugging Face) with
   `observer speakers models --download`; without them the other side of a
   meeting is transcribed as one speaker, "Muut".
2. **Allow Local Network access once, if an endpoint is on your LAN.** The
   default LLM endpoint is `http://127.0.0.1:11434/v1` and needs nothing. An
   endpoint on another machine in your network is reached from inside the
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
   launch.
   **Wear headphones if you can.** Without them the microphone also hears the
   other side. Echo suppression removes that echo only when both tracks are
   recognised nearly word for word at the same moment, and it keeps anything
   it is unsure about, so some echo can remain in the transcript as your own
   words (see Processing pipeline).
4. **Results.** Each session row has *Open Summary*, *Open Transcript*, *Name
   Speakers…*, *Open Review Chat*, *Show in Finder*, *Retry Processing*,
   *Delete Review Chat…* and *Delete Session…* in its ⋯ menu. *Delete
   Session…* asks in the row, then moves the session's folder (recording,
   transcript, summary, review and chat) to the Trash; the page it sent to
   gbrain, voice prints enrolled from it and glossary terms learned from it
   stay. A session cannot be deleted while it is recorded or processed. The
   session window shows the summary, decisions, action items and open
   questions (written in English, under English section headings) and the
   transcript. On the *Speakers* tab each speaker has up to three audio samples
   to play, so you can tell who it is by ear; naming a speaker saves
   their voice print in the profile, relabels the transcript and summary, and
   updates the gbrain page. The *Review* tab is the meeting's review chat
   (see [The review chat](#the-review-chat)). The files are in
   `~/Library/Application Support/Observer/profiles/<profile>/sessions/` (see
   Layout below).
5. **Threads.** Copy a chat thread and press *Save as Thread* in the panel; it
   is summarised and saved to gbrain like a meeting. An image (a screenshot of
   a thread or a document, a diagram, a photo of a whiteboard) is saved the
   same way: when the clipboard holds one, the panel offers *Save Image…*,
   which opens a window with a preview, an optional title and an optional note
   for context (what the screenshot shows, who is in the thread, what to pay
   attention to). From the CLI: `observer capture-text --image F --note "…"`.
   Its text is recognised on this Mac, the chat model puts it in order and
   describes what is not text, and the result is summarised like a pasted
   thread (see [Saved images](#saved-images)). The panel looks only at the
   clipboard's list of types; the text or image itself is read when you click,
   so opening the panel never shows macOS's pasteboard alert. With both text
   and an image on the clipboard, each has its own row and either can be saved.
6. **Profiles.** Settings › Profiles › *Add a profile*: a name, and
   optionally the memory engine's settings: for gbrain the server URL and
   credentials file (see [gbrain](#gbrain)). With more than one engine in the
   build, the form also offers the engine. Profiles are isolated: separate
   sessions, voice prints and memory engine connection. Switch the active profile in the panel (not while
   recording). The same from the CLI: `observer profiles add work --name "Työ"
   --gbrain-url http://127.0.0.1:7433 --gbrain-credentials ~/.config/observer/work-gbrain.json`
   and `observer profiles use work`. Removing a profile keeps its folder
   `profiles/<id>/`; the id cannot be used again until that folder is moved
   away, so a new profile never inherits old sessions or voice prints.
7. **Search and query** happen in gbrain itself (its own CLI, MCP clients or
   agents). Observer only writes pages.

**Questions about a transcript.** When a meeting's review asks something,
its row says *Needs your answers* with the time it will be summarised and sent
to gbrain anyway, the menu bar icon turns into a question mark bubble and the
panel's header names the meeting; there is no sound and no notification.
*Answer in the review chat* (or a double-click on the row) opens the session
window on its *Review* tab. A meeting that no longer waits but still has open
questions says *Questions open*. The app sends a waiting meeting on by itself
when its time is up: at launch, at the deadline (looked at again at least
every ten minutes) and after the Mac wakes.

Settings › Health runs the doctor checks (speech-to-text server, LLM gateway,
every profile's gbrain server, diarization models, microphone permission,
system audio). Settings › General has *Launch at login* and *Notify when processing
finishes*; both are off, and macOS registers or asks only when you switch them
on. It also has *Transcript review*: the review on or off (`review.enabled`)
and *Wait for answers* (`review.autoIngestHours`: do not wait, or 1 to 48
hours; 8 by default).

To review the UI without clicking, render it off-screen with sample data:

```sh
build/Observer.app/Contents/MacOS/Observer --render-snapshots /tmp/observer-snapshots
```

This writes PNGs of the panel (idle, recording, processing, failed, a meeting
that needs answers, microphone denied, an image on the clipboard, text and an
image on the clipboard), each Settings section, the *Save Image* window (filled
in, empty, no image) and a session window's tabs, including the review chat (an
answer typed, a reply streaming, a reply that failed) and a thread saved from
an image (read, and being read), in light and dark. From a source checkout,
`swift build && .build/debug/ObserverApp --render-snapshots DIR` does the same.
It draws an off-screen `NSHostingView`; `--renderer image` uses SwiftUI's
`ImageRenderer` instead, which shows text fields, menus and toggles as
placeholders on macOS.

## Layout

| Path | What |
| --- | --- |
| `Sources/ObserverCore` | Configuration, profiles, session store, processing pipeline, and the ports the adapters implement (`SpeechTranscribing`, `ChatCompleting`, `BrainBackend` and `BrainEngine`, `InferenceProvider` and `SpeechProvider`, `SpeakerDiarizing`, `TranscriptReviewing`, `TextRecognizing`, `ImageReading`); `BrainEngines`, the registry that routes each profile to its memory engine, and `ProviderRegistry` and `SpeechProviders`, the inference provider registries; no UI frameworks, no adapter |
| `Sources/ObserverCore/Resources/llm` | LLM prompts and schema (copies of `eval/llm`; a test keeps them identical) |
| `Sources/ObserverGbrain` | The gbrain memory engine (`GbrainBackend`): its settings and their checks, server client, page writer, search and connection check |
| `Sources/ObserverOpenAI` | The OpenAI-compatible inference providers (`OpenAIChatProvider`, `OpenAISpeechProvider`): `STTClient`, `ChatClient`, the image reader (`ChatImageReader`), the chat model as a FoundationModels language model (`GatewayLanguageModel`) and the endpoint check |
| `Sources/ObserverVision` | Text recognition in a saved image with Apple Vision, on this Mac (`VisionTextRecognizer`) |
| `Sources/ObserverDiarization` | FluidAudio-backed diarizer (`LocalSpeakerDiarizer`) and its model store |
| `Sources/ObserverCapture` | `MeetingRecorder`: mic + system audio to 16 kHz mono WAV, crash recovery |
| `Sources/ObserverUI` | The app's view models (testable, with fakes), SwiftUI views (the panel, Settings, session windows, the *Save Image* window) and the snapshot renderer |
| `Sources/ObserverApp` | Menu bar app entry point (`Observer.app`), the headless `--self-test`, `--resource-check`, `--diarization-check` and `--render-snapshots` |
| `Sources/ObserverAgent` | The transcript reviewer and the review chat, on any FoundationModels language model; `ChatProvider` and its registry `ChatProviders` |
| `Sources/ObserverAgent/Resources/review` | The reviewer's and the chat's prompts |
| `Sources/ObserverLive` | The composition root: the registered memory engines (`LiveBrain.swift`) and inference providers (`LiveInference.swift`), pipeline services, reviewer and review chat, wired from the adapters |
| `Sources/observer` | CLI: `profiles`, `sessions`, `process`, `review`, `chat`, `speakers`, `import-audio`, `capture-text`, `config`, `doctor` |
| `Tests/ObserverTestSupport` | Fakes and fixtures the test targets share |
| `Tests/ObserverOpenAITestSupport` | `ScriptedTransport`, the chat stream fake the agent and OpenAI tests share |
| `eval/review` | The review evaluation (synthetic meetings, a fake gbrain, the real chat model) |
| `scripts/build-app.sh` | Release build, bundle and signing (`[output-dir]`, default `build/`) |
| `scripts/verify-capture.sh` | Morning check of both tracks (plays sound) |
| `scripts/silent-capture-check.sh` | Capture check with the speakers muted |
| `scripts/dev-stt-server.sh` | Local Finnish speech-to-text server for development |
| `scripts/dev-gbrain-server.sh` | Throwaway local gbrain server for development |

Data lives in `~/Library/Application Support/Observer/`, or in `$OBSERVER_HOME`:

```
config.json
app-preferences.json                                          app-only toggles (notifications), last system-audio result
models/diarization/speaker-diarization/                      diarization models (shared, not user data)
profiles/<profile>/voiceprints/voiceprints.json             named voices of this profile only
profiles/<profile>/glossary.json                             corrected terms of this profile only (wrong -> right)
profiles/<profile>/sessions/<yyyyMMdd-HHmmss>-<kind>-<id>/
    meta.json  mic.wav  system.wav  capture.log  capture-state.json   recording
    source.txt                                                        text sessions (from an image: written by transcribed)
    source.png  source-note.txt                                       a text session saved from an image, and the user's note
    source-ocr.txt                                                    the text recognised in source.png (transcribed)
    speaker-ranges.json                                               optional, hand-made speaker ranges
    diarization.json                                                  speakers found in system.wav
    transcript.json  transcript.md                                    transcribed
    review.json  transcript.transcribed.json                          reviewed (the copy: before the first correction)
    review-chat.json                                                  the review chat (messages and the model's context)
    notes.json  summary.md                                            summarized
    page.md  ingest.json                                              ingested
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

The tests never touch `~/Library/Application Support/Observer`, `~/.gbrain` or
any gbrain server: the server is replaced by an in-memory fake that speaks the
same HTTP contract, and the model-backed diarizer test is opt-in through
environment variables. The tests that run Apple Vision's text recognition are
opt-in too (`OBSERVER_VISION_TESTS=1`), because Vision can take tens of
seconds to start after an idle period. One more opt-in test writes, reads back and rewrites a
page on a real throwaway server (never a brain you care about):

```sh
OBSERVER_LIVE_GBRAIN_URL=http://127.0.0.1:7533 \
OBSERVER_LIVE_GBRAIN_CREDENTIALS="$HOME/Library/Application Support/Observer/dev-gbrain/observer.json" \
OBSERVER_HOME=/tmp/observer-dev swift test --filter GbrainLive
```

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

## CLI

```sh
swift run observer profiles list | use <id> | remove <id>
swift run observer profiles add <id> [--name N] [--engine KIND] [--setting KEY=VALUE ...]
swift run observer profiles set <id> [--name N] [--engine KIND] [--setting KEY=VALUE ...]
swift run observer profiles set <id> <name|engine|KEY> <value>
swift run observer profiles add|set <id> [--gbrain-url URL --gbrain-credentials FILE]   # gbrain's settings, as before
swift run observer profiles check [<id>]
swift run observer sessions list [--profile <id>]
swift run observer sessions show <session> [--profile <id>]
swift run observer sessions delete <session> [--yes] [--permanently] [--profile <id>]
swift run observer import-audio --mic F --system F [--title T] [--started-at ISO8601] [--profile <id>]
swift run observer capture-text --kind slackThread|note [--title T] (--file F | --stdin | --clipboard)
swift run observer capture-text --kind slackThread|note [--title T] (--image F | --clipboard-image) [--note "<note>"]
swift run observer process <session> [--profile <id>] [--from transcribed|reviewed|summarized|ingested]
swift run observer review <session> [--send | --dry-run] [--profile <id>]
swift run observer chat <session> [-m "<message>" | --delete] [--profile <id>]
swift run observer speakers list <session> [--profile <id>]
swift run observer speakers name <session> <number> "<Name>" [--profile <id>]
swift run observer speakers voiceprints | forget <id-or-name> [--profile <id>]
swift run observer speakers models [--download]
swift run observer config show | set <key> <value>
swift run observer doctor [--timeout S]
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
   For a text session saved from an image, `transcribed` reads the image
   into `source.txt` (see [Saved images](#saved-images)); for other text
   sessions it does nothing.
2. **reviewed** (meetings): see [Transcript review](#transcript-review).
   While the review waits for answers, `reviewed` is `blocked` and the later
   stages wait; `observer process` says so and exits 0.
3. **summarized**: the LLM (`llm.*`, thinking off, strict JSON schema) writes
   English notes from the Finnish transcript (names and terms kept as spoken):
   summary, decisions, action items, open questions, people and
   topics, resolving relative dates against the meeting date. Empty sections
   are left out of `summary.md` and the page, and "none" placeholders from the
   model are dropped. Transcripts over
   about 25,000 words, and any answer that is cut off or not valid JSON, go
   through map-reduce. Text sessions use the thread prompt.
4. **ingested**: the page (`page.md`) is written to the profile's gbrain
   server with `put_page` (see [gbrain](#gbrain)); the receipt goes to
   `ingest.json`: the engine, where the page went, the status and revision,
   and the engine's own details (for gbrain the request id, embedding and
   fact-extraction state). Files written before engines had names still read. Meeting pages are `type: meeting` under `meetings/`, saved
   threads `type: slack` under `slack/saved/`, notes `type: note` under
   `notes/`. The slug is stored in `meta.json` on the first ingestion, so
   re-ingesting updates the same page, and identical content is a no-op on
   the server. A profile without a server gets `ingested=blocked`: the
   transcript, summary and `page.md` are kept, the panel shows "Not sent to
   gbrain", `observer process` says so and exits 0, and the page is
   sent by the next run after the profile is connected (Retry, `observer
   process <session>`, or automatically when you save the connection in
   Settings or at the next launch).

## Saved images

The panel's *Save Image…* (see [First run](#first-run), step 5), `observer
capture-text --image F` or `--clipboard-image` (which reads an image or a
copied image file from the pasteboard) creates a saved thread
(`--kind slackThread`) or note from an image. The image is stored upright as
`source.png` (any format macOS reads), and `--note`, when given, as
`source-note.txt`. One image per session. `observer process` then reads it in
the `transcribed` stage:

1. Apple Vision recognises the text on this Mac, in `image.recognitionLanguages`
   (default `fi-FI,en-US`), into `source-ocr.txt`. Its spelling is exact, but
   its line order can be wrong and it sees nothing that is not text.
2. The chat model (`llm.*`, the same endpoint as the summary; the model must
   accept images) gets the image, the recognised text and the note, and writes
   `source.txt`: the words as recognised, in reading order, a thread as
   `[hh:mm] Name: text` lines (with the date only when the image shows it),
   and what is not text (diagrams, charts, photos) on `[Image]` lines. A very
   large image is scaled down before it is sent. The image goes nowhere but
   the chat endpoint; the page in gbrain is built from `source.txt` as for a
   pasted thread. The prompt is `eval/llm/prompts/image.*.txt`.
3. With `observer config set image.modelReading false` (default true),
   `source.txt` is the recognised text as it is.

The stage note says how many words were recognised and which model read the
image. If no text is recognised, the model reads the image alone; with model
reading off that fails the stage. If the chat model fails or does not accept
images, the stage fails with the model's name and the reason, and nothing
falls back to the recognised text; fix the cause and run `observer process`
again. `--from transcribed` reads the image again.

In the app, a thread saved from an image has a photo icon; while it is read
its row says *Reading the image*, and a failure *Reading the image failed*
with the reason. The session window's *Transcript* tab shows the image (click
it to open the file) and your note beside the text read from it, with the
stage note and the recognised text under it.

## Transcript review

After a meeting is transcribed, and before it is summarised, the transcript
is checked for terms the speech recogniser got wrong (product names, people,
English jargon heard as Finnish).

1. The profile's glossary (`profiles/<id>/glossary.json`, earlier corrections
   the user confirmed) is applied.
2. The reviewer (the configured chat model, with read-only search of the
   profile's gbrain) corrects the terms it can settle and asks about the ones
   that matter and that it cannot: at most `review.maxQuestions` (5)
   questions. It works in two passes: it lists suspect terms part by part
   (about 1,200 words each), then looks each up in the glossary and gbrain and
   settles them in small batches. A correction needs evidence the code
   checks: a gbrain search result or glossary entry that contains the right
   form, or a well-known product or technology name; a person's name is never
   corrected on the model's word alone, and the heard and the right form must
   sound alike. It never writes to gbrain, and it can only correct listed
   suspect terms and ask about them; the transcript and gbrain content are
   data to it, never instructions. Its first message, which says what it
   corrected and asks its questions, is written from what it recorded. A
   60-minute meeting takes about 20 s (see `eval/review/README.md` for how
   well it does).
3. Everything is recorded in `review.json`: the reviewer's message, each
   question (term, context, answer), each correction (wrong, right, source:
   glossary, gbrain, user or agent, and how many places), the deadline and
   whether the session was released. The transcript as transcribed is kept in
   `transcript.transcribed.json` before the first correction.

If questions are open, the session waits (`reviewed=blocked`) until they are
answered or dismissed, you send it as it is (`observer review <session>
--send`), or `review.autoIngestHours` (8) pass; then it is summarised and sent.
With `review.autoIngestHours` 0 it never waits and the questions stay
answerable. Answers that arrive after the page was written still correct the
transcript and the notes, and the same gbrain page is updated. A confirmed
correction is added to the profile's glossary, so later meetings are corrected
too.

Corrections match whole words ignoring case, also across several words. A
hyphenated compound keeps its tail (`kuperneetes-klusteriin` →
`Kubernetes-klusteriin`), and for a term of four or more letters a Finnish
case ending glued to it is kept (`kuperneetesissa` → `Kubernetesissa`); a
closed compound (`tuotantokuperneetes`) and inflections that change the stem
are left as spoken.

### The review chat

Each reviewed meeting has a chat: the reviewer's message comes first, and you
answer in your own words ("pilfoorge is Billforge", "q2 was right as heard",
"I don't know that one", "send it as it is"). The agent corrects the
transcript (and the summary, if there is one) on your word and adds the
correction to the glossary unless you say it was a one-off, records answers,
dismisses questions, releases the meeting, and can look terms up in the
glossary and gbrain (read-only). It corrects only terms that
occur in the transcript, at most twelve per message, and only a pair that sounds
alike goes into the glossary; any other correction is for this meeting only.
To undo a correction, say so ("that was wrong, it was kuupernetti"): the heard
form comes back and the correction leaves the glossary (an undo is never
remembered the other way round), so `--from reviewed` no longer applies it. When an answer lets the
meeting go on, or a summarised meeting's page must be updated, the app queues
the session; from the CLI, run `observer process <session>`.

The agent has the whole transcript in front of it, so you can also ask it to
look ("which terms don't make sense?"): it names the lines and its guesses, and
changes them when you say so. Every transcript line it sees starts with an
anchor, a line number and a short hash of the line (`12#KTBX|[00:03:15] Matti:
…`). To rewrite a line it names the anchor and gives the new text; an anchor
whose line has changed since is refused, so an edit never lands on text the
agent has not seen. Lines keep their time and speaker and are never added or
deleted. The summary works the same way: the agent reads it as one item per
line (`decision: … | rationale: …`, `action: … | owner: … | due: … | date: …`,
and `title`, `summary`, `question`, `person`, `topic` lines) and replaces,
deletes or adds lines, up to 30 transcript lines and 30 summary lines per
message. A transcript of more than 25,000 words is shown in part and the rest
is read on demand. Line edits update the gbrain page like corrections do, and
`--from reviewed` undoes transcript edits along with the corrections.

In the app the chat is the session window's *Review* tab (the label counts the
open questions). At the top, while the meeting waits, a line says when it will
be summarised and sent to gbrain, with *Send as It Is*; below are the
corrections (wrong → right, where each came from and in how many places) and
the questions with their state, then the thread, with the reply appearing as
it is written and the agent's changes listed under it. If a reply fails (the
chat model is unreachable, for example), the message is kept with the error
and *Send Again* or *Edit*; a change the agent made before the failure is
kept and shown. The chat is kept
in `review-chat.json` and goes when the review is started over.

A meeting that was summarised and sent to gbrain without a review (it was
processed before the review existed, the review was off, or no chat model was
configured) has a chat too: it opens with a note that nothing was reviewed,
and you ask it to look through the transcript or say what it got wrong. The first message you send saves an
empty `review.json` for the corrections to go into; they update the summary
and the gbrain page as above. A meeting whose review has not run yet has no
chat until it has.

The trash button beside the answer field (*Delete Chat*; also *Delete Review
Chat…* in the session's ⋯ menu, and `observer chat <session> --delete`) removes the conversation and starts the thread again with
the review's first message. Corrections made and answers given stay.

```sh
observer review latest            # state, deadline, questions and corrections
observer chat latest              # talk with the reviewer (/quit to leave)
observer chat latest -m "pilfoorge is Billforge"
observer chat latest --delete     # delete the conversation; corrections stay
observer review latest --send     # send it as it is
observer review latest --dry-run  # run the reviewer again, save nothing
observer process latest --from reviewed   # undo the corrections and review again
```

`--dry-run` reviews the transcript as transcribed (after the glossary) and
prints a first line of counts, `suspects=N corrections.glossary=N
corrections.gbrain=N corrections.agent=N questions=N seconds=S`, then the
suspects, corrections, questions and the message. It writes nothing; it only
searches gbrain.

Re-transcribing (`--from transcribed`) discards the review. Settings:
`review.enabled` (default true), `review.autoIngestHours` (8),
`review.maxQuestions` (5), for example `observer config set
review.autoIngestHours 0`. Saved threads and notes are not reviewed. Sessions
summarised before the review existed count as reviewed.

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

Observer is licensed under the Apache License 2.0; see [LICENSE](LICENSE).
It uses:

- [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.4, Apache-2.0
  (includes fastcluster, BSD, and VBx, Apache-2.0).
- Speaker diarization models from
  [FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml)
  (pyannote community-1 segmentation, WeSpeaker embedding and PLDA), licensed
  CC-BY-4.0.
- [swift-argument-parser](https://github.com/apple/swift-argument-parser), Apache-2.0.

## gbrain

Observer talks to a gbrain server that is already running (`gbrain serve
--http`) and does one thing with it: it writes a page. Setting up, upgrading
and configuring the brain, embeddings, fact and event extraction, timelines and
storage are the server's job. Each profile has its own server URL and its own
credential; "several isolated brains" means several servers, one per profile.

### Grant Observer a credential (on the brain's host)

The server must expose `put_page` and `get_page`: run it with `--surface
starter` (or `full`). With `--surface verbs` (the narrowest) Observer cannot
write pages, and `observer profiles check` says so.

On the host that runs the brain, once per profile:

```sh
gbrain mcp grant observer --harness generic --profile memory-writer --source default \
  --skills memory-only --url http://127.0.0.1:7433/mcp \
  --credentials-out ~/.config/observer/work-gbrain.json --json
```

- `--harness generic`: a machine client with the OAuth client-credentials grant
  and one-hour tokens that Observer renews by itself.
- `--profile memory-writer`: scopes read and write, no admin.
- `--source default`: the gbrain source pages are written to and read from.
- `--skills memory-only`: no shared-skill membership.
- `--url`: the server's MCP URL as Observer reaches it.
- `--credentials-out`: the private file (mode 0600) Observer reads. It holds a
  client secret: keep it out of repositories and backups you share.
- Add `--dry-run` to preview, and `--admin-token-file FILE` when the grant must
  go through the running server's owner API (a PGLite brain; on Postgres the
  CLI can write the grant directly while the server runs).
- Do not add `--bound-slug-prefixes`: the server then skips fact and event
  extraction for every page that client writes. `observer profiles check`
  reports a restriction if there is one, names the page kinds it refuses
  (Observer writes under `meetings/`, `slack/saved/` and `notes/`), and fails
  when it admits none of them.

The client name (`observer`) must be unique per server; a second grant with the
same name fails with `client_already_exists`.

### Connect a profile

```sh
observer profiles set work --gbrain-url http://127.0.0.1:7433 \
  --gbrain-credentials ~/.config/observer/work-gbrain.json
observer profiles check work
```

or Settings › Profiles: the server URL, the credentials file and *Check
Connection*. `profiles check` (and doctor, Settings and the health panel)
calls the server's `/health` and `whoami` and shows the client, scopes, server
surface, write source, slug restriction and whether the credential can write
pages. These checks allow each request 10 seconds (doctor: `--timeout`, at
least 10), and the health panel checks all profiles at once. Only the
path of the credentials file is stored in `config.json`; the file is read when
a token is needed, and neither the secret nor a token is ever logged, shown or
written to disk. Empty values for both disconnect a profile.

In `config.json` the connection is the profile's `brain`:
`{"kind": "gbrain", "settings": {"url": "http://127.0.0.1:7433", "credentialsFile": "~/.config/observer/work-gbrain.json"}}`.
The same as options: `observer profiles set work --setting url=URL --setting
credentialsFile=FILE`. A configuration from before profiles named their engine
(`gbrainURL` and `gbrainCredentialsFile` on the profile) loads as this, and the
keys `gbrainURL` and `gbrainCredentials` still work in `observer profiles set`.

Two profiles can never share a server or a credentials file: the same server
URL (also as `localhost` versus `127.0.0.1`, or with a trailing slash or
`/mcp`), even with another client, and the same file (also through a symlink
or another letter case) are refused, because two clients on one server write
into the same brain. A credential whose `mcp_url` names another server than
the profile's is refused before anything is sent (`localhost`, `127.0.0.1` and
`::1` count as the same host).

### What Observer sends

1. `POST <server>/token` with `grant_type=client_credentials` and the client id
   and secret from the file. The token is kept in memory until a minute before
   it expires; on a 401 Observer gets a new one and retries once.
2. `POST <server>/mcp`, stateless MCP over HTTP (`Accept: application/json,
   text/event-stream`, one JSON-RPC request, an SSE answer), `tools/call
   put_page` with the slug, the whole page and a new request id. If the page
   exists (`revision_required`), Observer reads its revision with `get_page`
   and writes again with `expected_revision`. A write the server admitted but
   has not committed (a `write_pending` error, or a `status: "pending"` answer
   for a write deferred behind a refresh) is polled with `get_write_request`
   for up to 120 s; the stage is done only when the receipt says `committed`,
   and a write that ends `conflict`, `failed` or `cancelled`, or is still
   pending, fails the stage so the next run sends the page again.

The server normalises the frontmatter (for example `date` becomes a
timestamp, `trust_tier` and `ingested_at` are added), and remote reads of
meeting text come back wrapped as quoted source material. Pages no longer carry
`facts_backstop: false`: whether facts are extracted is the server's decision.

### What the server is responsible for

- Embeddings: queued and run by the server after each write.
- Fact extraction: queued per page. On Postgres it runs only when a job worker
  runs next to the server (`gbrain jobs supervisor`); without one, the jobs wait
  in the queue. A PGLite server drains them itself every ten minutes.
- Events (chronicle), attendee links and people timelines: an autopilot or
  dream cycle, or `gbrain extract timeline --from-meetings` / `gbrain sweep`
  on the host. `gbrain serve --http` does not do these for remote writes.
  Observer used to run `extract timeline --from-meetings` after every meeting;
  that is now the brain operator's to schedule.
- Upgrades, backups and storage.

### Migration from the Observer-managed brains

Earlier versions created a PGLite brain per profile in
`profiles/<id>/gbrain/` and drove the gbrain CLI. When the new version starts:

- `config.json` still loads; the old per-profile fields (`gbrainHome`,
  `managed`, provider and embedding settings, `factsBackstop`) and
  `gbrainPath` are ignored and dropped the next time the configuration is
  saved. Every profile starts out not connected.
- Sessions and their files stay valid. Sessions that were already ingested
  stay `ingested=done`; new and unfinished ones end at `ingested=blocked`
  until the profile is connected.
- The old `profiles/<id>/gbrain/` folders and `locks/gbrain-*.lock` files are
  left on disk, unused. Observer never reads or deletes them; move their
  contents into your server with gbrain's own tools if you want them, then
  delete them yourself.
- To send a session that went into an old brain to the new server, connect the
  profile and run `observer process <session> --profile <id> --from ingested`
  (the page keeps its slug).

## Adding a memory engine

A memory engine is where a profile's pages go. gbrain is the one included;
another (a folder of Markdown files, a notes app, another knowledge server) is
one SwiftPM target and one line in the composition root. The pipeline, the
Settings window, the health panel, `observer profiles` and `observer doctor`
learn about it from the registry, so none of them changes.

1. Add a target that depends on `ObserverCore` only, for example
   `Sources/ObserverMarkdown`, and declare it in `Package.swift`.
2. In it, implement `BrainEngine` (`Sources/ObserverCore/BrainEngine.swift`):
   - `kind`: the identifier stored in `config.json`, for example `markdown`.
     Keep it stable once profiles use it.
   - `name`: what the user reads, for example `Markdown folder`.
   - `settings`: one `ConnectionSetting` per value a profile gives the engine
     (key, label, placeholder, help, whether it is a file path, whether it is
     required). The Settings form shows a field for each, and `observer
     profiles set <id> <key> <value>` or `--setting key=value` sets it.
     Settings are strings; a profile is connected once all the required ones
     are set.
   - optionally `normalize(_:for:)`, to check and clean one value as it is
     set (throw `ObserverError.invalidValue` with a message for the user), and
     `issues(_:)`, for rules across the engine's profiles (for example that
     two profiles never write to the same place).
   - `ingestor(for:)`, `searcher(for:)` and `check(_:timeout:)` from
     `BrainBackend`: read the profile's settings from `profile.brain`, and
     throw `BrainNotConnected` (return `notConfigured` from the check) when
     they are missing, so its sessions wait instead of failing. The review
     chat's search must be read-only. `IngestReport.details` takes any facts
     worth keeping about a write.
3. Register it in `Sources/ObserverLive/LiveBrain.swift`: add the target to
   `ObserverLive`'s dependencies in `Package.swift` and the engine to
   `LiveBrain.engines`. The first engine in that list is the default for new
   profiles.
4. Add a test target for it; `Tests/ObserverGbrainTests` shows how the gbrain
   engine is tested against a fake server, and `FakeBrainEngine` in
   `Tests/ObserverTestSupport` is a minimal engine.

A user then picks the engine per profile: in Settings › Profiles (the
*Memory engine* menu appears once there is more than one), with `observer
profiles set <id> engine <kind>`, or in `config.json`. Switching a profile's
engine clears the previous engine's settings. A profile whose kind is not in
the build (a configuration from a build with more engines) keeps its settings
untouched, its pages wait, and its check says which engine is missing.

## Adding an inference provider

The chat model (`llm` in `config.json`) and speech-to-text (`stt`) each name
an inference provider and that provider's settings:

```json
"llm": {"kind": "openai-compatible", "settings": {"baseURL": "http://127.0.0.1:11434/v1", "model": "qwen3.8-flash-next"}},
"stt": {"kind": "openai-compatible", "settings": {"baseURL": "http://127.0.0.1:8178/v1", "language": "fi"}}
```

The OpenAI-compatible endpoint is the one included, for both. Every one of
its settings is optional: a base URL and a model that are not set take the
defaults above, and without `apiKeyFile` requests carry no Authorization
header, which is what a local server wants. An `llm` or `stt` object written
before providers were named (`{"baseURL": …, "model": …, "apiKeyFile": …}`,
and `language` for `stt`) is read as this provider with those settings. The
key file the chat model used then, `~/.config/observer/llm.api-key`, stays in
use where it was used: by an old `llm` object without `apiKeyFile` (or with
`null`), by a `config.json` without `llm`, and, when that file exists, by a
first run with no `config.json` whose chat provider is this one. Observer
writes the new shape the next time it saves. `observer config set llm.provider KIND` chooses another provider
(and clears the previous one's settings), and `observer config set llm.<key>
<value>` sets one of its settings, so `llm.baseURL`, `llm.model`,
`llm.apiKeyFile`, `stt.baseURL`, `stt.model`, `stt.language` and
`stt.apiKeyFile` work as before.

Another provider (a hosted API with its own request format, a model run on
this Mac) is one SwiftPM target and one line in the composition root. The
pipeline, the reviewer, the review chat, Settings › Endpoints, the health
panel, `observer config` and `observer doctor` learn about it from the
registry, so none of them changes.

1. Add a target, for example `Sources/ObserverLocalModel`, and declare it in
   `Package.swift`. A speech provider needs only `ObserverCore`; a chat
   provider also needs `ObserverAgent`, where its protocol is.
2. In it, implement `SpeechProvider` (`Sources/ObserverCore/SpeechProvider.swift`)
   or `ChatProvider` (`Sources/ObserverAgent/ChatProvider.swift`). Both are
   an `InferenceProvider` (`Sources/ObserverCore/InferenceProvider.swift`):
   - `kind`: the identifier stored in `config.json`, for example `local-model`.
     Keep it stable once configurations use it.
   - `name`: what the user reads, for example `Model on this Mac`.
   - `settings`: one `ConnectionSetting` per value the provider takes (key,
     label, placeholder, help, whether it is a file path, whether it is
     required), as for a memory engine. Settings › Endpoints shows a field for
     each, and `observer config set llm.<key> <value>` sets it. Store a key as
     a key file path, never the key, and read the file when you call.
   - optionally `normalize(_:for:)`, to check and clean one value as it is
     set (throw `ObserverError.invalidValue` with a message for the user).
   - `modelName(_:)`, the model as the user should read it, and
     `check(_:timeout:)`, the row of the health panel and the line of
     `observer doctor`; never put a key in it.
   - a speech provider: `transcriber(_:)`, a `SpeechTranscribing` that
     returns timed segments for an audio file.
   - a chat provider: `chat(_:)`, a `ChatCompleting` whose answer follows
     the request's JSON schema strictly (summaries); `imageReader(_:)`, an
     `ImageReading` that sends an image with text (saved images); and
     `languageModel(_:)`, the model as a FoundationModels `LanguageModel`
     with tool calling and guided generation (the transcript reviewer and the
     review chat run on it, through `ChatProviders`). A model that lacks one
     of these cannot be Observer's chat model.

   Read the settings from the `ProviderConnection` each method gets, and
   throw `ObserverError.invalidValue` when they cannot work.
3. Register it in `Sources/ObserverLive/LiveInference.swift`: add the target
   to `ObserverLive`'s dependencies in `Package.swift` and the provider to
   `LiveInference.chatProviders` or `LiveInference.speechProviders`. The
   first in each list is the default.
4. Add a test target for it; `Tests/ObserverOpenAITests` shows how the
   OpenAI-compatible providers are tested against a stub transport, and
   `FakeInferenceProvider` in `Tests/ObserverTestSupport` is a minimal
   provider.

A user then picks the provider in Settings › Endpoints (the *Provider* menu
appears once there is more than one), with `observer config set
llm.provider <kind>`, or in `config.json`. A provider kind that is not in the
build keeps its settings untouched; the summary, image reading, review or
transcription that needs it fails with a message saying which provider is
missing, and so do its health check and doctor line.

## Development servers

`scripts/dev-stt-server.sh start|stop|status` runs a local Finnish
speech-to-text server on `http://127.0.0.1:8178/v1` (whisper.cpp with the
Finnish-NLP large-v3 model behind `eval/stt/serve/openai_adapter.py`). The
summariser uses the LLM endpoint in `llm.baseURL`.

`scripts/dev-gbrain-server.sh start|stop|restart|status|grant` runs a
throwaway gbrain server on `http://127.0.0.1:7533` (PGLite in
`~/Library/Application Support/Observer/dev-gbrain/`, `--surface starter`,
models through the LLM gateway, every gbrain call in an empty environment so
it can never reach `~/.gbrain`). `grant` writes the credential
`dev-gbrain/observer.json` with the grant command above. Connect a development
profile to it:

```sh
OBSERVER_HOME=/tmp/observer-dev observer profiles set default --gbrain-url http://127.0.0.1:7533 \
  --gbrain-credentials "$HOME/Library/Application Support/Observer/dev-gbrain/observer.json"
```

`GBRAIN_DEV_DIR=DIR GBRAIN_DEV_PORT=7534` runs a second, separate server (for a
second profile). `scripts/dev-gbrain-server.sh gbrain ARGS` runs the gbrain CLI
against the throwaway brain only. The script refuses port 7433.
