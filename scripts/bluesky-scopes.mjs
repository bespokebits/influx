// The narrow Bluesky OAuth scope set, as data, for the sync server to copy.
// A server-held session may read what Influx shows, create and delete likes
// and reposts, and set and clear bookmarks; nothing else. No
// `transition:generic`, which would also permit posts, follows and profile
// changes. `scripts/bluesky-scope-proof.mjs` checks the set against a real
// account; `node --test scripts/test_bluesky_scopes.mjs` checks the strings.
//
// Where each entry comes from (atproto.com/specs/permission; the reference
// PDS's handlers in bluesky-social/atproto, read 2026-12-05):
//
// - Reads go to the account's PDS with an `atproto-proxy` header naming
//   Bluesky's app view (BlueskyAccount.appView), so each needs an `rpc:`
//   scope whose `aud` is that service reference. The PDS checks
//   `app.bsky.actor.getPreferences` itself with the same `aud`.
// - `app.bsky.feed.getFeed` also asserts `app.bsky.feed.getFeedSkeleton`
//   against the app view's `aud` before it forwards to the feed generator.
// - Likes and reposts are records in the reader's repository, written with
//   `com.atproto.repo.createRecord` and `deleteRecord`; the PDS checks a
//   `repo:` scope for the collection and the action. No `update`.
// - Bookmarks are app view procedures, so they are `rpc:` scopes.
//
// Left out on purpose, though the app on a device calls them: replies
// (`com.atproto.repo.createRecord` of `app.bsky.feed.post`, which would
// need `repo:app.bsky.feed.post?action=create`), and the check after a lost
// reply (`com.atproto.repo.getRecord`, which needs no scope). Handle
// resolution (`com.atproto.identity.resolveHandle`) is unauthenticated.

/** Bluesky's app view, as the `atproto-proxy` header and `aud` name it. */
export const APP_VIEW = "did:web:api.bsky.app#bsky_appview";

/** The read methods the app calls for an account, all through the app view. */
export const READ_METHODS = Object.freeze([
  "app.bsky.feed.getTimeline",
  "app.bsky.feed.getFeed",
  "app.bsky.feed.getFeedSkeleton",
  "app.bsky.actor.getPreferences",
  "app.bsky.feed.getFeedGenerators",
  "app.bsky.feed.getPostThread",
  "app.bsky.feed.getPosts",
  "app.bsky.bookmark.getBookmarks",
]);

/** The app view procedures the app calls: setting and clearing bookmarks. */
export const WRITE_METHODS = Object.freeze([
  "app.bsky.bookmark.createBookmark",
  "app.bsky.bookmark.deleteBookmark",
]);

/** Record types written to the reader's repository, and how. */
export const RECORD_WRITES = Object.freeze([
  Object.freeze({ collection: "app.bsky.feed.like", actions: Object.freeze(["create", "delete"]) }),
  Object.freeze({ collection: "app.bsky.feed.repost", actions: Object.freeze(["create", "delete"]) }),
]);

const NSID = /^[a-zA-Z]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$/;
const REPO_ACTIONS = ["create", "update", "delete"];

/** `rpc:<method>?aud=<service>`, with the service's `#` percent-encoded. */
export function rpcScope(method, aud = APP_VIEW) {
  if (!NSID.test(method)) throw new Error(`not an NSID: ${method}`);
  if (!aud || aud === "*" || !aud.startsWith("did:") || !aud.includes("#")) {
    throw new Error(`rpc scope needs a service reference as aud: ${aud}`);
  }
  return `rpc:${method}?aud=${encodeURIComponent(aud).replace(/%3A/g, ":")}`;
}

/** `repo:<collection>?action=…`, actions in the specification's order. */
export function repoScope(collection, actions) {
  if (!NSID.test(collection)) throw new Error(`not an NSID: ${collection}`);
  if (!actions?.length) throw new Error(`name the actions for ${collection}`);
  for (const action of actions) {
    if (!REPO_ACTIONS.includes(action)) throw new Error(`unknown repo action: ${action}`);
  }
  const ordered = REPO_ACTIONS.filter((a) => actions.includes(a));
  return `repo:${collection}?${ordered.map((a) => `action=${a}`).join("&")}`;
}

/** The scope strings of a set, `atproto` first. */
export function scopeList({
  reads = READ_METHODS, writes = WRITE_METHODS, records = RECORD_WRITES, aud = APP_VIEW,
} = {}) {
  return [
    "atproto",
    ...reads.map((m) => rpcScope(m, aud)),
    ...writes.map((m) => rpcScope(m, aud)),
    ...records.map((r) => repoScope(r.collection, r.actions)),
  ];
}

/** The OAuth `scope` parameter: the strings joined by single spaces. */
export function scopeString(options) {
  return scopeList(options).join(" ");
}

/**
 * What a scope string grants, as a set of atoms that don't depend on how
 * the string was written: `atproto`, `rpc <method> <aud>` and
 * `repo <collection> <action>`. Anything else is kept as `other <scope>`
 * (for example `transition:generic`), so a comparison sees it.
 */
export function grantAtoms(scope) {
  const atoms = new Set();
  for (const part of String(scope).split(" ").filter(Boolean)) {
    const parsed = parsePermission(part);
    if (!parsed) {
      atoms.add(part === "atproto" ? "atproto" : `other ${part}`);
      continue;
    }
    const { resource, params } = parsed;
    if (resource === "rpc") {
      const auds = params.aud ?? [];
      for (const lxm of params.lxm ?? []) for (const aud of auds) atoms.add(`rpc ${lxm} ${aud}`);
      if (!auds.length || !(params.lxm ?? []).length) atoms.add(`other ${part}`);
    } else if (resource === "repo") {
      const actions = params.action ?? REPO_ACTIONS;
      for (const collection of params.collection ?? []) {
        for (const action of actions) atoms.add(`repo ${collection} ${action}`);
      }
      if (!(params.collection ?? []).length) atoms.add(`other ${part}`);
    } else {
      atoms.add(`other ${part}`);
    }
  }
  return atoms;
}

const POSITIONAL = { rpc: "lxm", repo: "collection" };

/** `resource[:positional][?k=v&…]` as `{resource, params}`, or null. */
function parsePermission(part) {
  const match = /^([a-z]+)(?::([^?]*))?(?:\?(.*))?$/.exec(part);
  if (!match || !(match[1] in POSITIONAL) || part === match[1]) return null;
  const [, resource, positional, query] = match;
  const params = {};
  const add = (k, v) => { (params[k] ??= []).push(v); };
  if (positional !== undefined) add(POSITIONAL[resource], decodeURIComponent(positional));
  for (const pair of (query ?? "").split("&").filter(Boolean)) {
    const at = pair.indexOf("=");
    if (at < 0) return null;
    add(decodeURIComponent(pair.slice(0, at)), decodeURIComponent(pair.slice(at + 1)));
  }
  return { resource, params };
}

/**
 * How a granted scope differs from the one asked for: atoms granted but not
 * asked (`extra`) and asked but not granted (`missing`). Both empty means
 * the grant is exactly the set.
 */
export function compareGrant(asked, granted) {
  const a = grantAtoms(asked);
  const g = grantAtoms(granted);
  return {
    extra: [...g].filter((x) => !a.has(x)).sort(),
    missing: [...a].filter((x) => !g.has(x)).sort(),
  };
}
