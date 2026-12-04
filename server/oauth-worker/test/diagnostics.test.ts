// Diagnostics from paired test devices (ADR 0044): only an attested install
// holding the current pairing token may send, a line sent again is kept
// once, lines are found by row, address, handle and source, only the
// diagnostics read key reads them, and they go after 7 days.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createWorker, type Env } from "../src/index.ts";
import { DAILY_BYTES_PER_INSTALL, DAILY_BYTES_TOTAL, termsOf, validUpload, type Line, type Upload } from "../src/diagnostics.ts";
import { LEGACY_DELETE_DAILY_LIMIT, MAX_BATCH_BYTES } from "../src/objects.ts";
import { attestEnv, b64, DIAGNOSTICS_READ, enc, makeAssertion, makeAttestation, makePki, PREVIEW, READ, RELEASE, TEAM, type Keys } from "./helpers.ts";

const ORIGIN = "https://influx.bespokebits.dev";
const pki = await makePki();
const worker = createWorker({ roots: pki.roots });
const HOUR_MS = 60 * 60 * 1000;
const ago = (ms: number) => new Date(Date.now() - ms).toISOString();

const INSTALL = "6B1E1F0A-2C3D-4E5F-8091-A2B3C4D5E6F7";
const ADDRESS = "https://bridge.example/users/someone/statuses/123";

const ROW: Line = {
  log: "row",
  id: 7,
  at: ago(HOUR_MS),
  event: "placed",
  mergeKey: "urn:uuid:aaaa",
  sortDate: ago(HOUR_MS),
  how: "ownTime",
  via: "refresh",
  offered: false,
  source: "mastodon:home",
  remoteID: "123",
  copies: [
    {
      source: "mastodon:home",
      sourceTitle: "Home",
      sourceKind: "mastodonHome",
      remoteID: "123",
      address: ADDRESS,
      author: "Someone",
      handle: "@Someone@bridge.example",
      published: ago(HOUR_MS),
      fetched: ago(HOUR_MS),
      shown: true,
    },
  ],
};
const JOURNAL: Line = { log: "journal", id: 3, at: ago(HOUR_MS), topic: "merge", message: "place from iCloud won" };
const REFRESH: Line = {
  log: "refresh",
  id: 11,
  at: ago(HOUR_MS),
  source: "sammy:following",
  sourceTitle: "Following",
  sourceKind: "sammyFeed",
  direction: "newer",
  started: ago(HOUR_MS),
  outcome: "fetched",
  newItems: 0,
};

const UPLOAD: Upload = { install: INSTALL, platform: "ios", build: "2611282051", os: "27.1", device: "iPhone16,2", lines: [ROW, JOURNAL, REFRESH] };

async function newChallenge(env: Env): Promise<string> {
  const response = await worker.fetch(new Request(`${ORIGIN}/oauth/challenge`, { method: "POST" }), env);
  assert.equal(response.status, 200);
  return ((await response.json()) as { challenge: string }).challenge;
}

type Key = { keyId: string; leaf: Keys; appId: string };

async function registered(env: Env, bundle = RELEASE): Promise<Key> {
  const challenge = await newChallenge(env);
  const made = await makeAttestation(pki, { challenge, bundle });
  const response = await worker.fetch(
    new Request(`${ORIGIN}/oauth/register`, {
      method: "POST",
      body: JSON.stringify({ platform: "ios", appId: bundle, keyId: b64(made.keyId), attestation: b64(made.attestation), challenge }),
    }),
    env,
  );
  assert.equal(response.status, 201);
  return { keyId: ((await response.json()) as { keyId: string }).keyId, leaf: made.leaf, appId: `${TEAM}.${bundle}` };
}

async function paired(env: Env, headers = DIAGNOSTICS_READ): Promise<Response> {
  return worker.fetch(new Request(`${ORIGIN}/diagnostics/pair`, { method: "POST", ...headers }), env);
}

async function token(env: Env): Promise<string> {
  const response = await paired(env);
  assert.equal(response.status, 200);
  return ((await response.json()) as { token: string }).token;
}

/** An upload as the app sends one: a fresh challenge beside it, attested by `key` unless it is nil. */
async function uploadRequest(env: Env, key: Key | undefined, counter: number, body: Record<string, unknown>): Promise<Request> {
  const bytes = enc.encode(JSON.stringify({ challenge: await newChallenge(env), upload: UPLOAD, ...body }));
  const headers: Record<string, string> = { "Content-Type": "application/json", "CF-Connecting-IP": "203.0.113.7" };
  if (key) {
    headers["X-Influx-Key"] = key.keyId;
    headers["X-Influx-Assertion"] = b64(await makeAssertion(key.leaf, bytes, counter, key.appId));
  }
  return new Request(`${ORIGIN}/diagnostics/upload`, { method: "POST", headers, body: bytes });
}

async function search(env: Env, query = "", headers = DIAGNOSTICS_READ): Promise<Response> {
  return worker.fetch(new Request(`${ORIGIN}/diagnostics/search${query}`, headers), env);
}

type Found = { lines: (Line & { install: string; receivedAt: string })[]; installs: Record<string, Record<string, string>> };

async function found(env: Env, query = ""): Promise<Found> {
  const response = await search(env, query);
  assert.equal(response.status, 200);
  return (await response.json()) as Found;
}

async function expectError(response: Response, status: number, code: string, label?: string) {
  assert.equal(response.status, status, label);
  assert.deepEqual(await response.json(), { error: code }, label);
}

test("pairing needs the diagnostics read key, not the read key, and a new token retires the old", async () => {
  const { env } = await attestEnv();
  await expectError(await paired(env, READ), 401, "read_key_required");
  await expectError(await paired(env, { headers: {} } as typeof READ), 401, "read_key_required");
  await expectError(await paired((await attestEnv({ DIAGNOSTICS_READ_KEY: "off" })).env), 503, "not_configured");
  const first = await token(env);
  assert.match(first, /^dg_[A-Za-z0-9_-]{43}$/);
  const key = await registered(env);
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: first }), env)).status, 200);
  const second = await token(env);
  assert.notEqual(second, first);
  await expectError(await worker.fetch(await uploadRequest(env, key, 2, { token: first }), env), 403, "not_paired");
  assert.equal((await worker.fetch(await uploadRequest(env, key, 3, { token: second }), env)).status, 200);
});

test("switching the read key off stops devices already paired from being heard", async () => {
  const { env } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const off = { ...env, DIAGNOSTICS_READ_KEY: "off" };
  await expectError(await worker.fetch(await uploadRequest(off, key, 1, { token: paired }), off), 503, "not_configured");
  assert.equal((await found(env)).lines.length, 0);
});

test("an install without the token is refused before attestation, so it spends nothing", async () => {
  const { env, keys } = await attestEnv();
  await token(env);
  const key = await registered(env);
  const before = JSON.stringify(keys.storage(key.keyId).map.get("key"));
  await expectError(await worker.fetch(await uploadRequest(env, key, 1, {}), env), 403, "not_paired");
  await expectError(await worker.fetch(await uploadRequest(env, key, 1, { token: `dg_${"A".repeat(43)}` }), env), 403, "not_paired");
  // Its key's counter and allowance are as they were.
  assert.equal(JSON.stringify(keys.storage(key.keyId).map.get("key")), before);
});

test("a paired upload without attestation, or with a forged one, is refused", async () => {
  const { env } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  await expectError(await worker.fetch(await uploadRequest(env, undefined, 1, { token: paired }), env), 401, "attestation_required");
  const replayed = await uploadRequest(env, key, 1, { token: paired });
  assert.equal((await worker.fetch(replayed.clone(), env)).status, 200);
  await expectError(await worker.fetch(replayed, env), 401, "attestation_required");
});

test("lines are stored with nothing about the caller, and found by row, address, handle and source", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const response = await worker.fetch(await uploadRequest(env, key, 1, { token: paired }), env);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { stored: 3, repeated: 0, skipped: 0 });
  const text = JSON.stringify([...diagnostics.storage("diagnostics").map.entries()]);
  for (const secret of ["203.0.113.7", key.keyId, paired]) assert.ok(!text.includes(secret), secret);

  const all = await found(env);
  assert.deepEqual(all.lines.map((line) => line.log).sort(), ["journal", "refresh", "row"]);
  assert.deepEqual(all.installs[INSTALL], { app: "influx", platform: "ios", build: "2611282051", os: "27.1", device: "iPhone16,2", lastSeen: all.installs[INSTALL].lastSeen });
  for (const q of [ADDRESS, "urn:uuid:aaaa", "someone@bridge.example", "@SOMEONE@bridge.example"]) {
    const { lines } = await found(env, `?q=${encodeURIComponent(q)}`);
    assert.deepEqual(lines.map((line) => line.log), ["row"], q);
    assert.equal(lines[0].install, INSTALL);
  }
  assert.deepEqual((await found(env, "?q=following")).lines.map((line) => line.log), ["refresh"]);
  assert.deepEqual((await found(env, "?log=journal")).lines.map((line) => line.id), [3]);
  assert.deepEqual((await found(env, `?since=${encodeURIComponent(ago(10 * 60 * 1000))}`)).lines, []);
  assert.equal((await found(env, "?q=nothing-like-it")).lines.length, 0);
});

test("an upload sent again is kept once", async () => {
  const { env } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: paired }), env)).status, 200);
  const again = await worker.fetch(await uploadRequest(env, key, 2, { token: paired }), env);
  assert.deepEqual(await again.json(), { stored: 0, repeated: 3, skipped: 0 });
  assert.equal((await found(env)).lines.length, 3);
});

test("search is newest first, honours its limit, and needs the diagnostics read key", async () => {
  const { env } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const lines = Array.from({ length: 30 }, (_, index): Line => ({ ...JOURNAL, id: index + 1, at: ago((30 - index) * 60 * 1000) }));
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines } }), env)).status, 200);
  assert.deepEqual((await found(env, "?limit=3")).lines.map((line) => line.id), [30, 29, 28]);
  await expectError(await search(env, "", READ), 401, "read_key_required");
  await expectError(await search(env, "?limit=0"), 400, "invalid_limit");
  await expectError(await search(env, "?since=yesterday"), 400, "invalid_since");
  await expectError(await search(env, "?log=other"), 400, "invalid_log");
});

test("lines outside the window are skipped, and a malformed upload is refused", async () => {
  const { env } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const old = { ...JOURNAL, id: 1, at: ago(8 * 24 * HOUR_MS) };
  const ahead = { ...JOURNAL, id: 2, at: new Date(Date.now() + 2 * 24 * HOUR_MS).toISOString() };
  const response = await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [old, ahead, JOURNAL] } }), env);
  assert.deepEqual(await response.json(), { stored: 1, repeated: 0, skipped: 2 });
  for (const lines of [[], [{ ...JOURNAL, extra: 1 }], [{ ...ROW, copies: undefined }], [{ ...JOURNAL, id: 0 }], [{ ...REFRESH, direction: "sideways" }]]) {
    await expectError(await worker.fetch(await uploadRequest(env, key, 2, { token: paired, upload: { ...UPLOAD, lines } }), env), 400, "invalid_upload", JSON.stringify(lines));
  }
  assert.equal(validUpload({ ...UPLOAD, install: "not-a-uuid" }), undefined);
});

test("an Influx Preview install is named as one", async () => {
  const { env } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env, PREVIEW);
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: paired }), env)).status, 200);
  assert.equal((await found(env)).installs[INSTALL].app, "preview");
});

test("an install past its day's bytes is refused, keeping what came before", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const storage = diagnostics.storage("diagnostics");
  await storage.put(`bytes:${new Date().toISOString().slice(0, 10)}:${INSTALL}`, DAILY_BYTES_PER_INSTALL - 300);
  const response = await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [JOURNAL, ROW] } }), env);
  assert.equal(response.status, 429);
  assert.deepEqual((await found(env)).lines.map((line) => line.log), ["journal"]);
});

test("a new install ID gets no new allowance once the day's total is spent", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const storage = diagnostics.storage("diagnostics");
  // This install has sent nothing today, but all installs together are full.
  await storage.put(`bytes:${new Date().toISOString().slice(0, 10)}:all`, DAILY_BYTES_TOTAL - 300);
  const response = await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [JOURNAL, ROW] } }), env);
  assert.equal(response.status, 429);
  assert.deepEqual((await found(env)).lines.map((line) => line.log), ["journal"]);
});

test("the day's bytes count each character as stored, not as one unit", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const storage = diagnostics.storage("diagnostics");
  // 1,000 CJK characters: 1,000 UTF-16 units, 3,000 bytes.
  const wide = { ...JOURNAL, id: 4, message: "界".repeat(1_000) };
  await storage.put(`bytes:${new Date().toISOString().slice(0, 10)}:${INSTALL}`, DAILY_BYTES_PER_INSTALL - 2_000);
  const response = await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [wide] } }), env);
  assert.equal(response.status, 429);
  assert.equal((await found(env)).lines.length, 0);
});

test("the alarm removes lines past 7 days, and keeps fresh lines", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const fresh = { ...ROW, id: 1 };
  const stale = { ...ROW, id: 2, at: ago(6 * 24 * HOUR_MS + 23 * HOUR_MS) };
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [fresh, stale] } }), env)).status, 200);
  const storage = diagnostics.storage("diagnostics");
  assert.notEqual(storage.alarm.at, null);
  // Two hours on, the older line is past 7 days.
  const realNow = Date.now;
  Date.now = () => realNow() + 2 * HOUR_MS;
  try {
    await diagnostics.fireAlarm("diagnostics");
    const keys = [...storage.map.keys()];
    assert.equal(keys.filter((name) => name.startsWith("batch:")).length, 1);
    assert.equal(keys.filter((name) => name.startsWith("term:")).length, 0);
    assert.deepEqual((await found(env)).lines.map((line) => line.id), [1]);
    assert.deepEqual((await found(env, `?q=${encodeURIComponent(ADDRESS)}`)).lines.map((line) => line.id), [1]);
    assert.notEqual(storage.alarm.at, null);
  } finally {
    Date.now = realNow;
  }
});

test("an install whose lines are gone is still removed once it has been idle 7 days", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  // Sent late, as a line logged just before a 2-day gap is.
  const late = { ...ROW, id: 1, at: ago(6 * 24 * HOUR_MS + 23 * HOUR_MS) };
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [late] } }), env)).status, 200);
  const storage = diagnostics.storage("diagnostics");
  const realNow = Date.now;
  try {
    Date.now = () => realNow() + 2 * HOUR_MS;
    await diagnostics.fireAlarm("diagnostics");
    const kept = [...storage.map.keys()];
    assert.equal(kept.filter((name) => name.startsWith("batch:")).length, 0);
    assert.ok(kept.includes(`install:${INSTALL}`));
    // The install record still needs an alarm to go.
    assert.notEqual(storage.alarm.at, null);
    Date.now = () => realNow() + 8 * 24 * HOUR_MS;
    await diagnostics.fireAlarm("diagnostics");
  } finally {
    Date.now = realNow;
  }
  // Only the pairing token is left, and no alarm comes for it.
  assert.deepEqual([...storage.map.keys()], ["pairing"]);
  assert.equal(storage.alarm.at, null);
});

test("uploads pack lines into bounded hourly batches with no per-term index writes", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const storage = diagnostics.storage("diagnostics");
  const baseHour = Math.floor((Date.now() - 2 * HOUR_MS) / HOUR_MS) * HOUR_MS;
  const lines: Line[] = Array.from({ length: 120 }, (_, index) => ({
    ...ROW,
    id: index + 1,
    mergeKey: `urn:uuid:${index}`,
    at: new Date(baseHour + index * 1_000).toISOString(),
  }));
  storage.writes.length = 0;
  const first = await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines } }), env);
  assert.equal(first.status, 200);
  assert.deepEqual(await first.json(), { stored: 120, repeated: 0, skipped: 0 });
  const batchKeys = [...storage.map.keys()].filter((name) => name.startsWith("batch:"));
  assert.ok(batchKeys.length >= 1 && batchKeys.length <= 3, `expected 1-3 batches, got ${batchKeys.length}`);
  assert.equal([...storage.map.keys()].filter((name) => name.startsWith("term:") || name.startsWith("line:")).length, 0);
  // All 120 row lines (which previously wrote ~700 keys) take only a handful of KV writes.
  assert.ok(storage.writes.length <= 10, `expected <= 10 writes, got ${storage.writes.length}`);

  // Retrying the exact same upload writes no new batch keys and counts every line repeated.
  storage.writes.length = 0;
  const retry = await worker.fetch(await uploadRequest(env, key, 2, { token: paired, upload: { ...UPLOAD, lines } }), env);
  assert.equal(retry.status, 200);
  assert.deepEqual(await retry.json(), { stored: 0, repeated: 120, skipped: 0 });
  assert.equal(storage.writes.filter(([name]) => name.startsWith("batch:")).length, 0);
  assert.equal((await found(env, "?q=urn:uuid:119")).lines[0].id, 120);
});

test("batches split at MAX_BATCH_BYTES and stay searchable across chunks and installs", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const otherInstall = "7B1E1F0A-2C3D-4E5F-8091-A2B3C4D5E6F7";
  const baseHour = Math.floor((Date.now() - 2 * HOUR_MS) / HOUR_MS) * HOUR_MS;
  // ~3,000 bytes per line x 90 lines > MAX_BATCH_BYTES, forcing multiple chunks inside one hour.
  const largeLines: Line[] = Array.from({ length: 90 }, (_, index) => ({
    ...JOURNAL,
    id: index + 1,
    at: new Date(baseHour + index * 2_000).toISOString(),
    message: `line-${index}-` + "x".repeat(3_000),
  }));
  const otherLines: Line[] = [
    { ...JOURNAL, id: 1, at: new Date(baseHour + 88 * 2_000 + 1_000).toISOString(), message: "interleaved-newest" },
    { ...JOURNAL, id: 2, at: new Date(baseHour + 87 * 2_000 + 1_000).toISOString(), message: "interleaved-second" },
  ];
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: largeLines } }), env)).status, 200);
  assert.equal((await worker.fetch(await uploadRequest(env, key, 2, { token: paired, upload: { ...UPLOAD, install: otherInstall, lines: otherLines } }), env)).status, 200);

  const storage = diagnostics.storage("diagnostics");
  const installBatches = [...storage.map.keys()].filter((name) => name.startsWith("batch:") && name.includes(INSTALL));
  assert.ok(installBatches.length >= 2, `expected >= 2 chunks for > ${MAX_BATCH_BYTES} bytes, got ${installBatches.length}`);

  // Newest-first ordering interleaves both installs accurately even when limited.
  const top = await found(env, "?limit=4");
  assert.deepEqual(
    top.lines.map((line) => [line.install, line.id]),
    [
      [INSTALL, 90],
      [otherInstall, 1],
      [INSTALL, 89],
      [otherInstall, 2],
    ],
  );
  assert.equal((await found(env, `?install=${otherInstall}`)).lines.length, 2);
});

test("the alarm trims a batch straddling the 7-day cutoff inside the same hour", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const hourStart = Math.floor((Date.now() - 7 * 24 * HOUR_MS + 30 * 60 * 1000) / HOUR_MS) * HOUR_MS;
  const expiring = { ...JOURNAL, id: 1, at: new Date(hourStart + 5 * 60 * 1000).toISOString() };
  const surviving = { ...JOURNAL, id: 2, at: new Date(hourStart + 55 * 60 * 1000).toISOString() };
  assert.equal((await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [expiring, surviving] } }), env)).status, 200);

  const storage = diagnostics.storage("diagnostics");
  assert.equal([...storage.map.keys()].filter((name) => name.startsWith("batch:")).length, 1);

  const realNow = Date.now;
  // Cutoff sits at hourStart + 30m: expiring is past 7 days, surviving is not.
  Date.now = () => hourStart + 30 * 60 * 1000 + 7 * 24 * HOUR_MS;
  try {
    await diagnostics.fireAlarm("diagnostics");
    const result = await found(env, `?since=${encodeURIComponent(new Date(hourStart).toISOString())}`);
    assert.deepEqual(result.lines.map((line) => line.id), [2]);
  } finally {
    Date.now = realNow;
  }
});

test("legacy line and term keys stay searchable, deduplicated, and expire under the daily delete cap", async () => {
  const { env, diagnostics } = await attestEnv();
  const paired = await token(env);
  const key = await registered(env);
  const storage = diagnostics.storage("diagnostics");

  // Seed legacy per-line and per-term keys as written before batching.
  const legacyFreshAt = Date.now() - 90 * 60 * 1000;
  const legacyFresh: Line & { install: string; receivedAt: string } = {
    ...ROW,
    id: 41,
    mergeKey: "urn:uuid:legacy-fresh",
    at: new Date(legacyFreshAt).toISOString(),
    install: INSTALL,
    receivedAt: new Date(legacyFreshAt).toISOString(),
  };
  const legacyFreshKey = `line:${String(legacyFreshAt).padStart(14, "0")}:${INSTALL}:row:${String(41).padStart(12, "0")}`;
  await storage.put(legacyFreshKey, legacyFresh);
  for (const term of termsOf(legacyFresh)) {
    await storage.put(`term:${encodeURIComponent(term)}:${String(legacyFreshAt).padStart(14, "0")}:${INSTALL}:row:${String(41).padStart(12, "0")}`, legacyFreshKey);
  }

  // Two expired legacy lines, with today's delete counter near the daily limit.
  const oldAt = Date.now() - 8 * 24 * HOUR_MS;
  const oldKeys: string[] = [];
  for (const id of [1, 2]) {
    const expired: Line & { install: string; receivedAt: string } = {
      ...ROW,
      id,
      mergeKey: `urn:uuid:legacy-old-${id}`,
      at: new Date(oldAt + id * 1_000).toISOString(),
      install: INSTALL,
      receivedAt: new Date(oldAt + id * 1_000).toISOString(),
    };
    const lKey = `line:${String(oldAt + id * 1_000).padStart(14, "0")}:${INSTALL}:row:${String(id).padStart(12, "0")}`;
    oldKeys.push(lKey);
    await storage.put(lKey, expired);
    for (const term of termsOf(expired)) {
      await storage.put(`term:${encodeURIComponent(term)}:${String(oldAt + id * 1_000).padStart(14, "0")}:${INSTALL}:row:${String(id).padStart(12, "0")}`, lKey);
    }
  }

  // Upload a newer batched line plus a duplicate of the legacy line.
  const newerRow: Line = { ...ROW, id: 42, mergeKey: "urn:uuid:batched-new", at: ago(30 * 60 * 1000) };
  const duplicateLegacy: Line = { ...ROW, id: 41, mergeKey: "urn:uuid:legacy-fresh", at: new Date(legacyFreshAt).toISOString() };
  const up = await worker.fetch(await uploadRequest(env, key, 1, { token: paired, upload: { ...UPLOAD, lines: [duplicateLegacy, newerRow] } }), env);
  assert.equal(up.status, 200);
  assert.deepEqual(await up.json(), { stored: 1, repeated: 1, skipped: 0 });

  // Search returns both batched and legacy lines newest-first, by term too.
  assert.deepEqual((await found(env)).lines.map((line) => line.id), [42, 41]);
  assert.deepEqual((await found(env, `?q=${encodeURIComponent(ADDRESS)}`)).lines.map((line) => line.id), [42, 41]);

  // Leave room for only one expired legacy line in today's delete cap.
  const today = new Date().toISOString().slice(0, 10);
  const perLineKeys = 1 + termsOf(ROW).length;
  await storage.put(`legacy_del:${today}`, LEGACY_DELETE_DAILY_LIMIT - perLineKeys);
  await diagnostics.fireAlarm("diagnostics");
  assert.equal(oldKeys.filter((name) => storage.map.has(name)).length, 1, "second expired legacy line waits for the next UTC day");
  assert.ok(storage.alarm.at !== null && storage.alarm.at > Date.now() + 60_000, "next alarm waits for next UTC day");

  // Next UTC day finishes deleting the second expired legacy line and cleans up yesterday's counter.
  const realNow = Date.now;
  Date.now = () => realNow() + 25 * HOUR_MS;
  try {
    await diagnostics.fireAlarm("diagnostics");
  } finally {
    Date.now = realNow;
  }
  assert.equal(oldKeys.filter((name) => storage.map.has(name)).length, 0);
  assert.equal(storage.map.has(`legacy_del:${today}`), false);
});

// Pairing by claim: an install names its iCloud account, and the key
// holder approves that account instead of anyone pasting a token.

const ACCOUNT = "a".repeat(64);
const OTHER_ACCOUNT = "b".repeat(64);
const CLAIMANT = { install: INSTALL, platform: "ios", build: "2611282051", os: "27.1", device: "iPhone16,2" };

/** A claim as the app sends one, attested by `key` unless it is nil. */
async function claimRequest(env: Env, key: Key | undefined, counter: number, body: Record<string, unknown> = {}): Promise<Request> {
  const bytes = enc.encode(JSON.stringify({ challenge: await newChallenge(env), account: ACCOUNT, claimant: CLAIMANT, ...body }));
  const headers: Record<string, string> = { "Content-Type": "application/json", "CF-Connecting-IP": "203.0.113.7" };
  if (key) {
    headers["X-Influx-Key"] = key.keyId;
    headers["X-Influx-Assertion"] = b64(await makeAssertion(key.leaf, bytes, counter, key.appId));
  }
  return new Request(`${ORIGIN}/diagnostics/claim`, { method: "POST", headers, body: bytes });
}

async function approved(env: Env, account: string, headers = DIAGNOSTICS_READ): Promise<Response> {
  return worker.fetch(new Request(`${ORIGIN}/diagnostics/approve`, { method: "POST", body: JSON.stringify({ account }), ...headers }), env);
}

type Waiting = { approved: string | null; waiting: (typeof CLAIMANT & { account: string; app: string; lastSeen: string })[] };

async function waiting(env: Env, headers = DIAGNOSTICS_READ): Promise<Response> {
  return worker.fetch(new Request(`${ORIGIN}/diagnostics/requests`, headers), env);
}

test("an install of an account nobody approved waits, and only the key holder sees it", async () => {
  const { env } = await attestEnv();
  const key = await registered(env);
  const answer = await worker.fetch(await claimRequest(env, key, 1), env);
  assert.equal(answer.status, 202);
  assert.deepEqual(await answer.json(), { status: "waiting" });
  await expectError(await waiting(env, READ), 401, "read_key_required");
  const listed = (await (await waiting(env)).json()) as Waiting;
  assert.equal(listed.approved, null);
  assert.equal(listed.waiting.length, 1);
  assert.equal(listed.waiting[0].account, ACCOUNT);
  assert.equal(listed.waiting[0].device, "iPhone16,2");
  assert.equal(listed.waiting[0].app, "influx");

  // An install that stops asking is dropped after 7 days, though no other asks.
  const realNow = Date.now;
  Date.now = () => realNow() + 8 * 24 * HOUR_MS;
  try {
    const later = (await (await waiting(env)).json()) as Waiting;
    assert.equal(later.waiting.length, 0);
  } finally {
    Date.now = realNow;
  }
  assert.equal(((await (await waiting(env)).json()) as Waiting).waiting.length, 0);
});

test("approving an account gives its installs a token that uploads, and leaves other accounts waiting", async () => {
  const { env } = await attestEnv();
  const key = await registered(env);
  await expectError(await approved(env, ACCOUNT, READ), 401, "read_key_required");
  await expectError(await approved(env, "not an account"), 400, "invalid_account");
  const answer = await approved(env, ACCOUNT);
  assert.equal(answer.status, 200);
  // The token goes only to the account's own installs.
  assert.deepEqual(await answer.json(), { approved: ACCOUNT });
  const claimed = await worker.fetch(await claimRequest(env, key, 1), env);
  assert.equal(claimed.status, 200);
  const { token } = (await claimed.json()) as { token: string };
  assert.match(token, /^dg_[A-Za-z0-9_-]{43}$/);
  assert.equal((await worker.fetch(await uploadRequest(env, key, 2, { token }), env)).status, 200);
  // A second install of the same account gets the same token.
  const again = await worker.fetch(await claimRequest(env, key, 3, { claimant: { ...CLAIMANT, install: "7B1E1F0A-2C3D-4E5F-8091-A2B3C4D5E6F7", platform: "mac", device: "Mac15,12" } }), env);
  assert.deepEqual(await again.json(), { token });
  assert.equal((await worker.fetch(await claimRequest(env, key, 4, { account: OTHER_ACCOUNT }), env)).status, 202);
  const listed = (await (await waiting(env)).json()) as Waiting;
  assert.equal(listed.approved, ACCOUNT);
  assert.deepEqual(listed.waiting.map((each) => each.account), [OTHER_ACCOUNT]);
});

test("a token made by hand withdraws the approved account's claim", async () => {
  const { env } = await attestEnv();
  const key = await registered(env);
  await approved(env, ACCOUNT);
  const first = ((await (await worker.fetch(await claimRequest(env, key, 1), env)).json()) as { token: string }).token;
  const made = await token(env);
  assert.notEqual(made, first);
  assert.equal((await worker.fetch(await claimRequest(env, key, 2), env)).status, 202);
  await expectError(await worker.fetch(await uploadRequest(env, key, 3, { token: first }), env), 403, "not_paired");
});

test("a claim must be attested and well formed, and nothing is claimed while diagnostics are off", async () => {
  const { env } = await attestEnv();
  const key = await registered(env);
  await approved(env, ACCOUNT);
  await expectError(await worker.fetch(await claimRequest(env, undefined, 1), env), 401, "attestation_required");
  await expectError(await worker.fetch(await claimRequest(env, key, 1, { account: "A".repeat(64) }), env), 400, "invalid_claim");
  await expectError(await worker.fetch(await claimRequest(env, key, 1, { claimant: { ...CLAIMANT, install: "someone" } }), env), 400, "invalid_claim");
  const off = { ...env, DIAGNOSTICS_READ_KEY: "off" };
  await expectError(await worker.fetch(await claimRequest(off, key, 1), off), 503, "not_configured");
  assert.equal((await worker.fetch(await claimRequest(env, key, 1), env)).status, 200);
});
