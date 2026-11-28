# Speakers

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
