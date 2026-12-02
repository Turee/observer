# gbrain

gbrain is one of the memory engines included in Observer, next to
[Cognee](cognee.md). Another engine can be added
(see [Adding a memory engine](../README.md#adding-a-memory-engine)).

Observer talks to a gbrain server that is already running (`gbrain serve
--http`) and does one thing with it: it writes a page. Setting up, upgrading
and configuring the brain, embeddings, fact and event extraction, timelines and
storage are the server's job. Each profile has its own server URL and its own
credential; "several isolated brains" means several servers, one per profile.

## Grant Observer a credential (on the brain's host)

The server must expose `put_page` and `get_page`: run it with `--surface
starter` (or `full`). With `--surface verbs` (the narrowest) Observer cannot
write pages, and `observer profiles check` says so.

On the host that runs the brain, once per profile:

```sh
gbrain mcp grant observer --harness generic --profile memory-writer --source default \
  --skills memory-only --url http://127.0.0.1:7433/mcp \
  --credentials-out ~/.config/observer/work-gbrain.json --json
```

- `--harness generic`: a machine client with the OAuth client-credentials grant
  and one-hour tokens that Observer renews by itself.
- `--profile memory-writer`: scopes read and write, no admin.
- `--source default`: the gbrain source pages are written to and read from.
- `--skills memory-only`: no shared-skill membership.
- `--url`: the server's MCP URL as Observer reaches it.
- `--credentials-out`: the private file (mode 0600) Observer reads. It holds a
  client secret: keep it out of repositories and backups you share.
- Add `--dry-run` to preview, and `--admin-token-file FILE` when the grant must
  go through the running server's owner API (a PGLite brain; on Postgres the
  CLI can write the grant directly while the server runs).
- Do not add `--bound-slug-prefixes`: the server then skips fact and event
  extraction for every page that client writes. `observer profiles check`
  reports a restriction if there is one, names the page kinds it refuses
  (Observer writes under `meetings/`, `slack/saved/` and `notes/`), and fails
  when it admits none of them.

The client name (`observer`) must be unique per server; a second grant with the
same name fails with `client_already_exists`.

## Connect a profile

```sh
observer profiles set work --gbrain-url http://127.0.0.1:7433 \
  --gbrain-credentials ~/.config/observer/work-gbrain.json
observer profiles check work
```

or Settings › Profiles: the server URL, the credentials file and *Check
Connection*. `profiles check` (and doctor, Settings and the health panel)
calls the server's `/health` and `whoami` and shows the client, scopes, server
surface, write source, slug restriction and whether the credential can write
pages. These checks allow each request 10 seconds (doctor: `--timeout`, at
least 10), and the health panel checks all profiles at once. Only the
path of the credentials file is stored in `config.json`; the file is read when
a token is needed, and neither the secret nor a token is ever logged, shown or
written to disk. Empty values for both disconnect a profile.

In `config.json` the connection is the profile's `brain`:
`{"kind": "gbrain", "settings": {"url": "http://127.0.0.1:7433", "credentialsFile": "~/.config/observer/work-gbrain.json"}}`.
The same as options: `observer profiles set work --setting url=URL --setting
credentialsFile=FILE`. A configuration from before profiles named their engine
(`gbrainURL` and `gbrainCredentialsFile` on the profile) loads as this, and the
keys `gbrainURL` and `gbrainCredentials` still work in `observer profiles set`.

Two profiles can never share a server or a credentials file: the same server
URL (also as `localhost` versus `127.0.0.1`, or with a trailing slash or
`/mcp`), even with another client, and the same file (also through a symlink
or another letter case) are refused, because two clients on one server write
into the same brain. A credential whose `mcp_url` names another server than
the profile's is refused before anything is sent (`localhost`, `127.0.0.1` and
`::1` count as the same host).

## What Observer sends

1. `POST <server>/token` with `grant_type=client_credentials` and the client id
   and secret from the file. The token is kept in memory until a minute before
   it expires; on a 401 Observer gets a new one and retries once.
2. `POST <server>/mcp`, stateless MCP over HTTP (`Accept: application/json,
   text/event-stream`, one JSON-RPC request, an SSE answer), `tools/call
   put_page` with the slug, the whole page and a new request id. If the page
   exists (`revision_required`), Observer reads its revision with `get_page`
   and writes again with `expected_revision`. A write the server admitted but
   has not committed (a `write_pending` error, or a `status: "pending"` answer
   for a write deferred behind a refresh) is polled with `get_write_request`
   for up to 120 s; the stage is done only when the receipt says `committed`,
   and a write that ends `conflict`, `failed` or `cancelled`, or is still
   pending, fails the stage so the next run sends the page again.

The server normalises the frontmatter (for example `date` becomes a
timestamp, `trust_tier` and `ingested_at` are added), and remote reads of
meeting text come back wrapped as quoted source material. Pages no longer carry
`facts_backstop: false`: whether facts are extracted is the server's decision.

## What the server is responsible for

- Embeddings: queued and run by the server after each write.
- Fact extraction: queued per page. On Postgres it runs only when a job worker
  runs next to the server (`gbrain jobs supervisor`); without one, the jobs wait
  in the queue. A PGLite server drains them itself every ten minutes.
- Events (chronicle), attendee links and people timelines: an autopilot or
  dream cycle, or `gbrain extract timeline --from-meetings` / `gbrain sweep`
  on the host. `gbrain serve --http` does not do these for remote writes.
  Observer used to run `extract timeline --from-meetings` after every meeting;
  that is now the brain operator's to schedule.
- Upgrades, backups and storage.

## Migration from the Observer-managed brains

Earlier versions created a PGLite brain per profile in
`profiles/<id>/gbrain/` and drove the gbrain CLI. When the new version starts:

- `config.json` still loads; the old per-profile fields (`gbrainHome`,
  `managed`, provider and embedding settings, `factsBackstop`) and
  `gbrainPath` are ignored and dropped the next time the configuration is
  saved. Every profile starts out not connected.
- Sessions and their files stay valid. Sessions that were already ingested
  stay `ingested=done`; new and unfinished ones end at `ingested=blocked`
  until the profile is connected.
- The old `profiles/<id>/gbrain/` folders and `locks/gbrain-*.lock` files are
  left on disk, unused. Observer never reads or deletes them; move their
  contents into your server with gbrain's own tools if you want them, then
  delete them yourself.
- To send a session that went into an old brain to the new server, connect the
  profile and run `observer process <session> --profile <id> --from ingested`
  (the page keeps its slug).
