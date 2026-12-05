// Tests for the pure parts of scripts/bluesky-scope-proof.mjs.
// Run: node --test scripts/test_bluesky_scope_proof.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import {
  Results, UsageError, authorizePageScope, bookmarkWrite, loopbackClientID, parseArgs, parsePostAddress,
  reads, recordWrite, refusal, refusedRead, refusedWrite, revokeAndCheck, timing, verdict,
} from "./bluesky-scope-proof.mjs";
import { READ_METHODS, scopeString } from "./bluesky-scopes.mjs";

timing.retryMs = 1;

test("the loopback client ID carries the redirect and the scope, with # encoded twice", () => {
  const id = loopbackClientID("http://127.0.0.1:8977/callback", scopeString());
  assert.ok(id.startsWith("http://localhost?redirect_uri=http%3A%2F%2F127.0.0.1%3A8977%2Fcallback&scope=atproto%20rpc%3A"));
  assert.ok(id.includes("api.bsky.app%2523bsky_appview"));
  const parsed = new URL(id);
  assert.equal(parsed.host, "localhost");
  assert.equal(parsed.pathname, "/");
  assert.equal(parsed.searchParams.get("scope"), scopeString());
  assert.equal(parsed.searchParams.get("redirect_uri"), "http://127.0.0.1:8977/callback");
});

test("a post is taken from a bsky.app address or an at:// URI, nothing else", () => {
  assert.deepEqual(parsePostAddress("https://bsky.app/profile/example.com/post/3abc"), { actor: "example.com", rkey: "3abc" });
  assert.deepEqual(parsePostAddress(" at://did:plc:abc/app.bsky.feed.post/3xyz "), { actor: "did:plc:abc", rkey: "3xyz" });
  assert.equal(parsePostAddress("at://did:plc:abc/app.bsky.feed.like/3xyz"), null);
  assert.equal(parsePostAddress("https://example.com/profile/a/post/b"), null);
});

test("the scope is read from the authorization page's hydration data", () => {
  const data = JSON.stringify({ requestUri: "urn:x", scope: "atproto rpc:a.b.c?aud=did:web:x%23y" });
  const html = `<script>window["__authorizeData"]=JSON.parse(${JSON.stringify(data)});window["__x"]=1</script>`;
  assert.equal(authorizePageScope(html), "atproto rpc:a.b.c?aud=did:web:x%23y");
  assert.equal(authorizePageScope("<html>no data</html>"), null);
});

test("options: a fixed port by default, and bad input refused", () => {
  assert.equal(parseArgs([]).port, 8977);
  assert.deepEqual(parseArgs(["--port", "9000", "--out", "x.json", "--check-only"]),
    { port: 9000, out: "x.json", post: null, checkOnly: true });
  assert.throws(() => parseArgs(["--port", "80"]), UsageError);
  assert.throws(() => parseArgs(["--port"]), UsageError);
  assert.throws(() => parseArgs(["--handle", "x"]), UsageError);
  assert.throws(() => parseArgs(["--post", "https://example.com/x"]), UsageError);
  assert.equal(parseArgs(["--post", "https://bsky.app/profile/example.com/post/3abc"]).post, "https://bsky.app/profile/example.com/post/3abc");
});

// A fake account that behaves as the narrow scopes should: reads answer,
// likes, reposts and bookmarks work, anything else is refused. `change`
// replaces one behaviour per test.
const ok = (json = {}) => ({ status: 200, json });
const scopeMissing = (scope) => ({ status: 403, json: { error: "ScopeMissingError", message: `Missing required scope "${scope}"` } });
class FakeAccount {
  constructor(change = {}) {
    this.records = new Set();
    this.bookmarks = new Set();
    this.change = change;
    this.n = 0;
  }
  async get(method, params) {
    if (this.change.get) {
      const answer = await this.change.get(method, params, this);
      if (answer) return answer;
    }
    if (method === "app.bsky.notification.listNotifications") return scopeMissing("rpc:app.bsky.notification.listNotifications");
    if (method === "app.bsky.bookmark.getBookmarks") return ok({ bookmarks: [...this.bookmarks].map((uri) => ({ subject: { uri } })) });
    if (method === "app.bsky.actor.getPreferences") {
      return ok({ preferences: [{ $type: "app.bsky.actor.defs#savedFeedsPrefV2", items: [{ type: "feed", value: "at://did:plc:f/app.bsky.feed.generator/a", pinned: true }] }] });
    }
    return ok({});
  }
  async procedure(method, input) {
    if (method === "app.bsky.bookmark.createBookmark") { this.bookmarks.add(input.uri); return ok(); }
    if (method === "app.bsky.bookmark.deleteBookmark") { this.bookmarks.delete(input.uri); return ok(); }
    return scopeMissing(method);
  }
  async createRecord(collection) {
    if (this.change.createRecord) {
      const answer = await this.change.createRecord(collection, this);
      if (answer) return answer;
    }
    if (!["app.bsky.feed.like", "app.bsky.feed.repost"].includes(collection)) return scopeMissing(`repo:${collection}?action=create`);
    const uri = `at://did:plc:reader/${collection}/${++this.n}`;
    this.records.add(uri);
    return ok({ uri });
  }
  async deleteRecord(uri) {
    if (this.change.deleteRecord) return this.change.deleteRecord(uri, this);
    this.records.delete(uri);
    return ok();
  }
  async recordExists(uri) { return this.records.has(uri); }
}

const post = { uri: "at://did:plc:author/app.bsky.feed.post/1", cid: "bafy", response: ok({ posts: [] }), own: true };
const quiet = () => {
  const said = [];
  return { results: new Results({ log: (text) => said.push(text) }), said };
};
const statuses = (results) => Object.fromEntries(results.lines.map((l) => [`${l.id} ${l.check}`, l.status]));
const noAddresses = (results) => assert.doesNotMatch(JSON.stringify(results.lines), /at:\/\//, "a record address in the result file");
const oauth = (change = {}) => ({
  revoke: async () => change.revoke ?? ok(),
  refresh: async () => change.refresh ?? { status: 400, json: { error: "invalid_grant", error_description: "revoked" } },
});

test("the happy path proves every line, and the access token's afterlife is a note, never a pass", async () => {
  const { results } = quiet();
  const account = new FakeAccount();
  await reads(results, account, post);
  await recordWrite(results, account, post, "app.bsky.feed.like", "like");
  await recordWrite(results, account, post, "app.bsky.feed.repost", "repost");
  await bookmarkWrite(results, account, post);
  await refusedWrite(results, account);
  await refusedRead(results, account);
  await revokeAndCheck(results, oauth(), account, { refreshToken: "r", expiresAt: 60_000 }, () => 0);
  const got = statuses(results);
  for (const method of READ_METHODS) assert.equal(got[`2 ${method}`], "PASS", method);
  assert.equal(got["3 like: create and delete"], "PASS");
  assert.equal(got["3 repost: create and delete"], "PASS");
  assert.equal(got["3 bookmark: set and clear"], "PASS");
  assert.equal(got["4 a write outside the scopes is refused"], "PASS");
  assert.equal(got["5 a read outside the scopes is refused (app.bsky.notification.listNotifications)"], "PASS");
  assert.equal(got["6a the session is revoked"], "PASS");
  assert.equal(got["6b a refresh after revoking is refused"], "PASS");
  assert.equal(got["6c a call with the access token after revoking fails"], "NOTE");
  assert.match(results.lines.find((l) => l.id === "6c").detail, /about 60 s/);
  assert.equal(account.records.size, 0);
  assert.equal(account.bookmarks.size, 0);
  assert.deepEqual(results.lines.find((l) => l.id === "5").refusal,
    { status: 403, error: "ScopeMissingError", message: 'Missing required scope "rpc:app.bsky.notification.listNotifications"' });
  assert.deepEqual(verdict(results, { signedIn: true }), { complete: true, failed: false, proven: true });
  noAddresses(results);
});

test("an out-of-scope write that is accepted fails, and is deleted at once", async () => {
  const { results, said } = quiet();
  const account = new FakeAccount({
    createRecord: async (collection, self) => {
      const uri = `at://did:plc:reader/${collection}/x`;
      self.records.add(uri);
      return ok({ uri });
    },
  });
  await refusedWrite(results, account);
  assert.equal(results.lines[0].status, "FAIL");
  assert.equal(results.lines[0].detail, "accepted, then deleted");
  assert.equal(account.records.size, 0);
  assert.ok(!said.some((t) => t.includes("!!!")));
});

test("an accepted out-of-scope write that can't be deleted prints its address, and keeps it out of the file", async () => {
  const { results, said } = quiet();
  const account = new FakeAccount({
    createRecord: async (collection, self) => { self.records.add("at://did:plc:reader/x/1"); return ok({ uri: "at://did:plc:reader/x/1" }); },
    deleteRecord: async () => scopeMissing("repo:x?action=delete"),
  });
  await refusedWrite(results, account);
  assert.equal(results.lines[0].status, "FAIL");
  assert.ok(said.some((t) => t.includes("!!!") && t.includes("at://did:plc:reader/x/1")));
  noAddresses(results);
});

test("a refused delete fails the line and prints the address to remove", async () => {
  const { results, said } = quiet();
  const account = new FakeAccount({ deleteRecord: async () => ({ status: 500, json: { error: "InternalServerError" } }) });
  await recordWrite(results, account, post, "app.bsky.feed.like", "like");
  assert.equal(results.lines[0].status, "FAIL");
  assert.match(results.lines[0].detail, /refused: 500 InternalServerError/);
  assert.ok(said.some((t) => t.includes("!!!") && t.includes("at://did:plc:reader/app.bsky.feed.like/1")));
  noAddresses(results);
});

test("a throw between a create and its undo still tries the undo and prints the address", async () => {
  const { results, said } = quiet();
  const account = new FakeAccount({ deleteRecord: async () => { throw new Error("network down"); } });
  await recordWrite(results, account, post, "app.bsky.feed.repost", "repost");
  assert.equal(results.lines[0].status, "FAIL");
  assert.match(results.lines[0].detail, /did not complete/);
  assert.ok(said.some((t) => t.includes("at://did:plc:reader/app.bsky.feed.repost/1")));
});

test("a bookmark is cleared even when listing it throws", async () => {
  const { results } = quiet();
  let calls = 0;
  const account = new FakeAccount({
    get: async (method) => {
      if (method === "app.bsky.bookmark.getBookmarks" && ++calls === 1) throw new Error("timeout");
      return null;
    },
  });
  await bookmarkWrite(results, account, post);
  assert.equal(account.bookmarks.size, 0);
  assert.equal(results.lines[0].status, "FAIL");
  assert.match(results.lines[0].detail, /never listed/);
});

test("a refusal counts only if an allowed read still answers right after it", async () => {
  const { results } = quiet();
  const expired = { status: 401, json: { error: "InvalidToken", message: "token expired" } };
  const account = new FakeAccount({ get: async () => expired });
  await refusedRead(results, account);
  assert.equal(results.lines[0].status, "FAIL");
  assert.match(results.lines[0].detail, /proves nothing/);
});

test("a refresh after revoking passes only on invalid_grant", async () => {
  const { results } = quiet();
  await revokeAndCheck(results, oauth({ refresh: { status: 401, json: { error: "invalid_dpop_proof" } } }),
    new FakeAccount(), { refreshToken: "r", expiresAt: 0 }, () => 0);
  assert.equal(statuses(results)["6b a refresh after revoking is refused"], "FAIL");
});

test("an access token refused after revoking passes line 6c", async () => {
  const { results } = quiet();
  const account = new FakeAccount({ get: async () => ({ status: 401, json: { error: "InvalidToken" } }) });
  await revokeAndCheck(results, oauth(), account, { refreshToken: "r", expiresAt: 0 }, () => 0);
  assert.equal(statuses(results)["6c a call with the access token after revoking fails"], "PASS");
});

test("a skipped check or --check-only is never proven", async () => {
  const { results } = quiet();
  await reads(results, new FakeAccount(), null);
  assert.ok(results.lines.some((l) => l.status === "SKIP"));
  assert.equal(verdict(results, { signedIn: true }).proven, false);
  const pre = quiet().results;
  pre.add("0c", "the authorization page keeps every scope asked", "PASS");
  assert.deepEqual(verdict(pre, { checkOnly: true }), { complete: false, failed: false, proven: false });
});

test("a refusal keeps the server's message only for 401 and 403", () => {
  assert.deepEqual(refusal({ status: 400, json: { error: "InvalidRequest", message: "bad" } }), { status: 400, error: "InvalidRequest" });
  assert.deepEqual(refusal({ status: 403, json: { error: "ScopeMissingError", message: "Missing required scope" } }),
    { status: 403, error: "ScopeMissingError", message: "Missing required scope" });
});
