# Using the app

Observer lives in the menu bar (an eye with three stalks) and asks for nothing
at launch. The [quick start](../README.md#quick-start) gets it running; this
page covers the rest. Before you record anyone, read
[Responsible use](../README.md#responsible-use).

## Recording

Click the icon, type an optional title and press *Start recording* (⌘R). The
icon turns into a red dot with the elapsed time, and the panel shows a level
meter per track. If the system meter stays empty for a few seconds, nothing is
playing or system audio recording is not allowed.

Press *Stop recording*: processing (diarization, transcription, review,
summary, the memory engine) starts in the background, one session at a time,
with the stage and progress in the panel. Failures show the error and a retry
button. Recordings and processing interrupted by a crash or Quit resume at the
next launch.

**Wear headphones if you can.** Without them the microphone also hears the
other side. Echo suppression removes that echo only when both tracks are
recognised nearly word for word at the same moment, and it keeps anything it
is unsure about, so some echo can remain in the transcript as your own words
(see [pipeline.md](pipeline.md)).

## Sessions

Each session row has *Open Summary*, *Open Transcript*, *Name Speakers…*,
*Open Review Chat*, *Show in Finder*, *Retry Processing*, *Delete Review
Chat…* and *Delete Session…* in its ⋯ menu.

The session window shows the summary, decisions, action items and open
questions (written in English, under English section headings) and the
transcript. On the *Speakers* tab each speaker has up to three audio samples
to play, so you can tell who it is by ear; naming a speaker saves their voice
print in the profile, relabels the transcript and summary, and updates the
page (see [speakers.md](speakers.md)). The *Review* tab is the meeting's
review chat (see [review.md](review.md#the-review-chat)).

*Delete Session…* asks in the row, then moves the session's folder
(recording, transcript, summary, review and chat) to the Trash. The page it
sent to the memory engine, voice prints enrolled from it and glossary terms
learned from it stay. A session cannot be deleted while it is recorded or
processed.

The files are in
`~/Library/Application Support/Observer/profiles/<profile>/sessions/` (see
[configuration.md](configuration.md#files)).

## Questions about a transcript

When a meeting's review asks something, its row says *Needs your answers* with
the time it will be summarised and sent anyway, the menu bar icon turns into a
question mark bubble and the panel's header names the meeting; there is no
sound and no notification. *Answer in the review chat* (or a double-click on
the row) opens the session window on its *Review* tab. A meeting that no
longer waits but still has open questions says *Questions open*. The app sends
a waiting meeting on by itself when its time is up: at launch, at the deadline
(looked at again at least every ten minutes) and after the Mac wakes.

## Saved threads and images

Copy a chat thread and press *Save as Thread* in the panel; it is summarised
and saved like a meeting.

An image (a screenshot of a thread or a document, a diagram, a photo of a
whiteboard) is saved the same way: when the clipboard holds one, the panel
offers *Save Image…*, which opens a window with a preview, an optional title
and an optional note for context (what the screenshot shows, who is in the
thread, what to pay attention to). Its text is recognised on this Mac, the
chat model puts it in order and describes what is not text, and the result is
summarised like a pasted thread (see [pipeline.md](pipeline.md#saved-images)).

The panel looks only at the clipboard's list of types; the text or image
itself is read when you click, so opening the panel never shows macOS's
pasteboard alert. With both text and an image on the clipboard, each has its
own row and either can be saved.

From the CLI: `observer capture-text` (see [cli.md](cli.md)).

## Profiles

Settings › Profiles › *Add a profile*: a name, and optionally the memory
engine's settings (for gbrain the server URL and credentials file; see
[gbrain.md](gbrain.md)). With more than one engine in the build, the form also
offers the engine. Profiles are isolated: separate sessions, voice prints,
glossary and memory engine connection. Switch the active profile in the panel
(not while recording). The same from the CLI is in
[configuration.md](configuration.md#profiles).

Search and query happen in the memory engine itself (for gbrain or Cognee
their own CLI, MCP clients or agents). Observer only writes pages.

## Settings

- **General**: *Launch at login* and *Notify when processing finishes*; both
  are off, and macOS registers or asks only when you switch them on. Also
  *Transcript review*: the review on or off (`review.enabled`) and *Wait for
  answers* (`review.autoIngestHours`: do not wait, or 1 to 48 hours; 8 by
  default).
- **Profiles**: the profiles and their memory engine connections, with *Check
  Connection*.
- **Endpoints**: the chat and speech-to-text providers and their settings.
  The menu beside each *Model* field lists the models the endpoint serves,
  asked with the settings as typed, and the line under it says whether the
  endpoint lists the model chosen. A model it does not list may still work:
  some servers serve any name.
- **Health**: the doctor checks (the speech-to-text and chat providers, every
  profile's memory engine connection, the diarization models, microphone
  permission, system audio).

## Local Network access

The default chat endpoint is `http://127.0.0.1:11434/v1` and needs nothing. An
endpoint on another machine in your network is reached from inside the app
bundle, so macOS's Local Network privacy applies to it; the CLI is not
affected because Terminal already has it. If processing fails with "The
Internet connection appears to be offline", or the panel says macOS blocked
the local network, switch Observer on under System Settings › Privacy &
Security › Local Network, then press Retry on the session.
