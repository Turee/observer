# Finnish speech-to-text bake-off

Scripts that pick the speech-to-text model for Observer (Finnish meetings) and
check the runtime it is served with. Results are in `results.json`; the
reasoning is in the report that came with this directory. No audio, datasets
or weights are stored here (`.gitignore` blocks them).

## What is measured

- **Sets** (built by `prepare_data.py`, deterministic selection by sha1):
  - `fleurs`: google/fleurs fi_fi test, 200 utterances, one per sentence (read speech).
  - `voxpopuli`: facebook/voxpopuli fi test, 200 utterances (European Parliament speeches).
  - `skn`: GAIK-project/skn-finnish-dialects-asr test, 200 segments (spontaneous 1960s-70s
    dialect interviews, reference in standard Finnish; hard).
  - `longform`: LibriVox "Keisarin uudet vaatteet" (10 min, public domain) against the
    Project Gutenberg #53484 text. Relative only: LibriVox intro/outro and 1914 spelling.
  - `silence`: 60 s digital silence, 60 s white noise at -60 dBFS, 120 s brown noise at -45 dBFS.
    Score = words produced (should be 0).
  - `pauses`: 10 FLEURS utterances separated by 15-40 s of near silence (6.6 min).
  - `long60`: 60 min of concatenated FLEURS test audio, sent as one request.
- **Normalisation**: Whisper's BasicTextNormalizer without diacritic removal
  (lowercase, `[...]` removed, punctuation/symbols to spaces), except that text in
  parentheses is kept (FLEURS writes spoken acronyms as "punta (FKP)"); see `score.py`.
- **WER/CER**: corpus level, via jiwer. **Speed**: audio seconds per wall-clock second.
- **Runtimes**: `apple/` (Apple's Speech framework, on-device; see below), `transcribe_hf.py` (reference: transformers fp16 on MPS, greedy, original
  weights, the same code for every model) and `transcribe_server.py` (any OpenAI-compatible
  `/v1/audio/transcriptions`; used for the served whisper.cpp runtime).

## Re-run

```sh
DATA=/some/scratch/stt-data          # outside the repo, ~2 GB
MODELS=/some/scratch/stt-models      # ~22 GB for all candidates
OUT=/some/scratch/stt-hyps

uv run --script prepare_data.py --data-dir "$DATA"

# Hugging Face snapshots, one directory per candidate
dl() { uvx --from huggingface_hub hf download "$1" --local-dir "$MODELS/$2" \
         --include "*.json" --include merges.txt --include model.safetensors --include pytorch_model.bin; }
dl openai/whisper-large-v3 oai-large-v3
dl openai/whisper-large-v3-turbo oai-large-v3-turbo
dl Finnish-NLP/whisper-large-finnish-v3 fn-large-v3
dl Finnish-NLP/whisper-large-v2-finnish fn-large-v2
dl Finnish-NLP/whisper-medium-finnish fn-medium
dl GAIK-project/whisper-large-v3-fi-dialects gaik-large-v3-fi-dialects
dl mozilla-ai/whisper-large-v3-turbo-fi mozilla-turbo-fi

# reference runtime (about 15 min per large model on an M5 Max)
./run_reference.sh "$DATA" "$MODELS" "$OUT/hf"

# served runtime: start the dev server (scripts/dev-stt-server.sh start), then
P="$DATA/prepared"
uv run --script transcribe_server.py --name fn-large-v3 --out-dir "$OUT/whispercpp" \
  --manifest $P/fleurs.jsonl $P/voxpopuli.jsonl $P/skn.jsonl $P/longform.jsonl \
             $P/silence.jsonl $P/pauses.jsonl $P/long60.jsonl
# ...repeat with --field vad=false (server started without VAD) to see the effect of VAD

uv run --script score.py --data-dir "$DATA" --hyps-dir "$OUT/hf" "$OUT/whispercpp" --out results.json
```

The hyps directory name becomes the `runtime` label in `results.json`.

## Served runtime (`serve/openai_adapter.py`)

`scripts/dev-stt-server.sh` runs whisper.cpp's `whisper-server` on 127.0.0.1:8179 and this
adapter on 127.0.0.1:8178. The adapter exists because Finnish-NLP/whisper-large-finnish-v3
was fine-tuned without Whisper's timestamp tokens: in timestamp mode (whisper.cpp's default,
needed for segments) it starts outputs with junk such as " the story." or "'d" and reports
wrong times. The adapter runs Silero VAD, cuts speech into chunks of at most 28 s at pauses,
decodes each chunk without timestamps and returns one segment per chunk. Silence gives no
text. Runs in `results.json`:

- `hf`: reference runtime, greedy.
- `whispercpp-greedy`: raw whisper-server `/inference`, greedy, no timestamps (parity check
  of the ggml conversion against `hf`).
- `served`: the dev server as configured (adapter + VAD + beam 5). The turbo row in this
  runtime used the same adapter with `ggml-large-v3-turbo.bin` on a temporary port.
- `served-novad`: the adapter with `--no-vad` (fixed 28 s windows), to show what VAD buys.

```sh
# parity check against the backend directly
uv run --script transcribe_server.py --name fn-large-v3 --endpoint http://127.0.0.1:8179/inference \
  --out-dir "$OUT/whispercpp-greedy" --field beam_size=1 --field no_timestamps=true \
  --field response_format=json --manifest $P/fleurs.jsonl $P/voxpopuli.jsonl $P/skn.jsonl
```

Optional extra: `transcribe_qwen3asr.py` runs Qwen/Qwen3-ASR-1.7B (qwen-asr package,
transformers backend, MPS, bf16) on the short sets.

## Converting a Hugging Face Whisper model to ggml (whisper.cpp)

```sh
git clone --depth 1 --branch v1.9.5 https://github.com/ggml-org/whisper.cpp
git clone --depth 1 https://github.com/openai/whisper     # only for mel filter assets
uv run --no-project --with torch --with "transformers<5" --with numpy \
  python whisper.cpp/models/convert-h5-to-ggml.py "$MODELS/fn-large-v3" ./whisper ./out
```

For Finnish-NLP/whisper-large-finnish-v3 this produces a file byte-identical to
the published `ggml-model-fi-large-v3.bin`, so the published file can be used directly.

## Apple Speech framework (`apple/`)

`apple/` is a separate Swift package (build it on its own, never from the repository root)
with a command-line transcriber that reads the same manifests and writes hypotheses that
`score.py` reads unchanged. On-device only: the `sfspeech` engine refuses to run unless
`supportsOnDeviceRecognition` is true and sets `requiresOnDeviceRecognition`.

```sh
cd apple
swift build -c release --package-path . --scratch-path ./.build
B=./.build/release/apple-stt
$B probe fi_FI                      # locales, asset status, authorization (no audio)
$B install fi_FI --dictation        # reserve the locale / download the model assets
$B transcribe --engine dictation --name apple-dictation-fi --out-dir "$OUT/apple-speech" \
  --word-times --manifest $P/fleurs.jsonl $P/voxpopuli.jsonl $P/skn.jsonl $P/longform.jsonl \
  $P/silence.jsonl $P/pauses.jsonl $P/long60.jsonl
$B transcribe --engine dictation --chunk 28 --name apple-dictation-fi \
  --out-dir "$OUT/apple-speech-chunk28" --manifest $P/longform.jsonl $P/silence.jsonl $P/pauses.jsonl $P/long60.jsonl
# vocabulary: --context TERMS.txt (AnalysisContext.contextualStrings);
#             --custom-lm DIR builds an SFCustomLanguageModelData model (fails from a CLI, see below)
```

What macOS 27.2 offers for Finnish (measured with `probe` unless noted):

- `SpeechTranscriber` (the new long-form model): **no Finnish** (45 locales, none `fi`).
- `DictationTranscriber` (the dictation model behind the new `SpeechAnalyzer` API): `fi_FI`
  supported. The assets were already on disk (system dictation); `AssetInventory` reported
  them as only "supported" until `install` reserved the locale, which needed no download.
  No permission prompt or `NSSpeechRecognitionUsageDescription` was needed.
- `SFSpeechRecognizer`: `fi-FI` with `supportsOnDeviceRecognition = true`, but not run: the
  authorization request is attributed to the host app (the terminal or agent host), which
  lacks `NSSpeechRecognitionUsageDescription`, so TCC kills the process. `make-app.sh`
  wraps the tool in an app bundle; `open -W .build/AppleSTT.app --args authorize` and
  clicking Allow would be needed first.
- Word-level times (`audioTimeRange` per word); results arrive as long phrases (40-140 s
  in long files). Almost no punctuation for Finnish despite `.punctuation`.
- Failures: about 4 % of short clips fail with `SFSpeechErrorDomain 1 "RecogFailed"` (the
  speech XPC service restarts); deterministic per clip, sometimes fixed by leading
  silence, so the tool retries with 0.2/0.5/1.0 s of padding and scores a row that still
  fails as empty (5 of 400 FLEURS/VoxPopuli rows).
- A 60 min file in one request completes (40 s) but drops about a quarter of the words;
  28 s chunks halve that loss.
- Vocabulary: `AnalysisContext.contextualStrings` changed nothing on 10 synthetic
  sentences (`say -v Satu`) with 20 technical terms (2/20 terms right with or without; the
  whisper server got 12/20). Building a custom language model failed from a command-line
  tool ("Caller lacks write access to outDirectory" from localspeechrecognition); whether
  a signed app can build one was not tested.

Result (rows `apple-speech*` in `results.json`): WER/CER 2-4x worse than
fn-large-v3 on every set, also with spaces ignored (Apple splits Finnish compounds), and no
words on silence. About 3-4x faster than the whisper server. Whisper stays.
