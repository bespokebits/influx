# Influx Sync contract files

The request and response bodies of the Influx Sync contract, version 1
(`docs/sync-contract.md`). Both sides read these same files:
`SyncServiceContractTests` here, and the server's own tests, so a change on
either side fails before it can break a device.

- `article-page.json`: `GET /v1/articles`, two articles. The first came
  with its feed's first fetch, so it keeps its own time as `arrivedAt`; the
  second arrived later.
- `article-page-caught-up.json`: `GET /v1/articles` with nothing after the
  cursor.
- `feed-list.json`: the body of `PUT /v1/feeds`.
- `session-request.json`, `session-response.json`: `POST /v1/session`.
- `reader-deletion.json`: the optional body of `DELETE /v1/reader`.
- `error-unauthorized.json`: an error answer. `error-unknown.json`: one
  with a code this build doesn't know.
- `events.txt`: a stretch of `GET /v1/events`. `event-feed-changed.json`:
  the data of its `feed.changed` event.

Every value is made up and every host is `example.com`. A token here is a
placeholder, never a real one. When the contract changes, change these
files, the types in `Sources/InfluxKit/SyncService` and the document in
the same change.
