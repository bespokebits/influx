# Influx Sync contract, version 1

Influx Sync is an optional server. It fetches a reader's feeds and gives each of the reader's devices one list of articles, in one order. A device that doesn't use it fetches its own sources, as before.

This document is the contract between the app and the server: the endpoints, the bodies and the rules. The bodies are Swift types in InfluxKit (`InfluxKit/Sources/InfluxKit/SyncService/`). The files in `InfluxKit/Tests/InfluxKitTests/Fixtures/SyncContract/` are examples of every body; the app's tests and the server's tests both read them, so the two sides agree byte for byte on what each body says. The examples here use `example.com`.

Version 1 covers the reader session, feeds and the subscription. Accounts, posts and actions come later (see "Not yet").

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
| `subscription_required` | 403 | The route serves feeds only while the reader's subscription is active, and it isn't (see "The subscription"). |
| `purchase_refused` | 403 | The server doesn't take the purchase the device handed it. |
| `not_found` | 404 | No such endpoint or object. |
| `method_not_allowed` | 405 | The endpoint exists, but not with this method. |
| `too_large` | 413 | The body is larger than the endpoint takes. |
| `rate_limited` | 429 | Too many requests. `Retry-After` says when to try again. |
| `server_error` | 500 | The server failed. |
| `unavailable` | 503 | The server can't answer now. `Retry-After` may say when to try again. |

## The reader session

A reader signs in to the server with Sign in with Apple. Each device has its own session.

**`POST /v1/session`** signs a device in. The app sends the identity token Sign in with Apple gave it, and the nonce of that sign-in in the clear:

```json
{"identityToken": "header.payload.signature", "nonce": "nonce-0123456789"}
```

The answer holds the device's session and the reader it belongs to:

```json
{"reader": {"id": "reader-0001"}, "session": "session-0123456789"}
```

- `session` is the bearer token for every later request from this device. The server keeps only its SHA-256.
- `reader.id` is the server's own ID for the reader. It names no person. The same Apple account is always the same reader, whichever of the two apps (Influx or Influx Preview) signs in.

**The nonce.** The app makes a new random nonce for each Sign in with Apple request: 16 to 256 bytes of UTF-8. It sets the request's `nonce` to the lowercase hexadecimal SHA-256 of those bytes, so the identity token's `nonce` claim is that hash, and it sends the nonce itself, in the clear, as `nonce`. The server takes the SHA-256 of the UTF-8 bytes of `nonce`, writes it as 64 lowercase hexadecimal digits, and compares that with the token's `nonce` claim byte for byte, in constant time. For `nonce-0123456789` the claim is `bbaa7c64cea7af5c30f5a60798e7c7bf19980712e2f60fb710f292ecc9b34221`. A token without a `nonce` claim is refused.

**What the server checks.** The token's signature is RS256, made with one of the keys Apple publishes at `https://appleid.apple.com/auth/keys`; its issuer is `https://appleid.apple.com`; its audience is the bundle ID of one of the two apps; it hasn't expired and wasn't issued in the future (with a few seconds' allowance for clocks); it names an Apple account (`sub`); and its nonce agrees, as above. Each identity token signs in once: the server refuses a token it has already accepted, so a device that has to sign in again asks Sign in with Apple again.

**The answers.**

- A token that fails any check gets 401 `unauthorized`. The answer never says which check failed.
- A body that isn't a `SessionRequest`, or a nonce of the wrong length, gets 400 `bad_request`. A body over 16 KiB gets 413 `too_large`.
- Too many sign-in attempts, from one address or from everyone, get 429 `rate_limited` with `Retry-After` in seconds.
- When the server can't read Apple's keys, it answers 503 `unavailable` with `Retry-After`. The token may be good, so the app tries again then, with a new sign-in.

**A session ends** when the device signs out, when the reader is deleted, or when it goes unused for 180 days: the server then refuses it with 401 and forgets it. A device whose session gets 401 signs in again.

**`DELETE /v1/session`** signs this device out: the server forgets its session. Other devices stay signed in. The answer is 204 with no body.

**`DELETE /v1/reader`** deletes the reader and everything the server holds for them, and ends every device's session. The answer is 204 with no body.

Before it deletes, the app should sign in with Apple once more and send that result, so the server can also end the app's authorization at Apple, as Apple asks of apps that offer Sign in with Apple:

```json
{"authorizationCode": "code-0123456789", "identityToken": "header.payload.signature", "nonce": "nonce-9876543210"}
```

- The server checks the identity token and its nonce as at sign-in, and the token must name the same Apple account as the reader; otherwise the answer is 401 and nothing is deleted.
- It then deletes the reader and uses the authorization code to revoke the app's authorization at Apple. Apple takes a code once, within five minutes, so the app sends the result straight away. The code must come from the same Sign in with Apple result as the identity token: one for another Apple account revokes nothing.
- The body is optional. Without it, the reader is deleted all the same, and the authorization at Apple stays until the person ends it in their Apple account's settings.
- When a later version holds accounts for the reader, the server signs each one out at its service first. If it can't yet, the answer is 503 `unavailable` with `Retry-After`, and nothing is deleted.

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
- The stream ends when the reader's subscription does (see "The subscription"). A device that opens it again gets `subscription_required` (403).

## The subscription

The app is free. A server may serve a reader's feeds only while the reader pays for Influx Sync, an auto-renewable subscription bought in the app with StoreKit. While a subscription is required, `PUT /v1/feeds`, `GET /v1/articles` and `GET /v1/events` answer `subscription_required` (403) to a reader whose subscription isn't active. Every other route answers whatever the subscription: sign-in, sign-out, deletion and the two below. A server can run without the requirement; it then serves every reader and says so.

**`GET /v1/subscription`** reads the reader's subscription:

```json
{"accountToken": "11111111-2222-4333-8444-555555555555", "active": true, "expiresAt": "2026-12-31T09:30:00.000Z", "required": true}
```

- `accountToken` is the token a purchase must carry: the app passes it to StoreKit as `Product.PurchaseOption.appAccountToken(_:)`. It is a UUID in lower case, the same on every device of the reader and in both apps, and the same again for the same Apple account after the reader is deleted and signs in anew. A purchase without it, or with another reader's, doesn't count for this reader.
- `required` is false on a server that serves every reader.
- `active` is whether the subscription is active now, by the App Store's account of it: a paid period, or Apple's billing grace period. A refund or a revocation ends it.
- `expiresAt` is the end of the paid period the server knows of; it is left out when the server knows of no purchase.
- The server serves the reader's feeds when `active` is true or `required` is false.
- Reading a subscription that isn't active asks the server to check it with the App Store soon, so a device that just renewed finds out without handing the purchase again.

**`POST /v1/subscription`** hands the server a purchase, the signed transaction StoreKit gave the app (`VerificationResult.jwsRepresentation`), as it came:

```json
{"signedTransaction": "header.payload.signature"}
```

The answer is the subscription as the server then knows it, the body of `GET /v1/subscription`. The app hands the server every transaction of the subscription it sees: after a purchase or a restore, from `Transaction.currentEntitlements` after launch and whenever the server doesn't serve the reader or knows an earlier end, and from `Transaction.updates`. It hands a transaction over again until the server has answered for it (ADR 0051).

- The server takes the purchase only when the App Store signed it (the certificate chain leads to Apple's root), it is for this app and one of the server's subscription products, in an environment the server takes, and it carries this reader's `accountToken`. Otherwise the answer is `purchase_refused` (403), the same whichever check failed.
- One purchase serves one reader. A purchase that already serves another reader is refused.
- Handing the same purchase again changes nothing, and neither does an older copy of one the server already has.
- A body over 32 KiB is `too_large` (413); a body that isn't the object above is `bad_request` (400).

**After a subscription ends.** The server keeps the reader, their sessions and their feed list. Thirty days after the subscription stopped being active it drops the feed list; a device sends it again once the server serves the reader. A device that gets `subscription_required` fetches the reader's feeds itself, as it does without a session, and asks the server again later.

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
