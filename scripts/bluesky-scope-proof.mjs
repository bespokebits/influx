#!/usr/bin/env node
// Proves, end to end against a real Bluesky account, that an AT Protocol
// OAuth sign-in with only the narrow scopes in scripts/bluesky-scopes.mjs
// works: the sign-in completes with exactly those scopes, every read the
// app makes answers, a like, a repost and a bookmark can be made and undone,
// a write and a read outside the scopes are refused, and revoking the
// session ends it. The optional sync server will hold readers' sessions on
// these scopes, so this runs before that server is built.
//
//   node scripts/bluesky-scope-proof.mjs [--port 8977] [--out <dir|file.json>]
//                                        [--post <post address>] [--check-only]
//
// It asks for the account's handle when it runs. It signs in as an AT
// Protocol loopback client (atproto.com/specs/oauth, "Localhost Client
// Development"): the client ID is `http://localhost?redirect_uri=…&scope=…`,
// so no metadata document has to be hosted, with PAR, PKCE (S256) and a
// fresh DPoP key (ES256). It listens on 127.0.0.1 for the browser's return
// and prints the address to open; it never opens a browser. When the
// browser is on another machine, forward the port first:
// `ssh -L 8977:127.0.0.1:8977 <this machine>`.
//
// Before anyone signs in it checks, with no account: the authorization
// server's metadata, and that a pushed request keeps every scope asked.
// A PAR answers 201 even when it drops a scope it does not know, so the
// script reads the scope back from the authorization page the request
// leads to, on a throwaway request of its own. `--check-only` stops there.
//
// Writes, announced before each, all on one post and each undone at once:
// a like, a repost and a bookmark. The post is the account's own newest
// post (so nobody is notified), or `--post`, a bsky.app post address or an
// at:// URI. A post the account has already liked, reposted or bookmarked
// is not used, so undoing never removes something the account made before.
// The refused write is a record in a made-up collection
// (`dev.bespokebits.influx.scopeProbe`); if it is accepted it is deleted at
// once and the line fails. Nothing else is created or removed.
//
// A refusal (lines 4 and 5) counts only if an allowed read right after it
// still answers, so an expired token can't pass for a refused scope.
//
// It prints a table, PASS, FAIL, SKIP or NOTE per line, and writes a result
// file with no token, code, key, handle, DID or record address in it: the
// scope asked and granted, each line's result, each refusal's status, error
// code and (for 401 and 403) the server's message, and `complete` (every
// check ran) and `proven` (complete, and nothing failed). An address of
// something left behind is printed to the terminal only. Exits 0 when
// proven (or when `--check-only` passed), 1 when a check failed, 2 on a
// usage or setup error, 3 when a check was skipped. Node 22 or later; no
// packages.

import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import path from "node:path";
import readline from "node:readline/promises";
import { pathToFileURL } from "node:url";
import { APP_VIEW, READ_METHODS, compareGrant, scopeString } from "./bluesky-scopes.mjs";

const PUBLIC_APP_VIEW = "https://public.api.bsky.app";
const PLC_DIRECTORY = "https://plc.directory";
/** Bluesky's Discover feed, read when the account has no saved feed. */
const FALLBACK_FEED = "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/whats-hot";
/** A record type nobody uses, for the write that must be refused. */
const PROBE_COLLECTION = "dev.bespokebits.influx.scopeProbe";
/** A private read the app never makes, for the read that must be refused. */
const PROBE_READ = "app.bsky.notification.listNotifications";
const THREAD_DEPTH = 6;
const THREAD_PARENTS = 40;
const CALLBACK_WAIT_MS = 10 * 60 * 1000;

// MARK: Small helpers

const b64u = (bytes) => Buffer.from(bytes).toString("base64url");
const sha256 = (text) => crypto.createHash("sha256").update(text).digest();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export class UsageError extends Error {}

export function parseArgs(argv) {
  const options = { port: 8977, out: process.cwd(), post: null, checkOnly: false };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const value = () => {
      const next = argv[++i];
      if (next === undefined) throw new UsageError(`${arg} needs a value`);
      return next;
    };
    if (arg === "--port") options.port = Number(value());
    else if (arg === "--out") options.out = value();
    else if (arg === "--post") {
      options.post = value();
      if (!parsePostAddress(options.post)) throw new UsageError("--post takes a bsky.app post address or an at:// URI of a post");
    }
    else if (arg === "--check-only") options.checkOnly = true;
    else if (arg === "-h" || arg === "--help") options.help = true;
    else throw new UsageError(`unknown option ${arg}`);
  }
  if (!Number.isInteger(options.port) || options.port < 1024 || options.port > 65535) {
    throw new UsageError("--port takes a number from 1024 to 65535");
  }
  return options;
}

/** The loopback client ID: the redirect and the scope ride in its query. */
export function loopbackClientID(redirectURI, scope) {
  return `http://localhost?redirect_uri=${encodeURIComponent(redirectURI)}&scope=${encodeURIComponent(scope)}`;
}

/** `{did or handle, rkey}` from a bsky.app post address or an at:// URI. */
export function parsePostAddress(text) {
  const trimmed = String(text).trim();
  let match = /^at:\/\/([^/]+)\/app\.bsky\.feed\.post\/([^/?#]+)$/.exec(trimmed);
  if (match) return { actor: match[1], rkey: match[2] };
  match = /^https:\/\/bsky\.app\/profile\/([^/]+)\/post\/([^/?#]+)/.exec(trimmed);
  if (match) return { actor: decodeURIComponent(match[1]), rkey: match[2] };
  return null;
}

/** The scope the authorization page shows, from its hydration data. */
export function authorizePageScope(html) {
  const match = /__authorizeData"\]=JSON\.parse\(("(?:[^"\\]|\\.)*")\)/.exec(html);
  if (!match) return null;
  const data = JSON.parse(JSON.parse(match[1]));
  return typeof data.scope === "string" ? data.scope : null;
}

/**
 * A refusal's status and XRPC or OAuth error code, and for a 401 or 403 the
 * server's message, which names a missing scope. Never the rest of the body.
 */
export function refusal(response) {
  const out = { status: response.status, error: response.json?.error ?? null };
  const message = response.json?.message ?? response.json?.error_description;
  if ((response.status === 401 || response.status === 403) && typeof message === "string") out.message = message.slice(0, 300);
  return out;
}

/** `401 ScopeMissingError: Missing required scope …`, for a line's detail. */
function describe(response) {
  const r = refusal(response);
  return `${r.status}${r.error ? ` ${r.error}` : ""}${r.message ? `: ${r.message}` : ""}`;
}

// MARK: DPoP

class DPoPKey {
  constructor() {
    const { privateKey, publicKey } = crypto.generateKeyPairSync("ec", { namedCurve: "P-256" });
    this.privateKey = privateKey;
    const jwk = publicKey.export({ format: "jwk" });
    this.jwk = { kty: jwk.kty, crv: jwk.crv, x: jwk.x, y: jwk.y };
    /** The latest nonce each server sent, by origin. */
    this.nonces = new Map();
  }

  proof(method, url, accessToken) {
    const target = new URL(url);
    const header = { typ: "dpop+jwt", alg: "ES256", jwk: this.jwk };
    const payload = {
      jti: b64u(crypto.randomBytes(16)),
      htm: method,
      htu: `${target.origin}${target.pathname}`,
      iat: Math.floor(Date.now() / 1000),
    };
    const nonce = this.nonces.get(target.origin);
    if (nonce) payload.nonce = nonce;
    if (accessToken) payload.ath = b64u(sha256(accessToken));
    const input = `${b64u(JSON.stringify(header))}.${b64u(JSON.stringify(payload))}`;
    const signature = crypto.sign("sha256", Buffer.from(input), { key: this.privateKey, dsaEncoding: "ieee-p1363" });
    return `${input}.${b64u(signature)}`;
  }

  /**
   * Sends a request with a DPoP proof, once more if the server asks for a
   * fresh nonce. Answers the status, the JSON body if any, and the headers.
   */
  async send(method, url, { accessToken, headers = {}, body } = {}) {
    const origin = new URL(url).origin;
    for (let attempt = 0; attempt < 2; attempt++) {
      const previous = this.nonces.get(origin);
      const response = await fetch(url, {
        method,
        headers: {
          ...headers,
          DPoP: this.proof(method, url, accessToken),
          ...(accessToken ? { Authorization: `DPoP ${accessToken}` } : {}),
        },
        body,
        redirect: "manual",
        signal: AbortSignal.timeout(30_000),
      });
      const fresh = response.headers.get("dpop-nonce");
      if (fresh) this.nonces.set(origin, fresh);
      const text = await response.text();
      let json = null;
      try { json = text ? JSON.parse(text) : null; } catch { json = null; }
      const wantsNonce = (response.status === 400 || response.status === 401) && (
        json?.error === "use_dpop_nonce" || (response.headers.get("www-authenticate") ?? "").includes("use_dpop_nonce"));
      if (attempt === 0 && wantsNonce && fresh && fresh !== previous) continue;
      return { status: response.status, json, headers: response.headers };
    }
    throw new Error("unreachable");
  }
}

// MARK: Identity and metadata

async function getJSON(url) {
  const response = await fetch(url, { headers: { Accept: "application/json" }, signal: AbortSignal.timeout(20_000) });
  if (!response.ok) throw new Error(`${new URL(url).host} answered ${response.status} for ${new URL(url).pathname}`);
  return response.json();
}

async function resolveHandle(handle) {
  try {
    const response = await fetch(`https://${handle}/.well-known/atproto-did`, { signal: AbortSignal.timeout(10_000) });
    const text = response.ok ? (await response.text()).trim() : "";
    if (text.startsWith("did:")) return text;
  } catch { /* fall back to the app view */ }
  const body = await getJSON(`${PUBLIC_APP_VIEW}/xrpc/com.atproto.identity.resolveHandle?handle=${encodeURIComponent(handle)}`);
  if (!body.did?.startsWith("did:")) throw new Error("the handle did not resolve to a DID");
  return body.did;
}

async function didDocument(did) {
  if (did.startsWith("did:plc:")) return getJSON(`${PLC_DIRECTORY}/${did}`);
  if (did.startsWith("did:web:")) return getJSON(`https://${did.slice("did:web:".length)}/.well-known/did.json`);
  throw new Error("unsupported DID method");
}

/** The account's DID and PDS, with the handle checked both ways. */
async function resolveAccount(input) {
  const handle = input.trim().replace(/^@/, "").toLowerCase();
  const did = handle.startsWith("did:") ? handle : await resolveHandle(handle);
  const document = await didDocument(did);
  if (document.id !== did) throw new Error("the DID document names another DID");
  if (!handle.startsWith("did:")) {
    const claimed = (document.alsoKnownAs ?? []).find((a) => a.startsWith("at://"))?.slice(5).toLowerCase();
    if (claimed !== handle) throw new Error("the DID document does not name that handle back");
  }
  const service = (document.service ?? []).find((s) =>
    (s.id === "#atproto_pds" || s.id === `${did}#atproto_pds`) && s.type === "AtprotoPersonalDataServer");
  const pds = typeof service?.serviceEndpoint === "string" ? new URL(service.serviceEndpoint) : null;
  if (!pds || pds.protocol !== "https:") throw new Error("the DID document names no HTTPS PDS");
  return { did, handle: handle.startsWith("did:") ? null : handle, pds: pds.origin };
}

/** The PDS's authorization server, with its metadata checked. */
async function authorizationServer(pds) {
  const resource = await getJSON(`${pds}/.well-known/oauth-protected-resource`);
  const issuers = resource.authorization_servers ?? [];
  if (issuers.length !== 1) throw new Error("the PDS names no single authorization server");
  const issuer = new URL(issuers[0]).origin;
  const metadata = await getJSON(`${issuer}/.well-known/oauth-authorization-server`);
  const problems = [];
  if (metadata.issuer !== issuer) problems.push("issuer differs from its address");
  for (const name of ["authorization_endpoint", "token_endpoint", "pushed_authorization_request_endpoint", "revocation_endpoint"]) {
    if (!metadata[name]?.startsWith("https://")) problems.push(`no HTTPS ${name}`);
  }
  if (!metadata.scopes_supported?.includes("atproto")) problems.push("atproto not in scopes_supported");
  if (!metadata.dpop_signing_alg_values_supported?.includes("ES256")) problems.push("no ES256 DPoP");
  if (!metadata.code_challenge_methods_supported?.includes("S256")) problems.push("no S256 PKCE");
  if (!metadata.token_endpoint_auth_methods_supported?.includes("none")) problems.push("no public clients");
  if (metadata.authorization_response_iss_parameter_supported !== true) problems.push("no iss in the callback");
  return { metadata, problems };
}

// MARK: OAuth

function pkce() {
  const verifier = b64u(crypto.randomBytes(32));
  return { verifier, challenge: b64u(sha256(verifier)) };
}

const FORM = { "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json" };

/** A pushed authorization request; the authorization URL it leads to. */
async function pushRequest(server, client, key, { loginHint } = {}) {
  const { verifier, challenge } = pkce();
  const state = b64u(crypto.randomBytes(16));
  const fields = {
    client_id: client.id, response_type: "code", code_challenge: challenge, code_challenge_method: "S256",
    state, redirect_uri: client.redirect, scope: client.scope,
  };
  if (loginHint) fields.login_hint = loginHint;
  const response = await key.send("POST", server.pushed_authorization_request_endpoint, {
    headers: FORM, body: new URLSearchParams(fields),
  });
  if (response.status !== 201 && response.status !== 200) {
    return { ok: false, refusal: refusal(response) };
  }
  const requestURI = response.json?.request_uri;
  const url = `${server.authorization_endpoint}?client_id=${encodeURIComponent(client.id)}&request_uri=${encodeURIComponent(requestURI)}`;
  return { ok: true, status: response.status, url, state, verifier, expiresIn: Number(response.json?.expires_in) || null };
}

/** The authorization page as a browser opening it would get it. */
function fetchPage(url) {
  return new Promise((resolve, reject) => {
    https.get(url, {
      headers: {
        Accept: "text/html", "User-Agent": "Mozilla/5.0 (influx scope proof)",
        "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document", "Sec-Fetch-Site": "none",
      },
      timeout: 20_000,
    }, (response) => {
      let html = "";
      response.setEncoding("utf8");
      response.on("data", (chunk) => { html += chunk; });
      response.on("end", () => resolve({ status: response.statusCode, html }));
    }).on("error", reject).on("timeout", function () { this.destroy(new Error("timed out")); });
  });
}

/** Waits on 127.0.0.1 for the browser to come back to `/callback`. */
function waitForCallback(port) {
  let server;
  const done = new Promise((resolve, reject) => {
    server = http.createServer((request, response) => {
      const url = new URL(request.url, `http://127.0.0.1:${port}`);
      if (url.pathname !== "/callback" || !url.searchParams.has("state")) {
        response.writeHead(404).end();
        return;
      }
      response.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
      response.end("<!doctype html><title>Influx scope proof</title><p>The sign-in came back. The terminal shows the results; this tab can be closed.</p>");
      resolve(url.searchParams);
    });
    server.on("error", reject);
    server.listen(port, "127.0.0.1");
    setTimeout(() => reject(new Error("no sign-in came back within 10 minutes")), CALLBACK_WAIT_MS).unref();
  });
  return {
    ready: new Promise((resolve, reject) => { server.once("listening", resolve); server.once("error", reject); }),
    done: done.finally(() => server.close()),
  };
}

// MARK: The account's API

class Account {
  constructor({ did, pds, key, accessToken }) {
    Object.assign(this, { did, pds, key, accessToken });
  }

  get(method, params = {}, { viaAppView = true } = {}) {
    const query = new URLSearchParams();
    for (const [name, value] of Object.entries(params)) {
      for (const one of [].concat(value)) if (one !== undefined && one !== null) query.append(name, String(one));
    }
    const qs = query.toString();
    return this.key.send("GET", `${this.pds}/xrpc/${method}${qs ? `?${qs}` : ""}`, {
      accessToken: this.accessToken,
      headers: { Accept: "application/json", ...(viaAppView ? { "atproto-proxy": APP_VIEW } : {}) },
    });
  }

  procedure(method, input, { viaAppView }) {
    return this.key.send("POST", `${this.pds}/xrpc/${method}`, {
      accessToken: this.accessToken,
      headers: { Accept: "application/json", "Content-Type": "application/json", ...(viaAppView ? { "atproto-proxy": APP_VIEW } : {}) },
      body: JSON.stringify(input),
    });
  }

  createRecord(collection, record) {
    return this.procedure("com.atproto.repo.createRecord", {
      repo: this.did, collection, record: { $type: collection, ...record, createdAt: new Date().toISOString() },
    }, { viaAppView: false });
  }

  deleteRecord(uri) {
    const [, , repo, collection, rkey] = uri.split("/");
    return this.procedure("com.atproto.repo.deleteRecord", { repo, collection, rkey }, { viaAppView: false });
  }

  /** Whether a record exists, read from the PDS without a token. */
  async recordExists(uri) {
    const [, , repo, collection, rkey] = uri.split("/");
    const response = await fetch(`${this.pds}/xrpc/com.atproto.repo.getRecord?${new URLSearchParams({ repo, collection, rkey })}`,
      { signal: AbortSignal.timeout(20_000) });
    if (response.ok) return true;
    const body = await response.json().catch(() => null);
    if (response.status === 400 && body?.error === "RecordNotFound") return false;
    throw new Error(`getRecord answered ${response.status}`);
  }
}

// MARK: The proof

/** How long `eventually` waits between tries; the tests shorten it. */
export const timing = { retryMs: 1000 };

export class Results {
  constructor({ log = console.log } = {}) {
    this.lines = [];
    this.log = log;
  }

  add(id, check, status, detail = "", extra = {}) {
    const line = { ...extra, id, check, status, detail };
    this.lines.push(line);
    this.log(`  ${status.padEnd(4)} ${id} ${check}${detail ? `: ${detail}` : ""}`);
    return line;
  }

  /** Says what comes next, before a write. */
  announce(text) { this.log(`\n> ${text}`); }

  /** Something the reader must act on, such as a record left behind. Its
   * text may hold an address, so it goes to the terminal only. */
  alert(text) { this.log(`\n!!! ${text}\n`); }

  get failed() { return this.lines.some((l) => l.status === "FAIL"); }
  get skipped() { return this.lines.some((l) => l.status === "SKIP"); }

  table() {
    const width = Math.max(...this.lines.map((l) => `${l.id} ${l.check}`.length));
    const rows = this.lines.map((l) => `${l.status.padEnd(4)}  ${`${l.id} ${l.check}`.padEnd(width)}  ${l.detail}`);
    return ["RESULT  CHECK", ...rows].join("\n");
  }
}

/** Retries `check` a few times: the app view indexes writes a moment late. */
async function eventually(check, tries = 5) {
  for (let i = 0; i < tries; i++) {
    if (await check()) return true;
    await sleep(timing.retryMs * (i + 1));
  }
  return false;
}

/**
 * A refusal proves the scopes only if the session still works: an expired
 * or broken token is refused too. So a refused call is followed by one the
 * scopes allow, which must answer.
 */
async function refusedForScope(results, id, check, response, account) {
  if (response.status !== 401 && response.status !== 403) {
    results.add(id, check, "FAIL", response.status === 200 ? "accepted" : `not a refusal: ${describe(response)}`,
      { refusal: refusal(response) });
    return;
  }
  const control = await account.get("app.bsky.feed.getTimeline", { limit: 1 });
  if (control.status !== 200) {
    results.add(id, check, "FAIL", `${describe(response)}, but an allowed read failed too (${control.status}), so it proves nothing`,
      { refusal: refusal(response), control: refusal(control) });
    return;
  }
  results.add(id, check, "PASS", describe(response), { refusal: refusal(response) });
}

async function preConsent(results, server, client) {
  // A throwaway request: the page binds a request to whoever opens it first,
  // so the one the reader opens is pushed separately.
  const key = new DPoPKey();
  const pushed = await pushRequest(server, client, key);
  if (!pushed.ok) {
    results.add("0b", "a pushed request with the narrow scopes is accepted", "FAIL",
      `${pushed.refusal.status} ${pushed.refusal.error ?? ""}`.trim(), { refusal: pushed.refusal });
    return false;
  }
  results.add("0b", "a pushed request with the narrow scopes is accepted", "PASS", `HTTP ${pushed.status}`);
  const page = await fetchPage(pushed.url).catch(() => ({ status: 0, html: "" }));
  const shown = page.status === 200 ? authorizePageScope(page.html) : null;
  if (shown === null) {
    results.add("0c", "the authorization page keeps every scope asked", "FAIL",
      `could not read the scope from the page (HTTP ${page.status})`);
    return false;
  }
  const { extra, missing } = compareGrant(client.scope, shown);
  results.add("0c", "the authorization page keeps every scope asked", extra.length || missing.length ? "FAIL" : "PASS",
    extra.length || missing.length ? `dropped ${missing.join(", ") || "none"}; added ${extra.join(", ") || "none"}` : "all kept",
    { scopeShown: shown });
  return !(extra.length || missing.length);
}

/** The post the writes use: `--post`, else the account's newest own post. */
async function choosePost(account, option, ask) {
  let address = option;
  for (;;) {
    let uri;
    if (address) {
      const parsed = parsePostAddress(address);
      if (!parsed) {
        address = (await ask("That is not a bsky.app post address or an at:// URI. Paste another, or press Enter to skip the writes: ")).trim();
        if (!address) return null;
        continue;
      }
      const did = parsed.actor.startsWith("did:") ? parsed.actor : await resolveHandle(parsed.actor.toLowerCase());
      uri = `at://${did}/app.bsky.feed.post/${parsed.rkey}`;
    } else {
      const response = await fetch(`${account.pds}/xrpc/com.atproto.repo.listRecords?${new URLSearchParams({
        repo: account.did, collection: "app.bsky.feed.post", limit: "1",
      })}`, { signal: AbortSignal.timeout(20_000) });
      uri = response.ok ? (await response.json()).records?.[0]?.uri : undefined;
      if (!uri) {
        address = (await ask("The account has no post of its own. Paste the address of a post to like, repost and bookmark (each undone at once), or press Enter to skip the writes: ")).trim();
        if (!address) return null;
        continue;
      }
    }
    const response = await account.get("app.bsky.feed.getPosts", { uris: uri });
    const post = response.json?.posts?.find((p) => p.uri === uri);
    if (response.status !== 200 || !post) return { uri, cid: null, response };
    const viewer = post.viewer ?? {};
    const already = [viewer.like && "liked", viewer.repost && "reposted", viewer.bookmarked && "bookmarked"].filter(Boolean);
    if (!already.length) return { uri, cid: post.cid, response, own: !address };
    address = (await ask(`The account has already ${already.join(" and ")} that post, so undoing would remove its own. Paste the address of another post, or press Enter to skip the writes: `)).trim();
    if (!address) return null;
  }
}

export async function reads(results, account, post) {
  const ok = (r) => r.status === 200;
  const line = (method, response, detail = "") => results.add("2", method,
    ok(response) ? "PASS" : "FAIL", ok(response) ? detail || "answered" : describe(response),
    ok(response) ? {} : { refusal: refusal(response) });

  line("app.bsky.feed.getTimeline", await account.get("app.bsky.feed.getTimeline", { limit: 1 }));

  const preferences = await account.get("app.bsky.actor.getPreferences");
  const saved = (preferences.json?.preferences ?? [])
    .find((p) => p.$type === "app.bsky.actor.defs#savedFeedsPrefV2")?.items?.filter((i) => i.type === "feed") ?? [];
  line("app.bsky.actor.getPreferences", preferences, `${saved.length} saved feed${saved.length === 1 ? "" : "s"}`);

  const feeds = saved.length ? saved.slice(0, 25).map((i) => i.value) : [FALLBACK_FEED];
  const from = saved.length ? "a saved feed" : "Bluesky's Discover feed (no saved feed)";
  line("app.bsky.feed.getFeedGenerators", await account.get("app.bsky.feed.getFeedGenerators", { feeds }), from);
  const feed = await account.get("app.bsky.feed.getFeed", { feed: feeds[0], limit: 1 });
  line("app.bsky.feed.getFeed", feed, from);
  results.add("2", "app.bsky.feed.getFeedSkeleton", ok(feed) ? "PASS" : "FAIL",
    ok(feed) ? "checked by the PDS within getFeed" : "getFeed was refused");

  if (post) {
    line("app.bsky.feed.getPosts", post.response, post.own ? "the account's own newest post" : "the post given");
    line("app.bsky.feed.getPostThread", await account.get("app.bsky.feed.getPostThread", {
      uri: post.uri, depth: THREAD_DEPTH, parentHeight: THREAD_PARENTS,
    }));
  } else {
    results.add("2", "app.bsky.feed.getPosts", "SKIP", "no post to read");
    results.add("2", "app.bsky.feed.getPostThread", "SKIP", "no post to read");
  }
  line("app.bsky.bookmark.getBookmarks", await account.get("app.bsky.bookmark.getBookmarks", { limit: 100 }));

  // A method added to the set later must get a check here too.
  const checked = new Set(results.lines.filter((l) => l.id === "2").map((l) => l.check));
  for (const method of READ_METHODS.filter((m) => !checked.has(m))) {
    results.add("2", method, "FAIL", "in the scope set, but this script has no check for it");
  }
}

/** Creates a like or repost, then deletes it, whatever happens between. */
export async function recordWrite(results, account, post, collection, name) {
  const check = `${name}: create and delete`;
  results.announce(`Next: ${name} the post, then delete the ${name} at once.`);
  const created = await account.createRecord(collection, { subject: { uri: post.uri, cid: post.cid } });
  if (created.status !== 200 || !created.json?.uri) {
    results.add("3", check, "FAIL", `create refused: ${describe(created)}`, { refusal: refusal(created) });
    return;
  }
  const uri = created.json.uri;
  let existed = null;
  let deleted = null;
  let gone = false;
  try {
    existed = await account.recordExists(uri).catch(() => null);
  } finally {
    try {
      deleted = await account.deleteRecord(uri);
      gone = deleted.status === 200 && await eventually(async () => (await account.recordExists(uri)) === false);
    } catch { /* reported below */ }
    if (!gone) results.alert(`The ${name} was not undone. Remove it in Bluesky: ${uri}`);
  }
  if (!gone) {
    const why = !deleted ? "the delete did not complete"
      : deleted.status === 200 ? "the delete answered, but the record is still there" : `the delete was refused: ${describe(deleted)}`;
    results.add("3", check, "FAIL", `${why}; remove it by hand (its address is printed above)`,
      deleted && deleted.status !== 200 ? { refusal: refusal(deleted) } : {});
    return;
  }
  results.add("3", check, existed === false ? "FAIL" : "PASS",
    existed === false ? "created, but the PDS did not show it" : "created, deleted, and the PDS shows it gone");
}

/** Sets a bookmark, then clears it, whatever happens between. */
export async function bookmarkWrite(results, account, post) {
  const check = "bookmark: set and clear";
  results.announce("Next: bookmark the post, then clear the bookmark at once.");
  const listed = async () => {
    const page = await account.get("app.bsky.bookmark.getBookmarks", { limit: 100 });
    return page.status === 200 && (page.json?.bookmarks ?? []).some((b) => b.subject?.uri === post.uri || b.item?.uri === post.uri);
  };
  const set = await account.procedure("app.bsky.bookmark.createBookmark", { uri: post.uri, cid: post.cid }, { viaAppView: true });
  if (set.status !== 200) {
    results.add("3", check, "FAIL", `set refused: ${describe(set)}`, { refusal: refusal(set) });
    return;
  }
  let shown = false;
  let cleared = null;
  let gone = false;
  try {
    shown = await eventually(listed);
  } catch { /* reported as not shown */ } finally {
    try {
      cleared = await account.procedure("app.bsky.bookmark.deleteBookmark", { uri: post.uri }, { viaAppView: true });
      gone = cleared.status === 200 && await eventually(async () => !(await listed()));
    } catch { /* reported below */ }
    if (!gone) results.alert(`The bookmark was not cleared. Remove it from Bluesky's Saved list: ${post.uri}`);
  }
  if (!gone) {
    const why = !cleared ? "the clear did not complete"
      : cleared.status === 200 ? "the clear answered, but the bookmark is still listed" : `the clear was refused: ${describe(cleared)}`;
    results.add("3", check, "FAIL", `${why}; remove it by hand`, cleared && cleared.status !== 200 ? { refusal: refusal(cleared) } : {});
    return;
  }
  results.add("3", check, shown ? "PASS" : "FAIL",
    shown ? "set, listed, cleared, and no longer listed" : "set and cleared, but it was never listed");
}

export async function refusedWrite(results, account) {
  const check = "a write outside the scopes is refused";
  results.announce(`Next: try to write a record in ${PROBE_COLLECTION}, which the scopes do not allow; it must be refused.`);
  const response = await account.createRecord(PROBE_COLLECTION, { note: "Influx scope proof; deleted at once" });
  if (response.status === 200 && response.json?.uri) {
    const uri = response.json.uri;
    let gone = false;
    try {
      const deleted = await account.deleteRecord(uri);
      gone = deleted.status === 200 && await eventually(async () => (await account.recordExists(uri)) === false);
    } catch { /* reported below */ }
    if (!gone) results.alert(`A record outside the scopes was written and is still there. Remove it: ${uri}`);
    results.add("4", check, "FAIL", gone ? "accepted, then deleted" : "accepted, and could not be deleted (its address is printed above)");
    return;
  }
  await refusedForScope(results, "4", check, response, account);
}

export async function refusedRead(results, account) {
  const response = await account.get(PROBE_READ, { limit: 1 });
  await refusedForScope(results, "5", `a read outside the scopes is refused (${PROBE_READ})`, response, account);
}

/**
 * Revokes the session, then checks that its refresh token is dead and what
 * its access token still does. `oauth.revoke(token)` and
 * `oauth.refresh(token)` post to the authorization server.
 */
export async function revokeAndCheck(results, oauth, account, session, now = Date.now) {
  const revoked = await oauth.revoke(session.refreshToken);
  results.add("6a", "the session is revoked", revoked.status === 200 ? "PASS" : "FAIL",
    revoked.status === 200 ? "HTTP 200" : describe(revoked), revoked.status === 200 ? {} : { refusal: refusal(revoked) });

  const refreshed = await oauth.refresh(session.refreshToken);
  const dead = refreshed.status === 400 && refreshed.json?.error === "invalid_grant";
  results.add("6b", "a refresh after revoking is refused", dead ? "PASS" : "FAIL",
    dead ? describe(refreshed) : `expected 400 invalid_grant, got ${describe(refreshed)}`, { refusal: refusal(refreshed) });
  if (refreshed.status === 200 && refreshed.json?.refresh_token) {
    // It should not have worked; end what it started too.
    await oauth.revoke(refreshed.json.refresh_token).catch(() => {});
  }

  const call = await account.get("app.bsky.feed.getTimeline", { limit: 1 });
  const left = Math.max(0, Math.round((session.expiresAt - now()) / 1000));
  if (call.status === 401 || call.status === 403) {
    results.add("6c", "a call with the access token after revoking fails", "PASS", describe(call), { refusal: refusal(call) });
  } else {
    results.add("6c", "a call with the access token after revoking fails", "NOTE",
      `still answered ${call.status}: revoking ends refreshes, but the access token keeps working until it expires, in about ${left} s`,
      { httpStatus: call.status, accessTokenSecondsLeft: left });
  }
}

/**
 * What the run proved: `complete` when every check ran (no SKIP, and not
 * `--check-only`), `proven` when it is complete and nothing failed.
 */
export function verdict(results, { checkOnly = false, signedIn = false } = {}) {
  const complete = !checkOnly && signedIn && !results.skipped && results.lines.some((l) => l.id === "6c");
  return { complete, failed: results.failed, proven: complete && !results.failed };
}

function writeResults(options, record) {
  const target = options.out.endsWith(".json")
    ? options.out
    : path.join(options.out, `bluesky-scope-proof-${record.startedAt.replace(/[:.]/g, "-")}.json`);
  fs.mkdirSync(path.dirname(path.resolve(target)), { recursive: true });
  fs.writeFileSync(target, `${JSON.stringify(record, null, 2)}\n`, { mode: 0o644 });
  return target;
}

async function main() {
  const options = parseArgs(process.argv.slice(2));
  if (options.help) {
    console.log(fs.readFileSync(new URL(import.meta.url), "utf8").split("\n").slice(1)
      .filter((l) => l.startsWith("//")).map((l) => l.slice(3)).join("\n"));
    return 0;
  }
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  const ask = (question) => rl.question(question);
  const results = new Results();
  const record = { script: "bluesky-scope-proof", startedAt: new Date().toISOString(), lines: results.lines };
  const scope = scopeString();
  const redirect = `http://127.0.0.1:${options.port}/callback`;
  const client = { id: loopbackClientID(redirect, scope), redirect, scope };
  record.scopeAsked = scope;
  record.client = "loopback (http://localhost client ID, public)";

  let session = null;
  let account = null;
  let server = null;
  const outcome = { results, record, get signedIn() { return Boolean(session); } };
  try {
    const handle = (await ask("Bluesky handle to sign in as (for example name.bsky.social): ")).trim();
    if (!handle) throw new UsageError("a handle is needed");
    console.log("\nChecks before signing in:");
    const identity = await resolveAccount(handle);
    const found = await authorizationServer(identity.pds);
    server = found.metadata;
    record.authorizationServer = server.issuer;
    results.add("0a", "the authorization server's metadata", found.problems.length ? "FAIL" : "PASS",
      found.problems.length ? found.problems.join("; ") : `${server.issuer}: PAR, PKCE S256, DPoP ES256, public clients, revocation`);
    if (found.problems.length) return outcome;
    if (!await preConsent(results, server, client)) return outcome;
    if (options.checkOnly) {
      console.log("\n--check-only: stopping before the sign-in.");
      return outcome;
    }

    const key = new DPoPKey();
    const pushed = await pushRequest(server, client, key, { loginHint: identity.handle ?? identity.did });
    if (!pushed.ok) {
      results.add("1", "the sign-in completes", "FAIL", `pushed request refused: ${pushed.refusal.status} ${pushed.refusal.error ?? ""}`.trim());
      return outcome;
    }
    const callback = waitForCallback(options.port);
    await callback.ready;
    const good = pushed.expiresIn ? ` It is good for ${Math.round(pushed.expiresIn / 60)} minutes.` : "";
    console.log(`
Open this address in a browser and sign in to Bluesky as ${identity.handle ?? "the account"}.${good}
Approve every permission it shows: leaving one out fails line 1.
If the browser is on another machine, forward port ${options.port} to this one first
(ssh -L ${options.port}:127.0.0.1:${options.port} <this machine>).

${pushed.url}

Waiting for the browser to come back to ${redirect} …`);
    const params = await callback.done;
    if (params.get("state") !== pushed.state) throw new Error("the callback's state is not this sign-in's");
    if (params.get("iss") !== server.issuer) throw new Error("the callback's issuer is not the authorization server");
    if (params.get("error")) {
      results.add("1", "the sign-in completes", "FAIL", `the authorization server answered ${params.get("error")}`,
        { refusal: { status: null, error: params.get("error") } });
      return outcome;
    }
    const tokens = await key.send("POST", server.token_endpoint, {
      headers: FORM,
      body: new URLSearchParams({
        grant_type: "authorization_code", code: params.get("code") ?? "", redirect_uri: redirect,
        client_id: client.id, code_verifier: pushed.verifier,
      }),
    });
    if (tokens.status !== 200 || !tokens.json?.access_token) {
      results.add("1", "the sign-in completes", "FAIL", `token request refused: ${describe(tokens)}`, { refusal: refusal(tokens) });
      return outcome;
    }
    const t = tokens.json;
    session = { refreshToken: t.refresh_token, expiresAt: Date.now() + (Number(t.expires_in) || 300) * 1000 };
    account = new Account({ did: identity.did, pds: identity.pds, key, accessToken: t.access_token });
    record.scopeGranted = t.scope ?? null;
    const problems = [];
    if (String(t.token_type).toLowerCase() !== "dpop") problems.push(`token type ${t.token_type}`);
    if (t.sub !== identity.did) problems.push("signed in as another account");
    if (!t.refresh_token) problems.push("no refresh token");
    const { extra, missing } = compareGrant(scope, t.scope ?? "");
    if (extra.length) problems.push(`granted more: ${extra.join(", ")}`);
    if (missing.length) problems.push(`granted less: ${missing.join(", ")}`);
    console.log("\nChecks after signing in:");
    results.add("1", "the sign-in completes with exactly the narrow scopes", problems.length ? "FAIL" : "PASS",
      problems.length ? problems.join("; ") : "DPoP tokens; scope granted equals scope asked");
    if (t.sub !== identity.did) return outcome;

    const post = await choosePost(account, options.post, ask);
    await reads(results, account, post);
    if (!post || !post.cid) {
      results.add("3", "like, repost and bookmark", "SKIP", post ? "the post could not be read" : "no post chosen");
    } else {
      await recordWrite(results, account, post, "app.bsky.feed.like", "like");
      await recordWrite(results, account, post, "app.bsky.feed.repost", "repost");
      await bookmarkWrite(results, account, post);
    }
    await refusedWrite(results, account);
    await refusedRead(results, account);
  } catch (error) {
    if (error instanceof UsageError) throw error;
    results.add("!", "stopped", "FAIL", error.message);
  } finally {
    if (session && account && server) {
      console.log("\nEnding the session:");
      const post = (endpoint, fields) => account.key.send("POST", endpoint, { headers: FORM, body: new URLSearchParams(fields) });
      const oauth = {
        revoke: (token) => post(server.revocation_endpoint, { token, token_type_hint: "refresh_token", client_id: client.id }),
        refresh: (token) => post(server.token_endpoint, { grant_type: "refresh_token", refresh_token: token, client_id: client.id }),
      };
      await revokeAndCheck(results, oauth, account, session).catch((error) =>
        results.add("6", "revoking", "FAIL", `${error.message}; the session may still be live: revoke it from the account's settings at Bluesky`));
    }
    rl.close();
  }
  return outcome;
}

async function run() {
  const options = parseArgs(process.argv.slice(2));
  const outcome = await main();
  if (typeof outcome === "number") return outcome;
  const { results, record, signedIn } = outcome ?? {};
  if (!results?.lines.length) return 2;
  Object.assign(record, { finishedAt: new Date().toISOString(), ...verdict(results, { checkOnly: options.checkOnly, signedIn }) });
  const file = writeResults(options, record);
  const summary = record.proven ? "PROVEN: every check passed."
    : record.failed ? "NOT PROVEN: a check failed."
      : options.checkOnly ? "Pre-consent checks passed (--check-only)." : "INCOMPLETE: a check was skipped.";
  console.log(`\n${results.table()}\n\n${summary}\nResult file (no tokens, codes, keys, handle or DID): ${file}`);
  if (record.failed) return 1;
  return record.complete || options.checkOnly ? 0 : 3;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  run().then((code) => process.exit(code), (error) => {
    console.error(error instanceof UsageError ? `usage: ${error.message}` : `error: ${error.message}`);
    process.exit(2);
  });
}
