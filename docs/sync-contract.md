# Influx Sync contract, version 1

Influx Sync is an optional server. It fetches a reader's feeds and gives each of the reader's devices one list of articles, in one order. A device that doesn't use it fetches its own sources, as before.

This document is the contract between the app and the server: the endpoints, the bodies and the rules. The bodies are Swift types in InfluxKit (`InfluxKit/Sources/InfluxKit/SyncService/`). The files in `InfluxKit/Tests/InfluxKitTests/Fixtures/SyncContract/` are examples of every body; the app's tests and the server's tests both read them, so the two sides agree byte for byte on what each body says. The examples here use `example.com`.

Version 1 covers the reader session and feeds. Accounts, posts, actions and the subscription come later (see "Not yet").

## Requests and answers

- **Every path** starts with `/v1/`.
- **Every request** except `POST /v1/session` carries the device's session: `Authorization: Bearer <session>`. A request without one, or with one the server doesn't hold, gets 401.
- **Bodies are JSON** (`Content-Type: application/json`), UTF-8.
- **Dates** are ISO 8601 in UTC with milliseconds: `2026-12-01T08:15:03.417Z`. A reader of a body also accepts a date without fractional seconds, or with an offset, as the instant it names. A date written back is rounded to the millisecond, so a date that passes through a device or the server comes back the same.
- **Unknown members** in a body are ignored, so either side can add a member without breaking the other.
- **Errors** are `{"error": "<code>"}` with an HTTP status that agrees with the code. A code a reader doesn't know is handled by its status.

| Code | Status | Meaning |
|---|---|---|
| `bad_request` | 400 | The body or a parameter is malformed. |
| `unauthorized` | 401 | No session, or one the server doesn't hold. |
| `not_found` | 404 | No such endpoint or object. |
| `method_not_allowed` | 405 | The endpoint exists, but not with this method. |
| `too_large` | 413 | The body is larger than the endpoint takes. |
| `rate_limited` | 429 | Too many requests. `Retry-After` says when to try again. |
| `server_error` | 500 | The server failed. |
| `unavailable` | 503 | The server can't answer now. `Retry-After` may say when to try again. |

## The reader session

A reader signs in to the server with Sign in with Apple. Each device has its own session.

**`POST /v1/session`** signs a device in. The app sends the identity token Sign in with Apple gave it and the nonce it gave Sign in with Apple, in the clear (the token carries the nonce's SHA-256):

```json
{"identityToken": "header.payload.signature", "nonce": "nonce-0123456789"}
```

The answer holds the device's session and the reader it belongs to:

```json
{"reader": {"id": "reader-0001"}, "session": "session-0123456789"}
```

- `session` is the bearer token for every later request from this device. The server keeps only its SHA-256.
- `reader.id` is the server's own ID for the reader. It names no person.

**`DELETE /v1/session`** signs this device out: the server forgets its session. Other devices stay signed in. The answer is 204 with no body.

**`DELETE /v1/reader`** deletes the reader and everything the server holds for them, and ends every device's session. The answer is 204 with no body.

## Feeds

**`PUT /v1/feeds`** replaces the reader's whole feed list. Each feed is named by its address:

```json
{"feeds": ["https://example.com/feed.xml", "https://example.com/blog/atom.xml"]}
```

The answer is 204 with no body. A feed the list no longer names stops being served to this reader.

- **At most 500 feeds.** A longer list is refused whole with `too_large` (413), and so is a body over 2 MiB.
- **Each address is at most 2,048 bytes** of UTF-8. A longer one, or one that isn't an `http` or `https` address with a host, refuses the whole list with `bad_request` (400), and nothing changes.
- **The server fetches only feeds at a public name**: no user or password in the address, the scheme's own port, and a host that is a dotted public name, not an IP address in any spelling and not a local name (`localhost`, `.local`, `.internal`, `.home.arpa` and the like). A well-formed address the server doesn't fetch is left out and the rest of the list is taken; the device goes on fetching that feed itself. A device can tell which these are before it sends the list: `SyncServiceFeedAddress.normalized` in InfluxKit applies the same rule.
- **Each address is kept in one form**, the one a device keeps for a new subscription: https, scheme and host in lower case, no fragment, `/` for an empty path, and neither a final dot on the host nor the scheme's own port. `http://Example.com:80/feed.xml` becomes `https://example.com/feed.xml`. Articles name their feed in this form.

**`GET /v1/articles?after=<cursor>&limit=<n>`** reads the articles of the reader's feeds that the server stored after `cursor`, oldest first. Without `after`, it reads from the start. `limit` caps how many come back; the server may send fewer.

```json
{
  "articles": [
    {
      "arrivedAt": "2026-12-01T08:15:03.417Z",
      "feed": "https://example.com/feed.xml",
      "item": {
        "authorAvatar": "https://example.com/icon.png",
        "authorHandle": "example.com",
        "authorName": "A. Writer",
        "body": "The opening of the second article, with a picture.",
        "fetchedAt": "2026-12-01T08:15:03.417Z",
        "kind": "article",
        "links": [],
        "media": [{"height": 800, "kind": "image", "url": "https://example.com/images/lighthouse.jpg", "width": 1200}],
        "mergeKey": "tag:example.com,2026:second-article",
        "onlyInBookmarks": false,
        "publishedAt": "2026-12-01T08:10:00.000Z",
        "remoteID": "tag:example.com,2026:second-article",
        "sortDate": "2026-12-01T08:10:00.000Z",
        "sourceID": "https://example.com/feed.xml",
        "title": "The second article",
        "url": "https://example.com/2026/12/second-article"
      }
    }
  ],
  "next": "c2VxOjQy"
}
```

- `next` is the cursor for the next request. Cursors are opaque: the app only ever sends one back as `after`. When nothing newer is stored, `articles` is empty and `next` is the cursor the request sent. A cursor the server didn't write is `bad_request` (400).
- `limit` is 100 when the request gives none, and at most 500: a larger one reads 500 articles. A limit below 1 is `bad_request` (400).
- `feed` is the feed's address, in the form the server keeps it (see `PUT /v1/feeds`). It names the source the article is shown under.
- **Kept 30 days.** The server keeps an article for 30 days after its `arrivedAt`, and a feed nobody follows for 7 days.
- **A feed added later.** When a reader starts to follow a feed the server already holds for someone else, the articles the server keeps for it come after the reader's cursor, once on each device, at their own `arrivedAt`. A feed followed, dropped and followed again sends them again; a device already has them by merge key.
- `arrivedAt` is the article's **position**: the time the server first stored it. Every device places the article there. The articles of a feed's first fetch keep their own time instead (their publish date, never later than the fetch), so adding a feed doesn't put its whole history at the bottom.
- `item` is InfluxKit's `Item` as the server's feed reader made it: its merge key, its dates and its media with their pixel sizes. Its JSON is `Item`'s own coding, so `remoteID`, `kind`, `mergeKey`, `authorName`, `authorHandle`, `body`, `publishedAt`, `fetchedAt`, `sortDate`, `media`, `links` and `onlyInBookmarks` are always present, and an optional member is left out rather than sent as `null`. The server leaves out `id` and sets `sourceID` to the feed's address; a device files the item under its own source for that feed.
- The server holds no reading position and no read state. Those stay with the reader's devices and their iCloud data.

**A late article.** An article can reach a device a few seconds after newer rows are already on its screen. A device holds a served article whose `arrivedAt` is less than 60 seconds old below the last row on its screen, so two devices never differ by more than that.

## The change stream

**`GET /v1/events`** is a `text/event-stream` that tells a device when to read. An event carries no article; the device reads `GET /v1/articles` after its cursor.

```
event: ready
data: {}

: keepalive

event: feed.changed
data: {"feed":"https://example.com/feed.xml"}

```

- `ready` comes once, when the stream is subscribed. The server doesn't replay what happened while a device had no stream, so the device reads after its cursor on every `ready`.
- `feed.changed` names a feed of the reader that gained articles, or one a device of the reader just started to follow.
- A keepalive comes at least every 30 seconds.
- A reader can hold 4 streams at once. Another is refused with `rate_limited` (429) and `Retry-After`.
- A line starting with `:` is a keepalive. Unknown events and unknown members of an event's data are ignored.

## Not yet

These endpoints belong to later versions of this document. They are listed so the paths are known; their bodies are not fixed yet.

| Endpoint | What it will do |
|---|---|
| `GET /v1/accounts` | The social accounts the server holds for the reader. |
| `POST /v1/accounts` | Start signing an account in for the server. |
| `GET /oauth/callback` | Where a service sends the browser after the reader approves; it returns to the app with a one-time ticket. |
| `POST /v1/accounts/confirm` | Attach the approved account, with that ticket. |
| `DELETE /v1/accounts/{id}` | Remove an account: the server signs out at the service and deletes its posts. |
| `GET /v1/posts?after=<cursor>` | The posts of the reader's held accounts. |
| `POST /v1/actions` | Like, boost or bookmark a post through a held account. |
| `GET /v1/subscription` | Whether the reader's Influx Sync subscription is active, and until when. |
