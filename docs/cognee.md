# Cognee

[Cognee](https://github.com/topoteretes/cognee) is one of the memory engines
included in Observer, next to [gbrain](gbrain.md). Observer talks to a Cognee
REST API server that is already running (the `cognee/cognee` image, or `cognee`
started as an API server) and writes each page as one document in a dataset.
Building the knowledge graph (entity extraction, embeddings), the LLM and
embedding models, storage, upgrades and backups are the server's job.

Each profile writes to its own dataset. Two profiles may use the same server
with different datasets, but never the same dataset on the same server.

Use the REST API server's address, not the MCP server's (`cognee-mcp`): the
MCP server is a separate process with other endpoints.

## Connect a profile

```sh
observer profiles set work engine cognee
observer profiles set work --setting url=http://127.0.0.1:8000 --setting dataset=work
observer profiles check work
```

or Settings › Profiles: pick *Cognee* as the memory engine, then the server
URL, the dataset and *Check Connection*.

| Setting | Required | Meaning |
|---|---|---|
| `url` | yes | The REST API server, `http(s)://host[:port]`. A trailing `/`, `/api` or `/api/v1` is removed. |
| `dataset` | yes | The dataset pages are written to and searched in: letters, digits, `_` and `-`. The first page creates it. |
| `apiKeyFile` | no | Only for a server that requires authentication: a file holding a Cognee API key, sent as `X-Api-Key`. |

In `config.json`:
`{"kind": "cognee", "settings": {"url": "http://127.0.0.1:8000", "dataset": "work"}}`.
Switching a profile from gbrain to Cognee clears its gbrain settings.

### Authentication

A server started with `REQUIRE_AUTHENTICATION=false` accepts requests without
a credential; leave `apiKeyFile` unset. Otherwise create an API key on the
server (`POST /api/v1/auth/api-keys` as the user Observer should act as),
write it to a private file (mode 0600) and set `apiKeyFile` to that path. The
key is read from the file for each request and is never logged, shown or
written anywhere else.

`profiles check` (and doctor, Settings and the health panel) calls `/health`
and `/api/v1/auth/me`, then looks up the dataset, and shows the server version,
the user the requests act as, the dataset's id and document count, and the
state of its last graph build.

## What Observer sends

A page is uploaded as the file `<slug with / as __>.md` (Cognee names the
document after the file without its extension, for example
`meetings__2026-01-02-roadmap-abc123`), with the node set `["observer", slug]`
and the metadata `{"observer_slug": slug}`.

1. `GET /api/v1/datasets`, then `GET /api/v1/datasets/{id}/data` (all pages) to
   find the document Observer wrote for the slug, by its `observer_slug`, or
   else by its name.
2. A new page: `POST /api/v1/add` (multipart), then `POST /api/v1/cognify`
   with `runInBackground: true`. The stage is done once the document is
   stored; the graph is built afterwards, which takes minutes with a local
   model.
3. A changed page: `PATCH /api/v1/update` with the new content. The document
   keeps its id, node set and metadata; the server rebuilds its part of the
   graph before it answers, so this can take minutes (Observer allows 30). An
   update that ends `failed` fails the stage, and the next run sends the page
   again.
4. An identical page (same MD5 as the stored `contentHash`) changes nothing.
   If its graph was never built (an earlier background build failed), a
   background build is started again.

`ingest.json` records `status` (`added`, `updated` or `unchanged`), the
content hash as `revision`, and in `details` the dataset and document ids,
the graph state and the pipeline run id.

Adding changed content under the same file name would make a second document
rather than replace the first (Cognee 1.6.11 does this, whatever its API
description says), which is why Observer looks the document up and uses
`update`.

## Search during review

The transcript reviewer searches the dataset with `POST /api/v1/search`,
`searchType: CHUNKS`: vector search over the chunks, with no LLM call. Each
hit is one document; its slug is the page's slug, or for documents other tools
added, their first node-set tag or their document name. Cognee records each
query in the user's search history (`GET /api/v1/search`).

## Moving from gbrain

Observer does not copy pages between engines. Export what you need from
gbrain and add it to Cognee with Cognee's own tools, then switch the profile
to Cognee. To send sessions Observer wrote before to the new engine, run
`observer process <session> --profile <id> --from ingested` for each.
