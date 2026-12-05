// Tests for scripts/bluesky-scopes.mjs. Run: node --test scripts/test_bluesky_scopes.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import {
  APP_VIEW, READ_METHODS, WRITE_METHODS, RECORD_WRITES,
  compareGrant, grantAtoms, repoScope, rpcScope, scopeList, scopeString,
} from "./bluesky-scopes.mjs";

const AUD = "did:web:api.bsky.app%23bsky_appview";

test("the set is exactly the narrow scope string", () => {
  assert.equal(scopeString(), [
    "atproto",
    `rpc:app.bsky.feed.getTimeline?aud=${AUD}`,
    `rpc:app.bsky.feed.getFeed?aud=${AUD}`,
    `rpc:app.bsky.feed.getFeedSkeleton?aud=${AUD}`,
    `rpc:app.bsky.actor.getPreferences?aud=${AUD}`,
    `rpc:app.bsky.feed.getFeedGenerators?aud=${AUD}`,
    `rpc:app.bsky.feed.getPostThread?aud=${AUD}`,
    `rpc:app.bsky.feed.getPosts?aud=${AUD}`,
    `rpc:app.bsky.bookmark.getBookmarks?aud=${AUD}`,
    `rpc:app.bsky.bookmark.createBookmark?aud=${AUD}`,
    `rpc:app.bsky.bookmark.deleteBookmark?aud=${AUD}`,
    "repo:app.bsky.feed.like?action=create&action=delete",
    "repo:app.bsky.feed.repost?action=create&action=delete",
  ].join(" "));
});

test("it never asks for a transitional scope, posts, follows or profile writes", () => {
  const scope = scopeString();
  assert.doesNotMatch(scope, /transition:/);
  for (const forbidden of ["app.bsky.feed.post", "app.bsky.graph.follow", "app.bsky.actor.profile", "putPreferences", "*"]) {
    assert.ok(!scope.split(" ").some((s) => s.includes(forbidden)), forbidden);
  }
  assert.ok(!scope.includes("action=update"));
});

test("every rpc scope names the app view as its audience, with # encoded", () => {
  const rpc = scopeList().filter((s) => s.startsWith("rpc:"));
  assert.equal(rpc.length, READ_METHODS.length + WRITE_METHODS.length);
  for (const s of rpc) assert.ok(s.endsWith(`?aud=${AUD}`), s);
  assert.equal(APP_VIEW, "did:web:api.bsky.app#bsky_appview");
});

test("an rpc scope without a service reference, or with a bad method, is refused", () => {
  assert.throws(() => rpcScope("app.bsky.feed.getTimeline", "*"));
  assert.throws(() => rpcScope("app.bsky.feed.getTimeline", "did:web:api.bsky.app"));
  assert.throws(() => rpcScope("getTimeline"));
});

test("repo scopes list their actions in the specification's order and refuse unknown ones", () => {
  assert.equal(repoScope("app.bsky.feed.like", ["delete", "create"]), "repo:app.bsky.feed.like?action=create&action=delete");
  assert.throws(() => repoScope("app.bsky.feed.like", ["write"]));
  assert.throws(() => repoScope("app.bsky.feed.like", []));
  assert.deepEqual(RECORD_WRITES.map((r) => r.collection), ["app.bsky.feed.like", "app.bsky.feed.repost"]);
});

test("a grant written another way is the same grant", () => {
  const rewritten = [
    `repo?collection=app.bsky.feed.repost&collection=app.bsky.feed.like&action=delete&action=create`,
    `rpc?lxm=${[...READ_METHODS, ...WRITE_METHODS].join("&lxm=")}&aud=${AUD}`,
    "atproto",
  ].join(" ");
  assert.deepEqual(compareGrant(scopeString(), rewritten), { extra: [], missing: [] });
});

test("an extra transitional scope or a dropped method shows in the comparison", () => {
  const asked = scopeString();
  const wider = `${asked} transition:generic`;
  assert.deepEqual(compareGrant(asked, wider), { extra: ["other transition:generic"], missing: [] });
  const narrower = asked.split(" ").filter((s) => !s.includes("createBookmark")).join(" ");
  assert.deepEqual(compareGrant(asked, narrower), {
    extra: [], missing: ["rpc app.bsky.bookmark.createBookmark did:web:api.bsky.app#bsky_appview"],
  });
});

test("a repo scope with no actions grants all three, so it is wider than create and delete", () => {
  const { extra } = compareGrant(scopeString(), scopeString().replace("repo:app.bsky.feed.like?action=create&action=delete", "repo:app.bsky.feed.like"));
  assert.deepEqual(extra, ["repo app.bsky.feed.like update"]);
});

test("atoms of the set: one per method and one per record action, plus atproto", () => {
  const atoms = grantAtoms(scopeString());
  assert.equal(atoms.size, 1 + READ_METHODS.length + WRITE_METHODS.length + 4);
  assert.ok(atoms.has("repo app.bsky.feed.repost delete"));
});
