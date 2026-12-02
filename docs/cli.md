# The `observer` CLI

`observer` is `.build/debug/observer` after `swift build`, or `swift run
observer`. `observer <command> --help` prints each command's options.

```sh
observer profiles list | use <id> | remove <id>
observer profiles add <id> [--name N] [--engine KIND] [--setting KEY=VALUE ...]
observer profiles set <id> [--name N] [--engine KIND] [--setting KEY=VALUE ...]
observer profiles set <id> <name|engine|KEY> <value>
observer profiles add|set <id> [--gbrain-url URL --gbrain-credentials FILE]   # gbrain's settings
observer profiles check [<id>]
observer sessions list [--profile <id>]
observer sessions show <session> [--profile <id>]
observer sessions delete <session> [--yes] [--permanently] [--profile <id>]
observer import-audio --mic F --system F [--title T] [--started-at ISO8601] [--profile <id>]
observer capture-text --kind slackThread|note [--title T] (--file F | --stdin | --clipboard) [--profile <id>]
observer capture-text --kind slackThread|note [--title T] (--image F | --clipboard-image) [--note "<note>"] [--profile <id>]
observer process <session> [--profile <id>] [--from transcribed|reviewed|summarized|ingested]
observer review <session> [--send | --dry-run] [--profile <id>]
observer chat <session> [-m "<message>" | --delete] [--profile <id>]
observer speakers list <session> [--profile <id>]
observer speakers name <session> <number> "<Name>" [--profile <id>]
observer speakers voiceprints | forget <id-or-name> [--profile <id>]
observer speakers models [--download]
observer speakers probe <file> [--threshold N,...] [--fa N,...] [--compare FILE] ...
observer config show | set <key> <value>
observer doctor [--timeout S]
```

- A session can be named by its full id, `latest`, or a unique part of the id.
- `--profile` defaults to the active profile.
- Data lives under `$OBSERVER_HOME` (default
  `~/Library/Application Support/Observer`); see
  [configuration.md](configuration.md#files).
- `sessions delete` moves the session's folder to the Trash after asking;
  `--yes` skips the question and `--permanently` removes the folder for good.
  The page it sent to the memory engine, voice prints enrolled from it and
  glossary terms learned from it stay.
- `speakers probe` diarizes one audio file with the given clustering settings
  and prints the speakers found. It is for tuning and changes nothing.
- `doctor` checks the configuration, the bundled prompts, the diarization
  models, every profile's memory engine connection and the chat and
  speech-to-text providers. `--timeout` is the seconds to wait for each
  provider (default 3; a memory engine check always gets at least 10). It
  never prints a key, a secret or a token.

There is no `record` command on purpose: a recording started from a terminal
would have its permissions attributed to the terminal app.

What the commands do is described with the feature they belong to:
[pipeline.md](pipeline.md) (`process`, `capture-text`),
[review.md](review.md) (`review`, `chat`), [speakers.md](speakers.md)
(`speakers`), [gbrain.md](gbrain.md) and [cognee.md](cognee.md) (`profiles`) and
[configuration.md](configuration.md) (`config`).
