# Configuration and files

The configuration is `config.json` in the data root. Change it in Settings,
with `observer config set <key> <value>` and `observer profiles set`, or by
hand. `observer config show` prints the effective configuration,
`observer config models [llm|stt]` lists the models the endpoints serve, and
`observer doctor` checks it. Unknown keys are ignored and missing or malformed
fields take their defaults.

## Settings

| Key | Default | What |
| --- | --- | --- |
| `llm.provider`, `stt.provider` | `openai-compatible` | The inference provider of the chat model and of speech-to-text. Choosing another clears the previous one's settings |
| `llm.baseURL` | `http://127.0.0.1:11434/v1` | The chat endpoint |
| `llm.model` | none | The chat model, one your endpoint serves (`observer config models llm` lists them, and Settings › Endpoints offers them). Until it is set, summaries, image reading and the review fail, and `observer doctor` says so |
| `llm.apiKeyFile` | none | A file holding the endpoint's key. Without one, requests carry no Authorization header |
| `stt.baseURL` | `http://127.0.0.1:8178/v1` | The speech-to-text endpoint |
| `stt.model` | none | The speech-to-text model, one your endpoint serves. Until it is set, transcription fails |
| `stt.language` | `fi` | The language sent with each transcription request |
| `stt.apiKeyFile` | none | As `llm.apiKeyFile` |
| `userDisplayName` | `Minä` | The speaker label of the microphone track |
| `diarization.enabled` | `true` | Diarize a meeting's system track before transcription |
| `diarization.modelDirectory` | `models/diarization` under the data root | Where the diarization models are |
| `diarization.autoDownload` | `false` | Download missing models when the first meeting is processed |
| `diarization.matchThreshold` | `0.75` | Cosine similarity a speaker needs to match a voice print |
| `diarization.minimumMatchSeconds` | `8` | Speakers with less speech are never matched to a voice print |
| `diarization.minimumEnrolSeconds` | `20` | Naming a speaker with less speech enrols no voice print |
| `review.enabled` | `true` | Review a meeting's transcript before the summary |
| `review.autoIngestHours` | `8` | How long a meeting waits for your answers; 0 never waits |
| `review.maxQuestions` | `5` | The most questions a review asks |
| `image.recognitionLanguages` | `fi-FI,en-US` | The languages of text recognition in a saved image |
| `image.modelReading` | `true` | Let the chat model put the recognised text in order and describe what is not text |

An empty value clears a provider setting. A key is always given as a key file
path, never as the key itself; the file is read each time the endpoint is
called.

## Inference providers

In `config.json`, `llm` and `stt` each name a provider and its settings:

```json
"llm": {"kind": "openai-compatible", "settings": {"baseURL": "http://127.0.0.1:11434/v1", "model": "my-chat-model"}},
"stt": {"kind": "openai-compatible", "settings": {"baseURL": "http://127.0.0.1:8178/v1", "model": "my-stt-model", "language": "fi"}}
```

Every setting of the OpenAI-compatible provider is optional: one that is not
set takes its default from the table above.

An `llm` or `stt` object written before providers were named (`{"baseURL": …,
"model": …, "apiKeyFile": …}`, and `language` for `stt`) is read as this
provider with those settings. The key file the chat model used then,
`~/.config/observer/llm.api-key`, stays in use where it was used: by an old
`llm` object without `apiKeyFile` (or with `null`), by a `config.json` without
`llm`, and, when that file exists, by a first run with no `config.json` whose
chat provider is this one. Observer writes the new shape the next time it
saves.

[Adding an inference provider](../README.md#adding-an-inference-provider)
describes how to add another.

## Profiles

A profile has a name, its own sessions, voice prints and glossary, and its own
memory engine connection (`brain` in `config.json`). A first run has one
profile, `default`, not connected to anything.

```sh
observer profiles add work --name "Työ" --gbrain-url http://127.0.0.1:7433 \
  --gbrain-credentials ~/.config/observer/work-gbrain.json
observer profiles add home --engine cognee --setting url=http://127.0.0.1:8000 \
  --setting dataset=home
observer profiles use work
```

Removing a profile keeps its folder `profiles/<id>/`; the id cannot be used
again until that folder is moved away, so a new profile never inherits old
sessions or voice prints. [gbrain.md](gbrain.md#connect-a-profile) and
[cognee.md](cognee.md#connect-a-profile) describe the connections.

## Files

Data lives in `~/Library/Application Support/Observer/`, or in
`$OBSERVER_HOME`:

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
