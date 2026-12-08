# Observer: local LLM summarisation (Finnish in, English out)

The prompts ask for English notes from Finnish input. The keyword lists in
`samples/*.expected.json` were written when the notes were Finnish, so the
`expected_hit` score now under-counts (names, numbers and dates still match);
read the output rather than relying on that score until the lists are translated.

Plain-file prompt templates, JSON schema, samples and a re-run script for a chat model behind an OpenAI-compatible gateway (`OBSERVER_LLM_MODEL` names it; there is no default).

Files
- `prompts/meeting.system.txt`, `prompts/meeting.user.txt` - meeting transcripts. Placeholders: `{{DATE}}` (ISO), `{{WEEKDAY}}` (Finnish, lower case), `{{TRANSCRIPT}}`, `{{PART_NOTE}}` (empty for a single call).
- `prompts/slack.system.txt`, `prompts/slack.user.txt` - Slack threads. Placeholders: `{{DATE}}` (date of first message), `{{WEEKDAY}}`, `{{TRANSCRIPT}}`.
- `prompts/reduce.system.txt`, `prompts/reduce.user.txt` - merge step for chunked meetings. Placeholders: `{{DATE}}`, `{{WEEKDAY}}`, `{{PARTS}}`.
- `prompts/image.system.txt`, `prompts/image.user.txt` - reading a saved image into a text record (not run by `run_eval.py`; the image follows the user message as an `image_url` part). Placeholders: `{{NOTE}}` (the user's note, or "(no note)"), `{{OCR}}` (the recognised text, or "(no text was recognised)").
- `schema.json` - the output schema (sent as `response_format`, strict).
- `samples/` - `meeting_10min`, `meeting_60min`, `slack_thread`, each with `.expected.json` (facts the output must contain). All three are synthetic: an invented team with invented names, written for this evaluation. No real meeting or message is in them.
- `run_eval.py` - runs samples one request at a time, validates the schema, runs grounding heuristics and the expected-facts check. `python3 run_eval.py [sample] [--runs N] [--out DIR] [--chunk-words N] [--json-object]`.

Request parameters
```json
{"model": "MODEL", "temperature": 0.2, "top_p": 0.8, "max_tokens": 8192,
 "chat_template_kwargs": {"enable_thinking": false},
 "response_format": {"type": "json_schema", "json_schema": {"name": "observer_notes", "strict": true, "schema": "<schema.json>"}}}
```
(`run_eval.py` uses max_tokens 4096; use 8192 in the app.) `"reasoning_effort": "none"` is an equivalent switch; keep `chat_template_kwargs` as it is the one proven on this server.

Post-processing the app should do anyway
- Treat `finish_reason == "length"` as failure (JSON is cut off) and retry chunked.
- Replace an owner of "Minä" with the user's name when known; map any "Muut" owner to null (the prompt prevents it nearly always, not provably).
- Show `due_text` to the user; treat `due_date` as a hint (the model resolves weekdays correctly but "ennen perjantaita" is ambiguous).
