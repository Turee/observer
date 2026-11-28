# Processing pipeline

Each session folder holds the files the stages write; they are listed in
[configuration.md](configuration.md#files).

`observer process` runs the stages that are not done yet, in order, and
records each stage's state (`pending`, `running`, `done`, `failed` with the
error) in `meta.json`. A finished session is left alone; a failed stage runs
again on the next call; `--from` forces a stage and the ones after it. Only one
pipeline runs at a time, across the app and the CLI (`locks/pipeline.lock`):
the model servers take one request at a time, and two runs must not work on
the same session. A run that had to wait reloads the session and skips what
the other finished.

1. **transcribed** (meetings): first the system track is diarized (see
   [Speakers](speakers.md)). Then each track goes to the speech-to-text endpoint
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
2. **reviewed** (meetings): see [Transcript review](review.md).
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
   server with `put_page` (see [gbrain](gbrain.md)); the receipt goes to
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

The panel's *Save Image…* (see [Using the app](app.md#saved-threads-and-images)), `observer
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
