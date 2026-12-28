# Influx Sync contract, version 6

Influx Sync is an optional server. It fetches a reader's feeds and gives each of the reader's devices one list of articles, in one order, and it carries the reader's place in each timeline between their devices, sealed so that it can't read it. A device that doesn't use it fetches its own sources, as before, and its places go through iCloud alone.

This document is the contract between the app and the server: the endpoints, the bodies and the rules. The bodies are Swift types in InfluxKit (`InfluxKit/Sources/InfluxKit/SyncService/`). The files in `InfluxKit/Tests/InfluxKitTests/Fixtures/SyncContract/` are examples of every body; the app's tests and the server's tests both read them, so the two sides agree byte for byte on what each body says. The examples here use `example.com`.

Version 6 covers the reader session, automatic sign-in, feeds, the feeds the server can't reach, the subscription and places. The server holds no social account: each device fetches its Bluesky and Mastodon accounts itself.

**Versions.** A later version of this document adds endpoints, events and members; a change a device of an earlier version would misread gets new paths instead. Version 1 had the reader session, feeds and the subscription. Version 2 (2026-12-06) adds places (`/v1/places`) and the `place.changed` event, and nothing of version 1 changed, so every path still starts with `/v1/`. A device of version 1 never asks for places and ignores the new event, as it ignores every unknown event. Version 3 (2026-12-10) adds `unreachable` to the article page (see "A feed the server can't reach"). A device of version 2 ignores it, as it ignores every unknown member, and a device of version 3 reads a page without it as naming no feed. Version 4 (2026-12-12) adds the two methods at `/v1/session/keychain`. Earlier clients keep signing in with Apple. Version 5 adds an optional pair of cursors to a successful place save. Earlier clients ignore it. With an earlier server a device reads back its own saves as before. Version 6 adds optional publisher metadata on the last article page. Earlier clients ignore it.

## Requests and answers

- **Every path** starts with `/v1/`.
- **Every request** except `POST /v1/session` and `POST /v1/session/keychain` carries the device's session: `Authorization: Bearer <session>`. A request without one, or with one the server doesn't hold, gets 401.
- **Bodies are JSON** (`Content-Type: application/json`), UTF-8.
- **Dates** are ISO 8601 in UTC with milliseconds: `2026-12-01T08:15:03.417Z`. A reader of a body also accepts a date without fractional seconds, or with an offset, as the instant it names. A date written back is rounded to the millisecond, so a date that passes through a device or the server comes back the same.
- **Unknown members** in a body are ignored, so either side can add a member without breaking the other.
- **Errors** are `{"error": "<code>"}` with an HTTP status that agrees with the code. A code a reader doesn't know is handled by its status.

| Code | Status | Meaning |
|---|---|---|
| `bad_request` | 400 | The body or a parameter is malformed. |
| `unauthorized` | 401 | No session, or one the server doesn't hold. |
| `subscription_required` | 403 | The route serves feeds and places only while the reader's subscription is active, and it isn't (see "The subscription"). |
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

### Automatic sign-in with iCloud Keychain

While the feed switch is on, a device signed in with Apple can invite other devices. Each receives an independent session. The server accepts two additional requests.

- **`PUT /v1/session/keychain`** carries the existing session and no body. It returns 200 with a `KeychainInvitation` containing `user` (the subject of the verified Apple identity) and `grant` (32 bytes in unpadded base64url). Repeating the request returns the same invitation. A session obtained through an invitation cannot issue one and gets 400.
- **`POST /v1/session/keychain`** carries that JSON object without a bearer. It returns 200 with a fresh `SessionResponse` for the same reader. It has the same body limit and rate limits as signing in with Apple. A wrong grant or user, or a signed-out, deleted or expired issuer, gets 401. Exchanging an invitation does not extend the issuing session. Both responses use `Cache-Control: no-store`.

The invitation is a reusable sign-in credential. Keep it in iCloud Keychain, separate from device sessions and place keys. Never log it or put it in a URL. The server stores only the grant's SHA-256. It checks possession of the grant and the matching user. The app checks that Apple still authorizes that user on this device before sharing or accepting an invitation. A device without a usable invitation can always sign in with Apple.

### Ending a session

**A session ends** when the device signs out, when the reader is deleted, or when it goes unused for 180 days: the server then refuses it with 401 and forgets it. A device whose session gets 401 waits for a manual sign-in. Ending the issuing session invalidates its invitation. Devices already signed in keep their own sessions.

**`DELETE /v1/session`** signs this device out: the server forgets its session. Other devices stay signed in. The answer is 204 with no body.

**`DELETE /v1/reader`** deletes the reader and everything the server holds for them, their feed list and their places with it, and ends every device's session. The answer is 204 with no body.

Before it deletes, the app should sign in with Apple once more and send that result, so the server can also end the app's authorization at Apple, as Apple asks of apps that offer Sign in with Apple:

```json
{"authorizationCode": "code-0123456789", "identityToken": "header.payload.signature", "nonce": "nonce-9876543210"}
```

- The server checks the identity token and its nonce as at sign-in, and the token must name the same Apple account as the reader; otherwise the answer is 401 and nothing is deleted.
- It then deletes the reader and uses the authorization code to revoke the app's authorization at Apple. Apple takes a code once, within five minutes, so the app sends the result straight away. The code must come from the same Sign in with Apple result as the identity token: one for another Apple account revokes nothing.
- The body is optional. Without it, the reader is deleted all the same, and the authorization at Apple stays until the person ends it in their Apple account's settings.

## Feeds

**`PUT /v1/feeds`** replaces the reader's whole feed list. Each feed is named by its address:

```json
{"feeds": ["https://example.com/feed.xml", "https://example.com/blog/atom.xml"]}
```

The answer is 204 with no body. A feed the list no longer names stops being served to this reader, unless the server handed it back (see "A feed the server can't reach").

- **At most 500 feeds.** A longer list is refused whole with `too_large` (413), and so is a body over 2 MiB.
- **Each address is at most 2,048 bytes** of UTF-8. A longer one, or one that isn't an `http` or `https` address with a host, refuses the whole list with `bad_request` (400), and nothing changes.
- **The server fetches only feeds at a public name**: no user or password in the address, the scheme's own port, and a host that is a dotted public name, not an IP address in any spelling, not a local name (`localhost`, `.local`, `.internal`, `.home.arpa` and the like) and not a Tailscale name (under `ts.net` or `beta.tailscale.net`), which works only inside the reader's Tailscale network. A well-formed address the server doesn't fetch is left out and the rest of the list is taken; the device goes on fetching that feed itself. A device can tell which these are before it sends the list: `SyncServiceFeedAddress.normalized` in InfluxKit applies the same rule, so it never sends such an address. A feed published with Tailscale Funnel is public, but it is under `ts.net` too, so it also stays on the device.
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
- The final empty page may include `publishers`, a map from each followed feed address to its current publisher `title` and `icon` URL. Missing fields leave the last known originals intact. Reader choices stay on the device and in private iCloud records.
- `unreachable` lists the feeds of the reader's list that the server handed back, in the form it keeps them, sorted (see "A feed the server can't reach"). It is left out when there are none.
- **Kept 30 days.** The server keeps an article for 30 days after its `arrivedAt`, a feed nobody follows for 7 days, and a feed it handed back for 7 days after it did.
- **A feed added later.** When a reader starts to follow a feed the server already holds for someone else, the articles the server keeps for it come after the reader's cursor, once on each device, at their own `arrivedAt`. A feed followed, dropped and followed again sends them again; a device already has them by merge key.
- `arrivedAt` is the article's **position**: the time the server first stored it. Every device places the article there. The articles of a feed's first fetch keep their own time instead (their publish date, never later than the fetch), so adding a feed doesn't put its whole history at the bottom.
- `item` is InfluxKit's `Item` as the server's feed reader made it: its merge key, its dates and its media with their pixel sizes. Its JSON is `Item`'s own coding, so `remoteID`, `kind`, `mergeKey`, `authorName`, `authorHandle`, `body`, `publishedAt`, `fetchedAt`, `sortDate`, `media`, `links` and `onlyInBookmarks` are always present, and an optional member is left out rather than sent as `null`. The server leaves out `id` and sets `sourceID` to the feed's address; a device files the item under its own source for that feed.
- The server holds no read state. A reader's places go through `/v1/places`, sealed (see "Places").

**A late article.** An article can reach a device a few seconds after newer rows are already on its screen. A device holds a served article whose `arrivedAt` is less than 60 seconds old below the last row on its screen, so two devices never differ by more than that.

### A feed the server can't reach

A name can look public and still work only from the reader's own network: a name only a VPN or a company's own DNS answers, or one that resolves to a private address. The server never fetches inside a private network, so it can't reach such a feed. It hands the feed back, and the reader's devices fetch it themselves, as they do without the server.

A publisher's firewall can also challenge the server: where the feed should be, it answers a page of script for a browser to run, or a CAPTCHA. The server runs no script, so it can't pass, and the firewall goes on challenging the server's address. A reader's device asks from another address and usually gets the feed, so the server hands that feed back too.

A publisher can also refuse the server with no challenge: it answers 401 or 403. That can be a block of the server's address, which a reader's device at another address doesn't meet, or a feed that needs a sign-in, which no address gets. The server can't tell the two apart. After a day of nothing but such answers it hands that feed back as well: a device that is refused too shows the failure to the reader, which the server can't.

```json
{"articles": [], "next": "c2VxOjQy", "unreachable": ["https://intranet.example.com/feed.xml"]}
```

- **When.** Before each fetch, the server looks up the feed's own name. It hands the feed back after the lookup has failed on every fetch in a row: on the second when the name resolves only to addresses that aren't public; on the third when it gives no address and no fetch of the feed has been stored since it was last added. A feed the server has fetched before goes only once another feed has been fetched since the first failed lookup, so a fault in the server's own lookups hands nothing back; when its name gives no address, it also waits until every lookup for at least 6 hours has failed. Only the feed's own name counts: a redirect to an address that isn't public is an ordinary failure, and the server goes on trying.
- **When a publisher challenges the server.** The server knows a challenge only by the header the firewall itself marks the answer with (AWS WAF's `x-amzn-waf-action`, as `challenge` or `captcha`; Cloudflare's `cf-mitigated: challenge`), at the feed's address or one it redirects to. It never takes a status or a body for one. It hands the feed back on the third challenge in a row when no fetch of the feed has been stored since it was last added, and otherwise once every fetch for at least 6 hours was challenged. A fetch that isn't challenged, whether it works or fails another way, starts the count again.
- **When a publisher refuses the server.** The server hands the feed back once every fetch of it for at least 24 hours was answered 401 or 403, at the feed's address or one it redirects to, whether or not a fetch of the feed was ever stored. A fetch that isn't answered so, whether it works or fails another way, starts the 24 hours again.
- **Any other failure.** Another error (a 404 or a 429 among them) or a timeout is an ordinary failure: the server goes on trying, and never hands the feed back for it.
- **Then.** The server never fetches the feed again. It names the feed in `unreachable` on every article page of each reader whose list holds it. A list that leaves it out doesn't take it from the reader's list, so each of the reader's devices is told, not only the first to send a new list. 7 days after the server handed the feed back, it deletes the feed, its articles and every follow of it, whoever still names it.
- **On the device.** A device that reads a page naming a feed fetches that feed itself from then on, and leaves it out of the list it sends to that server. It still files the feed's articles that pages bring, which the server kept from before. It keeps the feeds each server handed back in a synced setting, so every device of the reader does the same and sends the same list. A device sends its list again when it is 7 days old, even if nothing changed, so a device that was away while the server named the feed sends it again, and the server tries it afresh and hands it back again.
- **Later.** A feed handed back stays on the devices. The server tries it again only when a device offers it after the server has deleted it, 7 days after the hand-back: after the reader turns Influx Premium off and on, which forgets every feed the server handed back, or from a device that doesn't have the synced setting. While the server still holds the feed, an offer changes nothing: the server names it again and the devices take it back again. A device of version 2 can't take a feed back: it goes on naming it, and the server neither fetches it nor keeps it longer than those 7 days.
- **What the server keeps.** Nothing more than for any feed: the address, when the server handed it back and one word for why (the kind of the last failure, never anything the feed sent), for 7 days. Its logs name no feed.

## Places

The reader's place in each timeline, and how far they have read there, go between their devices through iCloud and, for a reader the server serves, through the server too, which is faster (ADR 0053). The server can't read them. Each device seals a place before it sends it, with a key only the reader's devices hold, and names it by a keyed hash of what it is; the server keeps what it was sent, checks only sizes and tags, and hands it back. Both carriers move the same records under the same rules, so a place that comes by both is one change.

Each envelope contains one sync record. Devices exchange one `readingPlace` and one `lastReadMarker` per view. They also exchange encrypted batches of recent post positions and passed rows (ADR 0057). These use `timelinePosition` on this route only, with key `history/1/N` where N is the first byte of SHA-256 of the UTF-8 merge key as an unsigned decimal integer. Earlier clients ignore these batches.

A batch is a JSON array of entries with `key` (merge key), `position` and `first` (seconds since the Foundation reference date) and `passed` (up to 16 view IDs). The newest arrivals fit first within 2,800 payload bytes. Conflicts merge by earliest arrival and then earliest position, retaining the sorted union of passed views up to the limit. Clients replace expired entries with a conditional save, including an empty array when necessary. The existing envelope, quota and HTTP routes are unchanged.

- The **key** is 32 random bytes. The first of the reader's devices to need it makes it, and it goes to the others through iCloud Keychain.
- The **ID** is 64 lowercase hex digits: HMAC-SHA-256, under the key, of `record:` followed by the record's name.
- The **envelope** is one byte of version (1), then the first 8 bytes of HMAC-SHA-256 under the key of `influx place key id`, which name the key, then AES-256-GCM of the record as JSON (`type`, `key`, `payload`), as the nonce, the ciphertext and the tag, with the ID as its additional data. The cipher's key is HMAC-SHA-256 under the key of `influx place seal`, so the cipher and the keyed hashes never work under the same key. A place that came under another ID doesn't open.
- A device that can't open a place, because it was sealed with another key or is damaged, leaves it, and iCloud carries that place.

**`PUT /v1/places`** saves and deletes a reader's places:

```json
{
  "save": [
    {"id": "1efba325…c151", "sealed": "AVpaWlpa…"},
    {"id": "5c03d7e1…bc19", "sealed": "AVpaWlpa…", "tag": "41"}
  ],
  "delete": ["ae884ea4…62cf"]
}
```

The answer is 200 with each save and each deletion in one list:

```json
{
  "saved": [{"id": "1efba325…c151", "tag": "58"}],
  "conflicts": [{"id": "5c03d7e1…bc19", "sealed": "AVpaWlpa…", "tag": "57"}],
  "unknown": [],
  "deleted": ["ae884ea4…62cf"]
}
```

- `sealed` is the envelope, in base64.
- **Tags.** A save names the `tag` of the copy the device last had, or none for a place it believes is new. The server takes it only when that is the copy it holds; it then answers the new tag in `saved`. Otherwise it answers its own copy in `conflicts`, for the device to merge and save again: a save with no tag for a place the server holds, or with a tag that isn't the one held. A save with a tag for a place the server doesn't hold is in `unknown`, to send again with no tag. Tags are opaque: a device only sends one back.
- **Skipping a device's own saves.** For a nonempty batch containing only saves that all succeeded, the answer may include `"advance": {"previous": "56", "next": "58"}`. These are opaque place cursors for this reader immediately before and after the write, from the same transaction. Only the submitted saves fall between them. A device may store `next` with its acknowledgements if its stored cursor equals `previous` for the same server, reader and key, every sent ID was accepted exactly once, and every saved version still waits locally. It keeps its cursor when a marker needs restoration from passed rows. An absent pair, an intervening change, a conflict, an unknown ID or a deletion leaves the cursor alone. The device still reads on every change event.
- A deletion is always taken, whether or not the server held the place, and is in `deleted`.
- **Limits.** At most 64 saves and deletions together; an ID twice, an ID that isn't 64 lowercase hex digits, an empty envelope or a tag that isn't one the server hands out is `bad_request` (400). An envelope over 4,096 bytes, or a body over 512 KiB, is `too_large` (413). A reader holds at most 1,024 places, deletions included; the server makes room by dropping the oldest deletions, and a save that would pass the limit anyway is `too_large` (413), with nothing changed. A reader may write 120 times a minute; past that the answer is `rate_limited` (429) with `Retry-After`.
- A change tells the reader's change streams `place.changed` (see "The change stream").

**`GET /v1/places?after=<cursor>&limit=<n>`** reads the places changed after the cursor, oldest change first, or from the start without one:

```json
{
  "places": [
    {"id": "e1275ea3…23c3", "sealed": "AVpaWlpa…", "tag": "42"},
    {"id": "1efba325…c151", "sealed": "AVpaWlpa…", "tag": "58"}
  ],
  "deleted": ["ae884ea4…62cf"],
  "next": "59"
}
```

- A place appears once, as it is now: in `places` with its envelope and tag, or in `deleted`.
- `next` is the cursor for the next request, opaque as an article cursor is. When nothing changed, both lists are empty and `next` is the cursor the request sent. A cursor the server didn't write is `bad_request` (400).
- `limit` is 200 when the request gives none, and at most 200. A limit below 1 is `bad_request` (400).
- A deletion dropped to make room isn't in the list: a device that read past it before keeps that place's ID, and its next save of it is in `unknown`.

**What the server sees.** It holds, for each reader, as many IDs and envelopes as they have places, and when each changed. It can't tell which view a place is for, where it is, or what was read. It logs no ID and no envelope.

## The change stream

**`GET /v1/events`** is a `text/event-stream` that tells a device when to read. An event carries no article and no place; the device reads `GET /v1/articles` or `GET /v1/places` after its cursor.

```
event: ready
data: {}

: keepalive

event: feed.changed
data: {"feed":"https://example.com/feed.xml"}

event: place.changed
data: {}

```

- `ready` comes once, when the stream is subscribed. The server doesn't replay what happened while a device had no stream, so the device reads its articles and its places after its cursors on every `ready`.
- `feed.changed` names a feed of the reader that gained articles, or one a device of the reader just started to follow.
- `place.changed` says a device of the reader saved or deleted a place; the device reads `GET /v1/places` after its cursor. Its data is `{}`. The device that made the change hears it too.
- A keepalive comes at least every 30 seconds.
- A reader can hold 4 streams at once. Another is refused with `rate_limited` (429) and `Retry-After`.
- A line starting with `:` is a keepalive. Unknown events and unknown members of an event's data are ignored.
- The stream ends when the reader's subscription does (see "The subscription"). A device that opens it again gets `subscription_required` (403).

## The subscription

The app is free. A server may serve a reader's feeds only while the reader pays for Influx Sync, an auto-renewable subscription bought in the app with StoreKit. While a subscription is required, `PUT /v1/feeds`, `GET /v1/articles`, `PUT /v1/places`, `GET /v1/places` and `GET /v1/events` answer `subscription_required` (403) to a reader whose subscription isn't active. Every other route answers whatever the subscription: sign-in, sign-out, deletion and the two below. A server can run without the requirement; it then serves every reader and says so.

**`GET /v1/subscription`** reads the reader's subscription:

```json
{"accountToken": "11111111-2222-4333-8444-555555555555", "active": true, "expiresAt": "2026-12-31T09:30:00.000Z", "required": true}
```

- `accountToken` is the token a purchase must carry: the app passes it to StoreKit as `Product.PurchaseOption.appAccountToken(_:)`. It is a UUID in lower case, the same on every device of the reader and in both apps, and the same again for the same Apple account after the reader is deleted and signs in anew. A purchase without it, or with another reader's, doesn't count for this reader.
- `required` is false on a server that serves every reader. It takes and checks purchases all the same.
- `active` is whether the subscription is active now, by the App Store's account of it: a paid period, or Apple's billing grace period. A refund or a revocation ends it.
- `expiresAt` is the end of the paid period the server knows of; it is left out when the server knows of no purchase.
- The server serves the reader's feeds and places when `active` is true or `required` is false.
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

**After a subscription ends.** The server keeps the reader, their sessions and their feed list. Thirty days after the subscription stopped being active it drops the feed list; a device sends it again once the server serves the reader. A device that gets `subscription_required` fetches the reader's feeds itself, as it does without a session, carries its places through iCloud alone, and asks the server again later. The server keeps the reader's places until the reader is deleted.
