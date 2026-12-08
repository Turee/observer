# Development

## Build and test

Requires macOS 27 and Xcode 27 (Swift 6.4).

```sh
swift build
OBSERVER_HOME=/tmp/observer-dev TMPDIR=/tmp/observer-dev-tmp swift test
scripts/build-app.sh            # -> build/Observer.app, signed with "Apple Development"
codesign --verify --deep --strict build/Observer.app
```

`scripts/build-app.sh [output-dir]` makes a release build, assembles the
bundle and signs it with `OBSERVER_SIGN_IDENTITY` (default `Apple Development`; `-`
signs ad hoc) and bundle id `dev.ture.observer`. `OBSERVER_VERSION` sets the
version shown in the app (default: the latest release, kept current by
release-please). macOS ties the microphone and
system-audio grants to the bundle id and signing identity, so keep both
unchanged; an ad hoc signed build may be asked for them again after each
rebuild.

The tests never touch `~/Library/Application Support/Observer`, `~/.gbrain` or
any gbrain server: the server is replaced by an in-memory fake that speaks the
same HTTP contract. Three kinds of test are opt-in:

- The model-backed diarizer test, through environment variables
  (`OBSERVER_DIARIZATION_MODELS`, `OBSERVER_DIARIZATION_WAV`,
  `OBSERVER_DIARIZATION_SPEAKERS`).
- The tests that run Apple Vision's text recognition
  (`OBSERVER_VISION_TESTS=1`), because Vision can take tens of seconds to
  start after an idle period.
- A test that writes, reads back and rewrites a page on a real throwaway
  server (never a brain you care about):

  ```sh
  OBSERVER_LIVE_GBRAIN_URL=http://127.0.0.1:7533 \
  OBSERVER_LIVE_GBRAIN_CREDENTIALS="$HOME/Library/Application Support/Observer/dev-gbrain/observer.json" \
  OBSERVER_HOME=/tmp/observer-dev swift test --filter GbrainLive
  ```

The capture checks are in [capture.md](capture.md#check-that-capture-works).

## Releases

release-please (`.github/workflows/release.yml`) reads the commits on main and
keeps a release PR open with the next version, `CHANGELOG.md`, `version.txt`
and the default version in `scripts/build-app.sh`. Merging that PR tags
`vX.Y.Z` and creates the GitHub Release; the same workflow then tests and builds
Observer.app (signed ad hoc), attaches `Observer-X.Y.Z-macos-arm64.zip` and its
`.sha256`, and adds the install notes. To rebuild the assets of an existing
release, run the workflow by hand (*Actions › Release › Run workflow*) with its
tag.

release-please only sees commits written as
[Conventional Commits](https://www.conventionalcommits.org/); it ignores
others, and opens no release PR until one counts. With a squash merge, the PR
title is the commit message. Before 1.0:

- `fix: ...` bumps the patch version (0.1.0 to 0.1.1).
- `feat: ...` bumps the minor version (0.1.0 to 0.2.0).
- `feat!: ...` or a `BREAKING CHANGE:` footer also bumps the minor version.
- `docs:`, `chore:`, `ci:`, `test:` and `refactor:` make no release.

To release a given version, add a `Release-As: 0.3.0` footer to a commit.

The workflow uses only `GITHUB_TOKEN`, which has two consequences:

- Enable *Settings › Actions › General › Allow GitHub Actions to create and
  approve pull requests* once, or release-please cannot open its PR.
- CI does not run on the release PR at all: events caused by `GITHUB_TOKEN`
  start no workflow, so there is no pending run to approve. To get a CI run
  before merging, close and reopen the PR yourself. Otherwise the only check is
  the `swift test` step of the release workflow, which runs after the merge,
  when the tag and the release already exist.

## Headless checks in the app

The app binary runs these instead of the menu bar app, and exits:

- `--self-test`: a capture check (see
  [capture.md](capture.md#check-that-capture-works)).
- `--resource-check [--out FILE]`: where the bundled prompts were found, to
  verify the resource bundles inside the signed app.
- `--diarization-check --audio FILE --out REPORT`: diarizes a file from inside
  the signed bundle (with `$OBSERVER_HOME`'s settings).
- `--render-snapshots DIR [--renderer hosting|image]`: see below.

## UI snapshots

To review the UI without clicking, render it off-screen with sample data:

```sh
build/Observer.app/Contents/MacOS/Observer --render-snapshots /tmp/observer-snapshots
```

This writes PNGs of the panel (idle, recording with and without system audio,
processing, failed, a meeting that needs answers, microphone denied, an image
on the clipboard, text and an image on the clipboard), each Settings section, the *Save Image* window (filled
in, empty, no image) and a session window's tabs, including the review chat (an
answer typed, a reply streaming, a reply that failed) and a thread saved from
an image (read, and being read), in light and dark. From a source checkout,
`swift build && .build/debug/ObserverApp --render-snapshots DIR` does the same.
It draws an off-screen `NSHostingView`; `--renderer image` uses SwiftUI's
`ImageRenderer` instead, which shows text fields, menus and toggles as
placeholders on macOS.

`scripts/make-promo.sh` turns these snapshots into the README's animation
(`assets/promo.gif`) and `build/promo.mp4`. Run it after a UI change and
commit the GIF; it needs ffmpeg, rsvg-convert and ImageMagick. The snapshots
are always 2x, whatever displays the Mac has.

## Development servers

`scripts/dev-stt-server.sh start|stop|restart|status` runs a local Finnish
speech-to-text server on `http://127.0.0.1:8178/v1` (whisper.cpp with the
Finnish-NLP large-v3 model behind `eval/stt/serve/openai_adapter.py`). It
needs `whisper.cpp`, `ffmpeg` and `uv` from Homebrew, and `start` downloads
the models into `~/Library/Application Support/Observer/dev-stt/`.
`install-service` and `uninstall-service` keep it running as a launchd
service, and `foreground` runs it in the terminal.

`scripts/dev-gbrain-server.sh start|stop|restart|status|grant|grant-fenced`
runs a throwaway gbrain server on `http://127.0.0.1:7533` (PGLite in
`~/Library/Application Support/Observer/dev-gbrain/`, `--surface starter`,
models through the chat endpoint, every gbrain call in an empty environment so
it can never reach `~/.gbrain`). `grant` writes the credential
`dev-gbrain/observer.json` with the grant command in
[gbrain.md](gbrain.md#grant-observer-a-credential-on-the-brains-host);
`grant-fenced` writes `observer-fenced.json` for a client restricted to slug
prefixes, to test how Observer reports such a restriction. Connect a
development profile to the server:

```sh
OBSERVER_HOME=/tmp/observer-dev observer profiles set default --gbrain-url http://127.0.0.1:7533 \
  --gbrain-credentials "$HOME/Library/Application Support/Observer/dev-gbrain/observer.json"
```

The first `start` creates the brain and needs `GBRAIN_DEV_CHAT_MODEL`, the
chat model on the endpoint as `ollama:NAME`; there is no default. The brain
keeps that model: to change it, `stop`, delete the state directory and `start`
again.

`GBRAIN_DEV_DIR=DIR GBRAIN_DEV_PORT=7534` runs a second, separate server (for a
second profile). `scripts/dev-gbrain-server.sh gbrain ARGS` runs the gbrain CLI
against the throwaway brain only. The script refuses port 7433.

## Other scripts

- `scripts/verify-capture.sh` and `scripts/silent-capture-check.sh`: the
  capture checks ([capture.md](capture.md#check-that-capture-works)).
- `scripts/make-icon.sh`: renders `assets/icon.svg` into
  `assets/Observer.icns`. Run it after changing the SVG; it needs
  `rsvg-convert`.
- `scripts/repair-halfrate-track.py IN.wav OUT.wav`: repairs a system track
  recorded by an earlier version while the output device ran at half the
  assumed sample rate.

## Prompts

The summary prompts and the JSON schema are in
`Sources/ObserverCore/Resources/llm`, copies of `eval/llm/prompts` and
`eval/llm/schema.json` (a test keeps them identical). The reviewer's and the
review chat's prompts are in `Sources/ObserverAgent/Resources/review`.

## Evaluations

Each has its own notes on method and results:

- [eval/stt/README.md](../eval/stt/README.md): Finnish speech-to-text models.
- [eval/llm/README.md](../eval/llm/README.md): the summary prompts and schema.
- [eval/review/README.md](../eval/review/README.md): the transcript reviewer,
  on synthetic meetings with a fake gbrain and the real chat model
  (`swift build --product review-eval`).
