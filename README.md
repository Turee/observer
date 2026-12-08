<img src="assets/icon.svg" width="64" height="64" alt="">

# Observer

Observer is a native Swift macOS menu bar app that records a meeting as two
tracks (your microphone and the system audio), transcribes the Finnish speech,
summarises it with a chat model and writes the result as a page to a memory
engine. The engines included are [gbrain](docs/gbrain.md) and
[Cognee](docs/cognee.md). The repository is one
Swift package: the app, the `observer` CLI and the libraries they share.

![Observer in use, on invented sample data: recording from the menu bar panel with the microphone and system audio meters, the recording being transcribed, the Finnish transcript with speakers told apart, the reviewer asking about terms it could not settle, the summary with decisions, action items and open questions, and the Settings sections for the speech-to-text and chat endpoints and the profile's memory engine](assets/promo.gif)

Before you record anyone, read [Responsible use](#responsible-use).

## How it works

A recording becomes a session, and each session goes through these steps in
order:

| Step | What happens | Where it runs |
| --- | --- | --- |
| Capture | The microphone and the system audio are written as two 16 kHz mono WAV files. | This Mac |
| Diarization | The speakers on the system track are told apart, and matched against voice prints you have named. | This Mac (Core ML) |
| Transcription | Both tracks are transcribed, the system track speaker by speaker. Echo of the other side on the microphone is removed. | Your speech-to-text endpoint |
| Review | Misheard terms are corrected from the profile's glossary and the memory engine. The reviewer asks you about the ones it cannot settle. | Your chat endpoint, with read-only search of the memory engine |
| Summary | The chat model writes English notes from the Finnish transcript: summary, decisions, action items, open questions. | Your chat endpoint |
| Ingest | A page with the notes and the transcript is written to the profile's memory engine. | Your memory engine |

What leaves the Mac goes only to the endpoints you configure: the audio to the
speech-to-text endpoint, the transcript (and any image you save) to the chat
endpoint, and the page to the memory engine. Recordings, transcripts,
summaries and voice prints are stored under
`~/Library/Application Support/Observer/`. The diarization models are
downloaded from Hugging Face once, and only when you ask.

A copied chat thread, a note or a screenshot can be saved the same way; it
skips the audio steps. Each stage is described in
[docs/pipeline.md](docs/pipeline.md).

## Responsible use

You are responsible for how you use Observer. This section is not legal
advice.

- **Tell everyone before you record.** Observer records your microphone and
  everything the Mac plays, which includes other people's voices. Tell all
  participants, and get their consent where the law or your organisation
  requires it. Recording laws differ by country, and some require every
  party's consent. Complying with them is your responsibility.
- **Treat the results as personal data.** Recordings, transcripts, summaries
  and voice prints are personal data about the people recorded. A voice print
  identifies a speaker. Voice prints stay on your Mac, but the audio goes to
  the speech-to-text endpoint, the text to the chat endpoint and the page to
  the memory engine. Point Observer only at endpoints you trust and are
  allowed to send that content to.
- **Follow your employer's and customers' policies** before you record a work
  meeting.
- **Delete what you no longer need.** *Delete Session…* in a session's ⋯
  menu, or `observer sessions delete <session>`, moves the recording,
  transcript and summary to the Trash. The page already written to the memory
  engine and voice prints enrolled from the session stay: delete the page in
  the memory engine, and a voice print with `observer speakers forget <name>`.
- **No warranty.** The software is provided as is under its
  [licence](LICENSE). The authors are not responsible for how it is used.

## Quick start

### Requirements

- macOS 27 and Xcode 27 (Swift 6.4).
- A code signing identity. `scripts/build-app.sh` signs with
  `Apple Development`; set `OBSERVER_SIGN_IDENTITY` to use another, or to
  `-` to sign ad hoc.
- An OpenAI-compatible chat endpoint. The default is
  `http://127.0.0.1:11434/v1`. There is no default model: set `llm.model` to
  one your endpoint serves. The model must support strict JSON schema output and tool calling, and image input if
  you save images.
- An OpenAI-compatible speech-to-text endpoint that understands Finnish. The
  default is `http://127.0.0.1:8178/v1`, which
  [`scripts/dev-stt-server.sh`](docs/development.md#development-servers)
  serves. Set `stt.model` to a model it serves.
- Optional: a gbrain server to write pages to. Without one, sessions are
  transcribed and summarised on disk, and their pages wait until you connect
  one.

### Build

```sh
scripts/build-app.sh      # -> build/Observer.app
swift build               # -> .build/debug/observer, the CLI
```

### Configure

Skip any line whose default already fits. The two models have no default.

```sh
observer config set llm.baseURL http://127.0.0.1:11434/v1
observer config models                  # what the two endpoints serve
observer config set llm.model MODEL            # a chat model your endpoint serves
observer config set stt.baseURL http://127.0.0.1:8178/v1
observer config set stt.model MODEL            # a transcription model it serves
observer speakers models --download     # diarization models, about 21 MB
observer profiles set default --gbrain-url http://127.0.0.1:7433 \
  --gbrain-credentials ~/.config/observer/work-gbrain.json
observer doctor                         # checks all of the above
```

Here `observer` is `.build/debug/observer`, or `swift run observer`. An
endpoint that needs a key takes a key file: `observer config set
llm.apiKeyFile FILE`. [docs/gbrain.md](docs/gbrain.md) shows how to create the
gbrain credentials file, [docs/cognee.md](docs/cognee.md) how to connect a
profile to a Cognee dataset instead, and [docs/configuration.md](docs/configuration.md)
lists every setting.

### Record

1. `open build/Observer.app`. Observer appears in the menu bar and asks for
   nothing at launch.
2. Tell everyone in the meeting that you are recording
   (see [Responsible use](#responsible-use)).
3. Click the icon and press *Start recording* (⌘R). macOS asks for the
   microphone and for system audio the first time. Wear headphones if you
   can, so the microphone does not pick up the other side.
4. Press *Stop recording*. Processing runs in the background, with the stage
   and progress in the panel.
5. Open the session from its row: the summary, the transcript, the speakers
   (name them once and later meetings recognise the voice) and the review
   chat.

[docs/app.md](docs/app.md) covers the rest of the app: saved threads and
images, profiles, review notices, Settings and the Local Network permission.

## CLI

`observer` does everything except record: a recording started from a terminal
would have its permissions attributed to the terminal app.

```sh
observer doctor                               # check configuration, endpoints and connections
observer sessions list                        # sessions of the active profile
observer process latest                       # run the stages that are not done yet
observer review latest                        # the review's questions and corrections
observer chat latest                          # answer the reviewer
observer speakers name latest 2 "Aino Virtanen"
observer capture-text --kind note --file notes.txt
```

The full synopsis is in [docs/cli.md](docs/cli.md).

## Modules

| Path | What |
| --- | --- |
| `Sources/ObserverCore` | Configuration, profiles, the session store, the processing pipeline and the ports the adapters implement; the memory engine registry (`BrainEngines`) and the inference provider registries (`ProviderRegistry`, `SpeechProviders`). No UI frameworks, no adapter |
| `Sources/ObserverCapture` | `MeetingRecorder`: microphone and system audio to 16 kHz mono WAV, crash recovery |
| `Sources/ObserverDiarization` | The FluidAudio-backed diarizer (`LocalSpeakerDiarizer`) and its model store |
| `Sources/ObserverOpenAI` | The OpenAI-compatible inference providers (`OpenAIChatProvider`, `OpenAISpeechProvider`): speech-to-text, chat, image reading, the chat model as a FoundationModels language model |
| `Sources/ObserverVision` | Text recognition in a saved image with Apple Vision (`VisionTextRecognizer`) |
| `Sources/ObserverGbrain` | The gbrain memory engine (`GbrainBackend`): settings, server client, page writer, search, connection check |
| `Sources/ObserverCognee` | The Cognee memory engine (`CogneeBackend`): settings, REST API client, page writer, search, connection check |
| `Sources/ObserverAgent` | The transcript reviewer and the review chat, on any FoundationModels language model; `ChatProvider` and its registry `ChatProviders` |
| `Sources/ObserverLive` | The composition root: the registered memory engines (`LiveBrain.swift`) and inference providers (`LiveInference.swift`), wired into the pipeline, the reviewer and the review chat |
| `Sources/ObserverUI` | The app's view models, SwiftUI views and the snapshot renderer |
| `Sources/ObserverApp` | The menu bar app's entry point and its headless checks |
| `Sources/observer` | The CLI |
| `Tests` | One test target per module, and the fakes they share (`ObserverTestSupport`, `ObserverOpenAITestSupport`) |
| `eval` | Evaluations of speech-to-text, the summary prompts and the review (see [docs/development.md](docs/development.md#evaluations)) |
| `scripts` | The app build, capture checks and development servers |

`ObserverCore` names no adapter. The CLI and the app reach the adapters only
through `ObserverLive`.

## Contributing

Build and test:

```sh
swift build
OBSERVER_HOME=/tmp/observer-dev TMPDIR=/tmp/observer-dev-tmp swift test
```

The tests never touch your data or a real server.
[docs/development.md](docs/development.md) has the opt-in tests, the capture
checks, the UI snapshots and the development servers.

### Adding a memory engine

A memory engine is where a profile's pages go. gbrain and Cognee are
included; another (a folder of Markdown files, a notes app, another knowledge server)
is one SwiftPM target and one line in the composition root. The pipeline,
Settings, the health panel, `observer profiles` and `observer doctor` learn
about it from the registry, so none of them changes.

1. Add a target that depends on `ObserverCore` only, for example
   `Sources/ObserverMarkdown`, and declare it in `Package.swift`.
2. In it, implement `BrainEngine` (`Sources/ObserverCore/BrainEngine.swift`):
   - `kind`: the identifier stored in `config.json`, for example `markdown`.
     Keep it stable once profiles use it.
   - `name`: what the user reads, for example `Markdown folder`.
   - `settings`: one `ConnectionSetting` per value a profile gives the engine
     (key, label, placeholder, help, whether it is a file path, whether it is
     required). Settings shows a field for each, and `observer profiles set
     <id> <key> <value>` or `--setting key=value` sets it. Settings are
     strings; a profile is connected once all the required ones are set.
   - optionally `normalize(_:for:)`, to check and clean one value as it is
     set (throw `ObserverError.invalidValue` with a message for the user), and
     `issues(_:)`, for rules across the engine's profiles (for example that
     two profiles never write to the same place).
   - `ingestor(for:)`, `searcher(for:)` and `check(_:timeout:)` from
     `BrainBackend`: read the profile's settings from `profile.brain`, and
     throw `BrainNotConnected` (return `notConfigured` from the check) when
     they are missing, so its sessions wait instead of failing. The review's
     search must be read-only. `IngestReport.details` takes any facts worth
     keeping about a write.
3. Register it in `Sources/ObserverLive/LiveBrain.swift`: add the target to
   `ObserverLive`'s dependencies in `Package.swift` and the engine to
   `LiveBrain.engines`. The first engine in that list is the default for new
   profiles.
4. Add a test target. `Tests/ObserverGbrainTests` shows how the gbrain engine
   is tested against a fake server, and `FakeBrainEngine` in
   `Tests/ObserverTestSupport` is a minimal engine.

A user then picks the engine per profile: in Settings › Profiles (the *Memory
engine* menu appears once there is more than one), with `observer profiles set
<id> engine <kind>`, or in `config.json`. Switching a profile's engine clears
the previous engine's settings. A profile whose kind is not in the build keeps
its settings untouched, its pages wait, and its check says which engine is
missing.

### Adding an inference provider

The chat model (`llm` in `config.json`) and speech-to-text (`stt`) each name
an inference provider and that provider's settings:

```json
"llm": {"kind": "openai-compatible", "settings": {"baseURL": "http://127.0.0.1:11434/v1", "model": "my-chat-model"}},
"stt": {"kind": "openai-compatible", "settings": {"baseURL": "http://127.0.0.1:8178/v1", "model": "my-stt-model", "language": "fi"}}
```

The OpenAI-compatible endpoint is the one included, for both
([its settings](docs/configuration.md#inference-providers)). Another provider
(a hosted API with its own request format, a model run on this Mac) is one
SwiftPM target and one line in the composition root. The pipeline, the
reviewer, the review chat, Settings › Endpoints, the health panel, `observer
config` and `observer doctor` learn about it from the registry, so none of
them changes.

1. Add a target, for example `Sources/ObserverLocalModel`, and declare it in
   `Package.swift`. A speech provider needs only `ObserverCore`; a chat
   provider also needs `ObserverAgent`, where its protocol is.
2. In it, implement `SpeechProvider` (`Sources/ObserverCore/SpeechProvider.swift`)
   or `ChatProvider` (`Sources/ObserverAgent/ChatProvider.swift`). Both are
   an `InferenceProvider` (`Sources/ObserverCore/InferenceProvider.swift`):
   - `kind`: the identifier stored in `config.json`, for example
     `local-model`. Keep it stable once configurations use it.
   - `name`: what the user reads, for example `Model on this Mac`.
   - `settings`: one `ConnectionSetting` per value the provider takes, as for
     a memory engine. Settings › Endpoints shows a field for each, and
     `observer config set llm.<key> <value>` sets it. Store a key as a key
     file path, never the key, and read the file when you call.
   - optionally `normalize(_:for:)`, to check and clean one value as it is
     set (throw `ObserverError.invalidValue` with a message for the user).
   - optionally `models(_:timeout:)`, the models the provider offers with
     the settings given. Mark the model's setting `isModel`, and Settings ›
     Endpoints offers the list beside its field, and `observer config models`
     prints it.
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
4. Add a test target. `Tests/ObserverOpenAITests` shows how the
   OpenAI-compatible providers are tested against a stub transport, and
   `FakeInferenceProvider` in `Tests/ObserverTestSupport` is a minimal
   provider.

A user then picks the provider in Settings › Endpoints (the *Provider* menu
appears once there is more than one), with `observer config set llm.provider
<kind>`, or in `config.json`. A provider kind that is not in the build keeps
its settings untouched; the summary, image reading, review or transcription
that needs it fails with a message saying which provider is missing, and so do
its health check and doctor line.

## Documentation

| File | What |
| --- | --- |
| [docs/app.md](docs/app.md) | Using the menu bar app: sessions, saved threads and images, profiles, review notices, Settings |
| [docs/cli.md](docs/cli.md) | The full `observer` synopsis |
| [docs/configuration.md](docs/configuration.md) | `config.json`, every setting, and the files Observer keeps |
| [docs/pipeline.md](docs/pipeline.md) | The processing stages, echo suppression and saved images |
| [docs/capture.md](docs/capture.md) | How capture works and how to check it |
| [docs/speakers.md](docs/speakers.md) | Diarization, voice prints and naming speakers |
| [docs/review.md](docs/review.md) | The transcript review and the review chat |
| [docs/gbrain.md](docs/gbrain.md) | Granting a gbrain credential, connecting a profile, what Observer sends |
| [docs/cognee.md](docs/cognee.md) | Connecting a profile to a Cognee dataset, what Observer sends |
| [docs/development.md](docs/development.md) | Build, tests, UI snapshots, development servers, evaluations |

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
