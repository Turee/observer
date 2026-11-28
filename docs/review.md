# Transcript review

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
   60-minute meeting takes about 20 s (see [eval/review/README.md](../eval/review/README.md) for how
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
hyphenated compound keeps its tail (`pilfoorge-palveluun` →
`Billforge-palveluun`), and for a term of four or more letters a Finnish
case ending glued to it is kept (`pilfoorgessa` → `Billforgessa`); a
closed compound (`laskutuspilfoorge`) and inflections that change the stem
are left as spoken.

## The review chat

Each reviewed meeting has a chat: the reviewer's message comes first, and you
answer in your own words ("pilfoorge is Billforge", "q2 was right as heard",
"I don't know that one", "send it as it is"). The agent corrects the
transcript (and the summary, if there is one) on your word and adds the
correction to the glossary unless you say it was a one-off, records answers,
dismisses questions, releases the meeting, and can look terms up in the
glossary and gbrain (read-only). It corrects only terms that
occur in the transcript, at most twelve per message, and only a pair that sounds
alike goes into the glossary; any other correction is for this meeting only.
To undo a correction, say so ("that was wrong, it was pilforssi"): the heard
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
