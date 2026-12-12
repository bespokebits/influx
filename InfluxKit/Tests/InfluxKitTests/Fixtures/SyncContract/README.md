# Influx Sync contract files

The request and response bodies of the Influx Sync contract, version 4
(`docs/sync-contract.md`). Both sides read these same files:
`SyncServiceContractTests` here, and the server's own tests, so a change on
either side fails before it can break a device.

- `article-page.json`: `GET /v1/articles`, two articles. The first came
  with its feed's first fetch, so it keeps its own time as `arrivedAt`; the
  second arrived later.
- `article-page-caught-up.json`: `GET /v1/articles` with nothing after the
  cursor.
- `article-page-unreachable.json`: `GET /v1/articles` naming a feed the
  server can't reach and hands back (`unreachable`, version 3).
- `feed-list.json`: the body of `PUT /v1/feeds`.
- `session-request.json`, `session-response.json`: `POST /v1/session`.
- `keychain-invitation.json` is the PUT response and POST body at `/v1/session/keychain`.
- `reader-deletion.json`: the optional body of `DELETE /v1/reader`.
- `subscription.json`: `GET /v1/subscription`, and the answer to `POST
  /v1/subscription`, for a reader whose subscription is active.
  `subscription-none.json`: the same for a reader the server knows no
  purchase of (no `expiresAt`).
- `purchase-request.json`: the body of `POST /v1/subscription`. Its signed
  transaction is a placeholder, not a real one.
- `error-subscription-required.json`: the 403 a route that serves feeds
  answers a reader whose subscription isn't active.
  `error-purchase-refused.json`: the 403 a purchase the server doesn't take
  gets.
- `error-unauthorized.json`: an error answer. `error-unknown.json`: one
  with a code this build doesn't know.
- `place-changes.json`: the body of `PUT /v1/places`: a new place, a
  change to one the device last saw at tag 41, and a deletion.
  `place-result.json`: its answer, the change refused because the server
  holds a newer copy. `place-page.json`: `GET /v1/places`. Each envelope is
  a placeholder in the sealed form (a version byte, a key ID and the
  cipher's bytes), not a real sealed place.
- `events.txt`: a stretch of `GET /v1/events`. `event-feed-changed.json`:
  the data of its `feed.changed` event. `place.changed` has `{}`.

Every value is made up and every host is `example.com`. A token here is a
placeholder, never a real one. When the contract changes, change these
files, the types in `Sources/InfluxKit/SyncService` and the document in
the same change.
