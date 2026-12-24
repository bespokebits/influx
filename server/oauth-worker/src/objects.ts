// The Worker's Durable Objects, all SQLite-backed so they run on the Free
// plan. They keep a count from skipping, a challenge single-use and a key's
// counter rising.
//
// An object does not run its requests one at a time: another request can
// start at any await that isn't a storage call, such as reading a request's
// body. So each request reads its body first, and then does its
// read-compare-write as one step inside `blockConcurrencyWhile`, which lets
// no other request in until the step is done. That is chosen over
// `storage.transaction` because it holds the whole step, the clock reads and
// comparisons included, not just the storage calls, and the steps are a few
// storage calls long, so the hold is short.

import { DAILY_BYTES_PER_INSTALL, DAILY_BYTES_TOTAL, DIAGNOSTICS_RETENTION_MS, MAX_FUTURE_MS, MAX_WAITING, termsOf, type Claimant, type Line, type Upload } from "./diagnostics.ts";
import { json } from "./http.ts";

export interface Storage {
  get<T>(key: string): Promise<T | undefined>;
  put(key: string, value: unknown): Promise<void>;
  /** Up to 128 keys at once, all written or none. */
  put(entries: Record<string, unknown>): Promise<void>;
  delete(key: string | string[]): Promise<unknown>;
  /**
   * In key order, or the reverse; `start` is inclusive, `end` exclusive, and
   * `limit` the most entries, as in a Durable Object.
   */
  list<T>(options?: { start?: string; end?: string; limit?: number; reverse?: boolean }): Promise<Map<string, T>>;
  /** The time the object's alarm is set for, in ms since 1970, or null. */
  getAlarm(): Promise<number | null>;
  /** Sets the object's one alarm, replacing any other; `alarm()` runs then. */
  setAlarm(time: number): Promise<void>;
}

export interface State {
  storage: Storage;
  /** Runs `callback` with no other request let in until it is done. */
  blockConcurrencyWhile<T>(callback: () => Promise<T>): Promise<T>;
}

/** A Durable Object namespace binding, as far as the Worker uses it. */
export interface Namespace {
  idFromName(name: string): unknown;
  get(id: unknown): { fetch(request: Request): Promise<Response> };
}

/** Whether a signed assertion came from an attested caller. */
export type Kind = "attested" | "unattested";

const empty = (status: number) => new Response(null, { status });

/** The most keys a Durable Object's storage deletes in one call. */
export const DELETE_BATCH = 128;

/**
 * Deletes `keys` a batch at a time. One call with more than `DELETE_BATCH`
 * keys throws, and a throw inside `blockConcurrencyWhile` resets the object,
 * so every clean-up here goes through this.
 */
async function deleteAll(storage: Storage, keys: string[]): Promise<void> {
  for (let start = 0; start < keys.length; start += DELETE_BATCH) await storage.delete(keys.slice(start, start + DELETE_BATCH));
}

/** A request's JSON body, read before any state is touched; nothing if it isn't JSON. */
async function body<T>(request: Request): Promise<T | undefined> {
  try {
    return (await request.json()) as T;
  } catch {
    return undefined;
  }
}

/** The longest event name `DailyCount` keeps; longer ones are cut. */
const EVENT_NAME_LENGTH = 80;

/**
 * The day's assertion count, one object for the whole Worker. Keys are UTC
 * dates, with the attested and unattested counts beside each, and the day's
 * attestation events: challenges issued, registrations, and each refusal by
 * the check that failed. Event names are fixed strings from the Worker,
 * never anything a caller sent.
 */
export class DailyCount {
  private readonly state: State;

  constructor(state: State, _env?: unknown) {
    this.state = state;
  }

  /**
   * GET reads today's counts; POST takes one, up to `?limit=`, of `?kind=`;
   * POST `?event=` counts one event and nothing else.
   */
  async fetch(request: Request): Promise<Response> {
    const params = new URL(request.url).searchParams;
    const limit = Number.parseInt(params.get("limit") ?? "", 10);
    const kind = params.get("kind");
    const event = params.get("event");
    const storage = this.state.storage;
    return this.state.blockConcurrencyWhile(async () => {
      const today = new Date().toISOString().slice(0, 10);
      const count = (await storage.get<number>(today)) ?? 0;
      const eventPrefix = `${today} event `;
      if (request.method === "GET") {
        const attested = (await storage.get<number>(`${today} attested`)) ?? 0;
        const unattested = (await storage.get<number>(`${today} unattested`)) ?? 0;
        const events = Object.fromEntries(
          [...(await storage.list<number>()).entries()].filter(([key]) => key.startsWith(eventPrefix)).map(([key, value]) => [key.slice(eventPrefix.length), value]),
        );
        return json(200, { day: today, count, attested, unattested, events });
      }
      // A new day: forget the old ones. Forgetting is housekeeping, so a
      // failure there is left for the next count and never stops this one.
      const forgetOldDays = async () => {
        try {
          const old = [...(await storage.list<number>()).keys()].filter((key) => !key.startsWith(today));
          await deleteAll(storage, old);
        } catch {
          // The old days stay until a later count forgets them.
        }
      };
      if (event) {
        const key = `${eventPrefix}${event.slice(0, EVENT_NAME_LENGTH)}`;
        const seen = await storage.get<number>(key);
        if (seen === undefined) await forgetOldDays();
        await storage.put(key, (seen ?? 0) + 1);
        return empty(204);
      }
      if (!(limit > 0) || count >= limit) return empty(429);
      if (count === 0) await forgetOldDays();
      await storage.put(today, count + 1);
      if (kind === "attested" || kind === "unattested") {
        const key = `${today} ${kind}`;
        await storage.put(key, ((await storage.get<number>(key)) ?? 0) + 1);
      }
      return empty(204);
    });
  }
}

/** How long a challenge is good for. */
export const CHALLENGE_LIFETIME_MS = 5 * 60 * 1000;

/**
 * Outstanding challenges, for registrations and attested assertion
 * requests alike, one object for the whole Worker. Each is stored under its
 * own value with its expiry, and a consume removes it whether or not it was
 * still good.
 */
export class Challenges {
  private readonly state: State;
  private lastSweep = 0;

  constructor(state: State, _env?: unknown) {
    this.state = state;
  }

  /** POST `/issue?c=` stores one; POST `/consume?c=` takes it: 204 if good, 404 if not. */
  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const challenge = url.searchParams.get("c");
    if (request.method !== "POST" || !challenge) return empty(400);
    const storage = this.state.storage;
    if (url.pathname === "/issue") {
      return this.state.blockConcurrencyWhile(async () => {
        const now = Date.now();
        // Stored first: the sweep is housekeeping and must not cost a challenge.
        await storage.put(challenge, now + CHALLENGE_LIFETIME_MS);
        await this.sweep(now);
        return empty(204);
      });
    }
    if (url.pathname === "/consume") {
      // The read and the delete are one step, so two requests can't both
      // find the challenge before either removes it.
      return this.state.blockConcurrencyWhile(async () => {
        const expires = await storage.get<number>(challenge);
        if (expires === undefined) return empty(404);
        await storage.delete(challenge);
        return empty(Date.now() <= expires ? 204 : 404);
      });
    }
    return empty(404);
  }

  /**
   * At most once a minute, drops challenges nobody used, however many there
   * are. Called inside a step; it never throws, so a failed sweep is tried
   * again a minute later and refuses nobody a challenge.
   */
  private async sweep(now: number): Promise<void> {
    if (now - this.lastSweep < 60_000) return;
    this.lastSweep = now;
    try {
      const expired = [...(await this.state.storage.list<number>()).entries()].filter(([, expires]) => expires < now).map(([key]) => key);
      await deleteAll(this.state.storage, expired);
    } catch {
      // Expired challenges are refused when consumed whether or not they are swept.
    }
  }
}

/**
 * The registration checks a key passed, raised when they tighten. 1: the
 * Mac's policy check follows the OS its certificate names. Once attestation
 * is required, a key registered under older checks must register again.
 */
export const REGISTRATION_CHECKS = 1;

/** How often a key without a fraud metric may ask Apple again. */
export const METRIC_RETRY_MS = 24 * 60 * 60 * 1000;

/** A key unused this long is forgotten; its install registers again. */
export const KEY_IDLE_LIMIT_MS = 90 * 24 * 60 * 60 * 1000;

/**
 * The most requests one key may sign in a UTC day, assertions and reports
 * together. An install asks once per sign-in step and token refresh, a few
 * dozen a day with several accounts, so no real install comes near it. It
 * keeps one key under script control from spending the day's signatures
 * for everyone (ADR 0033).
 */
export const KEY_DAILY_LIMIT = 300;

export interface KeyRecord {
  /** The 65-byte uncompressed P-256 point, base64. */
  publicKey: string;
  /** The last assertion counter accepted; 0 when registered. */
  counter: number;
  platform: "ios" | "mac";
  /** The bundle ID it attested for. */
  appId: string;
  /** The team ID its App ID was checked with, so its assertions are too. */
  teamId: string;
  /** For the record: the launch category (2 TestFlight, 3 development, 4 App Store, 6 Developer ID) last attested. */
  category: number;
  /** For the record: the app's bundle version last attested, when it had one. */
  bundleVersion?: string;
  /** The key's certificate from its attestation, base64 DER: public, and what its receipts name. */
  credCert?: string;
  /**
   * The key's newest App Attest receipt, base64: the attestation's, or the
   * one Apple returned with the fraud metric, which a later check exchanges.
   */
  receipt: string;
  /** Apple's fraud metric: keys the device attested for Influx in 30 days. */
  riskMetric?: number;
  /** When the Worker last asked Apple for the metric. */
  metricCheckedAt?: number;
  /** The environment the key attested in, which its receipts belong to. */
  environment?: "production" | "development";
  /** The OS family its certificate names ("macosx"), when it names one. */
  os?: string;
  /** The REGISTRATION_CHECKS it passed; none before they were counted. */
  checks?: number;
  /** The UTC day of its last accepted request, and how many it has had that day. */
  day?: string;
  used?: number;
  registeredAt: number;
  lastUsed: number;
}

/**
 * One attested key, in an object named by its key ID. Each request's
 * read-compare-write is one step, so the counter only ever rises and each
 * value is accepted once.
 */
export class AttestedKey {
  private readonly state: State;

  constructor(state: State, _env?: unknown) {
    this.state = state;
  }

  /**
   * GET reads the key (404 if unknown or idle too long). PUT registers it,
   * keeping the counter of one already registered. POST `/advance` with
   * `{"counter", "category", "bundleVersion"}` accepts a higher counter
   * (204), noting the launch context with it, or refuses (409), or says the
   * key has had its day's allowance (429), which leaves the counter alone. POST
   * `/metric-claim` claims the day's fraud-metric check for a key without a
   * metric (204), or says one isn't due (409), in one step, so concurrent
   * requests ask Apple once. POST `/metric` with `{"metricCheckedAt",
   * "receipt"?, "riskMetric"?}` records a check's result (204). Neither
   * touches the counter.
   */
  async fetch(request: Request): Promise<Response> {
    const path = new URL(request.url).pathname;
    const advancing = request.method === "POST" && path === "/advance";
    const metric = request.method === "POST" && path === "/metric";
    const claim = request.method === "POST" && path === "/metric-claim";
    if (request.method !== "GET" && request.method !== "PUT" && !advancing && !metric && !claim) return empty(400);
    // The body first: reading it is an await that would let another request in.
    const sent = request.method === "GET" ? {} : await body<Partial<KeyRecord>>(request);
    if (!sent) return empty(400);

    return this.state.blockConcurrencyWhile(async () => {
      const now = Date.now();
      const record = await this.current(now);
      if (request.method === "GET") return record ? json(200, record) : empty(404);
      if (request.method === "PUT") {
        if (record) {
          // Registering again (a retry after a lost answer) must not reset
          // the counter, or old assertions would count again.
          return empty(record.publicKey === sent.publicKey ? 200 : 409);
        }
        await this.state.storage.put("key", { ...sent, counter: 0, registeredAt: now, lastUsed: now });
        await this.forgetWhenIdle(now);
        return empty(201);
      }
      if (!record) return empty(404);
      if (claim) {
        const due = record.riskMetric === undefined && (record.metricCheckedAt === undefined || now - record.metricCheckedAt >= METRIC_RETRY_MS);
        if (!due) return empty(409);
        await this.state.storage.put("key", { ...record, metricCheckedAt: now });
        return empty(204);
      }
      if (metric) {
        const { metricCheckedAt, receipt, riskMetric } = sent;
        if (typeof metricCheckedAt !== "number") return empty(400);
        if (receipt !== undefined && typeof receipt !== "string") return empty(400);
        if (riskMetric !== undefined && (typeof riskMetric !== "number" || !Number.isSafeInteger(riskMetric))) return empty(400);
        await this.state.storage.put("key", {
          ...record,
          metricCheckedAt,
          ...(receipt ? { receipt } : {}),
          ...(riskMetric === undefined ? {} : { riskMetric }),
        });
        return empty(204);
      }
      const { counter, category, bundleVersion } = sent;
      if (typeof counter !== "number" || !Number.isSafeInteger(counter) || counter <= record.counter) return empty(409);
      const today = utcDay(now);
      const used = record.day === today ? (record.used ?? 0) : 0;
      if (used >= KEY_DAILY_LIMIT) return empty(429);
      await this.state.storage.put("key", {
        ...record,
        counter,
        category: category ?? record.category,
        bundleVersion: bundleVersion ?? record.bundleVersion,
        lastUsed: now,
        day: today,
        used: used + 1,
      });
      await this.forgetWhenIdle(now);
      return empty(204);
    });
  }

  /**
   * The alarm set at a key's last use: forgets the key once it has been idle
   * too long, so the record goes even when nothing asks for it again.
   */
  async alarm(): Promise<void> {
    await this.state.blockConcurrencyWhile(async () => {
      const record = await this.current(Date.now());
      if (record) await this.forgetWhenIdle(record.lastUsed);
    });
  }

  /** Sets the alarm for when a key last used at `lastUsed` has been idle too long. Called inside a step. */
  private async forgetWhenIdle(lastUsed: number): Promise<void> {
    await this.state.storage.setAlarm(lastUsed + KEY_IDLE_LIMIT_MS + 60_000);
  }

  /** The stored key, after forgetting it if it has been idle too long. Called inside a step. */
  private async current(now: number): Promise<KeyRecord | undefined> {
    const record = await this.state.storage.get<KeyRecord>("key");
    if (record && now - record.lastUsed > KEY_IDLE_LIMIT_MS) {
      await this.state.storage.delete("key");
      return undefined;
    }
    return record;
  }
}

/** The most field performance reports kept for one UTC day (ADR 0034). */
export const PERF_DAILY_LIMIT = 200;
/** How many UTC days of reports are kept, today included. */
export const PERF_RETENTION_DAYS = 90;
const DAY_MS = 24 * 60 * 60 * 1000;

/** The UTC date `days` before `now`, as `YYYY-MM-DD`. */
function utcDay(now: number, days = 0): string {
  return new Date(now - days * DAY_MS).toISOString().slice(0, 10);
}

/** A minute into the next UTC day after `now`, in ms since 1970. */
function nextDayStart(now: number): number {
  return (Math.floor(now / DAY_MS) + 1) * DAY_MS + 60_000;
}

/** A day's stored reports, oldest first. */
type StoredDay = Record<string, unknown>[];

/**
 * Field performance reports (ADR 0034), one object for the Worker, one
 * record per UTC day under its date: the day's reports, in the order they
 * came, each with the time it came. The route checks a report before it
 * gets here. At most 200 a day, which keeps a day's record well under a
 * stored value's limit. The days before the last 90 go when a new day's
 * first report arrives, and also at an alarm early each UTC day while any
 * report is kept, so they go on time even when reports stop coming.
 *
 * Each report carries a random ID the app made for it. An app whose answer
 * was lost sends it again, so each one taken is noted under `seen:<ID>`
 * with its day, and a report seen already is answered as stored without
 * being kept twice.
 */
export class PerfReports {
  private readonly state: State;

  constructor(state: State, _env?: unknown) {
    this.state = state;
  }

  /**
   * POST `/add` with a report stores it (204), or refuses it once today has
   * its 200 (429); one seen already is 204 and stored once. GET `/?days=N`
   * reads the last N days' reports, newest first, and changes nothing.
   */
  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const storage = this.state.storage;
    if (request.method === "GET") {
      const days = Number.parseInt(url.searchParams.get("days") ?? "", 10);
      if (!(days >= 1 && days <= PERF_RETENTION_DAYS)) return empty(400);
      const now = Date.now();
      // Older days not yet removed are never read, nor the `seen:` names,
      // which sort after every date.
      const stored = await storage.list<StoredDay>({ start: utcDay(now, days - 1), end: `${utcDay(now)}~` });
      const reports = [...stored.keys()].sort().reverse().flatMap((day) => [...(stored.get(day) ?? [])].reverse());
      return json(200, { reports });
    }
    if (request.method !== "POST" || url.pathname !== "/add") return empty(400);
    // The body first: reading it is an await that would let another request in.
    const report = await body<Record<string, unknown>>(request);
    if (!report) return empty(400);
    const name = `seen:${report.id}`;
    return this.state.blockConcurrencyWhile(async () => {
      const now = Date.now();
      const today = utcDay(now);
      if ((await storage.get<string>(name)) !== undefined) return empty(204);
      const reports = (await storage.get<StoredDay>(today)) ?? [];
      if (reports.length >= PERF_DAILY_LIMIT) return empty(429);
      if (reports.length === 0) await this.expire(now);
      // The report and its name in one write, so a failure part way can't
      // keep the report without the name that stops it being kept twice.
      await storage.put({ [today]: [...reports, { ...report, receivedAt: new Date(now).toISOString() }], [name]: today });
      if ((await storage.getAlarm()) === null) await storage.setAlarm(nextDayStart(now));
      return empty(204);
    });
  }

  /** The daily alarm: removes expired days, and comes again tomorrow while
   *  anything is still kept. */
  async alarm(): Promise<void> {
    await this.state.blockConcurrencyWhile(async () => {
      const now = Date.now();
      await this.expire(now);
      if ((await this.state.storage.list()).size > 0) await this.state.storage.setAlarm(nextDayStart(now));
    });
  }

  /** Removes the days before the last 90, and the names of their reports. */
  private async expire(now: number): Promise<void> {
    const storage = this.state.storage;
    const cutoff = utcDay(now, PERF_RETENTION_DAYS - 1);
    const oldDays = [...(await storage.list({ end: cutoff })).keys()];
    const oldNames = [...(await storage.list<string>({ start: "seen:", end: "seen;" })).entries()].filter(([, day]) => day < cutoff).map(([key]) => key);
    await deleteAll(storage, [...oldDays, ...oldNames]);
  }
}

/** A time in ms, as fixed-width digits, so keys sort by it. */
function sortable(ms: number): string {
  return String(Math.max(0, Math.floor(ms))).padStart(14, "0");
}

const HOUR_MS = 60 * 60 * 1000;
const UTF8 = new TextEncoder();

/** Legacy per-line key: by time, install, log and ID. Still read and expired during transition. */
function lineKey(atMs: number, install: string, log: string, id: number): string {
  return `line:${sortable(atMs)}:${install}:${log}:${String(id).padStart(12, "0")}`;
}

/** Legacy per-term index key: still read and expired during transition. */
function termKey(term: string, atMs: number, install: string, log: string, id: number): string {
  return `term:${encodeURIComponent(term)}:${sortable(atMs)}:${install}:${log}:${String(id).padStart(12, "0")}`;
}

/**
 * Where a batch of lines from one install and one UTC hour is kept: keyed by
 * its newest line's time so searches and expiry bound their scans to the
 * matching time window.
 */
function batchKey(maxAtMs: number, install: string, seq: number, id: string): string {
  return `batch:${sortable(maxAtMs)}:${install}:${String(seq).padStart(4, "0")}:${id}`;
}

/** Deduplication identity for one line within an install. */
function lineIdentity(atMs: number, log: string, id: number): string {
  return `${atMs}:${log}:${id}`;
}

/** A stored line: the line as sent, its install, and when the Worker took it. */
type StoredLine = Line & { install: string; receivedAt: string };

/**
 * One stored batch of lines from a single install and a single UTC hour,
 * sorted newest first. Keeping each batch inside one UTC hour bounds
 * `maxAt - minAt < HOUR_MS`, so searches and expiry only scan keys within
 * `[since, until + HOUR_MS)`.
 */
interface StoredBatch {
  install: string;
  minAt: number;
  maxAt: number;
  lines: StoredLine[];
}

/** What the store keeps about an install, as its newest upload said. */
interface InstallRecord {
  app: "influx" | "preview";
  platform: "ios" | "mac";
  build: string;
  os: string;
  device: string;
  lastSeen: string;
}

/** An install waiting for its account to be approved (`request:<account>:<install>`). */
interface WaitingInstall extends Claimant {
  app: "influx" | "preview";
  lastSeen: string;
}

/** Most legacy entries listed in one call while searching or expiring. */
const PAGE = 500;
/** Most batches listed in one call while searching, deduplicating or expiring. */
const BATCH_PAGE = 16;
/** Most pages an alarm expires before it comes back a minute later for the rest. */
const EXPIRE_PAGES = 40;
/** Target byte ceiling per stored batch: keeps KV row counts low and search memory small. */
export const MAX_BATCH_BYTES = 200_000;
/**
 * Maximum legacy `line:` + `term:` keys deleted in one UTC day, so expiring
 * pre-batching data never approaches the SQLite Durable Objects free daily
 * row-write cap (100,000/day).
 */
export const LEGACY_DELETE_DAILY_LIMIT = 20_000;

interface RankedLine {
  atMs: number;
  sortKey: string;
  line: StoredLine;
}

function compareRanked(a: RankedLine, b: RankedLine): number {
  if (b.atMs !== a.atMs) return b.atMs - a.atMs;
  return a.sortKey < b.sortKey ? 1 : a.sortKey > b.sortKey ? -1 : 0;
}

function matchesSearch(line: StoredLine, atMs: number, since: number, until: number, install: string | null, log: string | null, q: string | null): boolean {
  if (atMs < since || atMs > until) return false;
  if (install !== null && line.install !== install) return false;
  if (log !== null && line.log !== log) return false;
  if (q !== null) {
    if (line.log === "journal") return false;
    if (!termsOf(line).includes(q)) return false;
  }
  return true;
}

/**
 * Diagnostics from paired test devices (ADR 0044), one object for the
 * Worker. Lines are packed into bounded hourly batches per install
 * (`batch:<maxAt>:<install>:<seq>:<id>`) rather than one key per line and
 * term, keeping Durable Object SQLite row writes well within the free daily
 * cap; searches filter matching batches in memory. Legacy `line:` and
 * `term:` keys written before batching are still read in searches and
 * expired under a daily delete cap until they age out. The pairing token's
 * hash is kept under `pairing`, the bytes each install stored today under
 * `bytes:<day>:<install>`, and each install's newest details under
 * `install:<ID>`. Lines go once they are older than 7 days, at an alarm
 * early each UTC day while anything is kept.
 */
export class Diagnostics {
  private readonly state: State;

  constructor(state: State, _env?: unknown) {
    this.state = state;
  }

  /**
   * POST `/pair` with `{"hash"}` makes it the pairing token's (204). POST
   * `/check` with `{"hash"}` answers 204 when it is the current token's, 403
   * otherwise. POST `/add` with `{"hash", "app", "upload"}` stores the
   * upload's lines (200, with how many were stored, sent before, or
   * skipped for their time), or refuses a token that isn't current (403) or
   * an install past its day's bytes (429), keeping the lines before the
   * one that passed it. GET `/search` reads lines, newest first.
   */
  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const storage = this.state.storage;
    if (request.method === "GET" && url.pathname === "/search") return this.search(url.searchParams);
    if (request.method === "GET" && url.pathname === "/requests") return this.waiting();
    if (request.method !== "POST") return empty(400);
    if (url.pathname === "/claim") return this.claim(request);
    // The body first: reading it is an await that would let another request in.
    const sent = await body<{ hash?: unknown; app?: unknown; upload?: Upload; account?: unknown; token?: unknown }>(request);
    if (!sent || typeof sent.hash !== "string") return empty(400);
    const hash = sent.hash;
    if (url.pathname === "/pair") {
      // A token made by hand withdraws an approved account's claim, whose
      // token it retires.
      await storage.put("pairing", hash);
      await storage.delete(["approved", "claimable"]);
      return empty(204);
    }
    if (url.pathname === "/approve") {
      if (typeof sent.account !== "string" || typeof sent.token !== "string") return empty(400);
      await storage.put({ pairing: hash, approved: sent.account, claimable: sent.token });
      // The account's installs are answered from now on; the others still wait.
      const keys = [...(await storage.list({ start: `request:${sent.account}:`, end: `request:${sent.account};` })).keys()];
      if (keys.length > 0) await storage.delete(keys);
      return empty(204);
    }
    if (url.pathname === "/check") return empty((await storage.get<string>("pairing")) === hash ? 204 : 403);
    if (url.pathname !== "/add" || !sent.upload || (sent.app !== "influx" && sent.app !== "preview")) return empty(400);
    const { upload } = sent;
    const app = sent.app;
    return this.state.blockConcurrencyWhile(async () => {
      if ((await storage.get<string>("pairing")) !== hash) return empty(403);
      const now = Date.now();
      const nowIso = new Date(now).toISOString();
      const day = nowIso.slice(0, 10);
      const bytesKey = `bytes:${day}:${upload.install}`;
      // "all" is never an install ID, which is an upper-case UUID.
      const totalKey = `bytes:${day}:all`;
      let bytes = (await storage.get<number>(bytesKey)) ?? 0;
      let total = (await storage.get<number>(totalKey)) ?? 0;

      // Find the time window of in-range lines so deduplication only reads
      // overlapping batches for this install.
      let minAt = Infinity;
      let maxAt = -Infinity;
      const wanted = new Set<string>();
      for (const line of upload.lines) {
        const atMs = Date.parse(line.at);
        if (atMs < now - DIAGNOSTICS_RETENTION_MS || atMs > now + MAX_FUTURE_MS) continue;
        if (atMs < minAt) minAt = atMs;
        if (atMs > maxAt) maxAt = atMs;
        wanted.add(lineIdentity(atMs, line.log, line.id));
      }

      const seen = wanted.size > 0 ? await this.existingIdentities(upload.install, minAt, maxAt, wanted) : new Set<string>();
      const counts = { stored: 0, repeated: 0, skipped: 0 };
      const accepted: { atMs: number; size: number; sortKey: string; line: StoredLine }[] = [];
      let full = false;
      for (const line of upload.lines) {
        const atMs = Date.parse(line.at);
        if (atMs < now - DIAGNOSTICS_RETENTION_MS || atMs > now + MAX_FUTURE_MS) {
          counts.skipped += 1;
          continue;
        }
        const identity = lineIdentity(atMs, line.log, line.id);
        if (seen.has(identity)) {
          counts.repeated += 1;
          continue;
        }
        const stored: StoredLine = { ...line, install: upload.install, receivedAt: nowIso };
        // Bytes as stored, not UTF-16 units: a CJK character is three.
        const size = UTF8.encode(JSON.stringify(stored)).byteLength;
        if (bytes + size > DAILY_BYTES_PER_INSTALL || total + size > DAILY_BYTES_TOTAL) {
          full = true;
          break;
        }
        seen.add(identity);
        accepted.push({ atMs, size, sortKey: lineKey(atMs, upload.install, line.log, line.id), line: stored });
        bytes += size;
        total += size;
        counts.stored += 1;
      }

      // Pack accepted lines newest-first into hourly batches capped at
      // MAX_BATCH_BYTES so each batch spans < HOUR_MS and writes one KV row.
      accepted.sort((a, b) => compareRanked(a, b));
      let pending: Record<string, unknown> = {};
      const flush = async () => {
        if (Object.keys(pending).length > 0) await storage.put(pending);
        pending = {};
      };
      const batchId = crypto.randomUUID().slice(0, 8);
      let seq = 0;
      let chunk: StoredLine[] = [];
      let chunkBytes = 0;
      let chunkHour = -1;
      let chunkMaxAt = 0;
      let chunkMinAt = 0;
      const emitChunk = async () => {
        if (chunk.length === 0) return;
        if (Object.keys(pending).length >= 128) await flush();
        pending[batchKey(chunkMaxAt, upload.install, seq++, batchId)] = {
          install: upload.install,
          minAt: chunkMinAt,
          maxAt: chunkMaxAt,
          lines: chunk,
        } satisfies StoredBatch;
        chunk = [];
        chunkBytes = 0;
        chunkHour = -1;
      };
      for (const item of accepted) {
        const hour = Math.floor(item.atMs / HOUR_MS);
        if (chunk.length > 0 && (hour !== chunkHour || chunkBytes + item.size > MAX_BATCH_BYTES)) {
          await emitChunk();
        }
        if (chunk.length === 0) {
          chunkHour = hour;
          chunkMaxAt = item.atMs;
        }
        chunkMinAt = item.atMs;
        chunk.push(item.line);
        chunkBytes += item.size;
      }
      await emitChunk();

      const record: InstallRecord = { app, platform: upload.platform, build: upload.build, os: upload.os, device: upload.device, lastSeen: nowIso };
      const metaCount = counts.stored > 0 ? 3 : 1;
      if (Object.keys(pending).length + metaCount > 128) await flush();
      pending[`install:${upload.install}`] = record;
      if (counts.stored > 0) {
        pending[bytesKey] = bytes;
        pending[totalKey] = total;
      }
      await flush();
      if ((await storage.getAlarm()) === null) await storage.setAlarm(nextDayStart(now));
      return full ? json(429, counts) : json(200, counts);
    });
  }

  /**
   * Which of `wanted` (`atMs:log:id`) are already stored for `install` within
   * `[minAt, maxAt]`, checking both batches and any remaining legacy `line:`
   * keys. Called inside `blockConcurrencyWhile`.
   */
  private async existingIdentities(install: string, minAt: number, maxAt: number, wanted: Set<string>): Promise<Set<string>> {
    const storage = this.state.storage;
    const found = new Set<string>();
    let start = `batch:${sortable(minAt)}`;
    const end = `batch:${sortable(maxAt + HOUR_MS)}`;
    while (found.size < wanted.size) {
      const page = await storage.list<StoredBatch>({ start, end, limit: BATCH_PAGE });
      if (page.size === 0) break;
      let lastKey = "";
      for (const [key, batch] of page) {
        lastKey = key;
        if (batch.install !== install || batch.minAt > maxAt || batch.maxAt < minAt) continue;
        for (const line of batch.lines) {
          const identity = lineIdentity(Date.parse(line.at), line.log, line.id);
          if (wanted.has(identity)) found.add(identity);
        }
        if (found.size === wanted.size) break;
      }
      if (page.size < BATCH_PAGE) break;
      start = `${lastKey}!`;
    }
    if (found.size === wanted.size) return found;

    // Transition check: if any legacy `line:` keys still exist in this window,
    // check the remaining wanted identities against them.
    const legacyRange = await storage.list({ start: `line:${sortable(minAt)}`, end: `line:${sortable(maxAt)}~`, limit: 1 });
    if (legacyRange.size > 0) {
      for (const identity of wanted) {
        if (found.has(identity)) continue;
        const [atStr, log, idStr] = identity.split(":");
        if ((await storage.get(lineKey(Number(atStr), install, log, Number(idStr)))) !== undefined) found.add(identity);
      }
    }
    return found;
  }

  /**
   * A claim `{"account", "app", "claimant"}`: the token (200) when the
   * account is the approved one; otherwise the install is kept as waiting
   * (202), or refused (429) while `MAX_WAITING` others wait. Waiting
   * installs idle 7 days are dropped.
   */
  private async claim(request: Request): Promise<Response> {
    const sent = await body<{ account?: unknown; app?: unknown; claimant?: Claimant }>(request);
    if (!sent || typeof sent.account !== "string" || !sent.claimant || (sent.app !== "influx" && sent.app !== "preview")) return empty(400);
    const { account, app, claimant } = sent;
    return this.state.blockConcurrencyWhile(async () => {
      const storage = this.state.storage;
      const token = await storage.get<string>("claimable");
      if (token !== undefined && (await storage.get<string>("approved")) === account) return json(200, { token });
      const now = Date.now();
      const key = `request:${account}:${claimant.install}`;
      const waiting = await storage.list<WaitingInstall>({ start: "request:", end: "request;" });
      const stale = [...waiting].filter(([, each]) => Date.parse(each.lastSeen) < now - DIAGNOSTICS_RETENTION_MS).map(([name]) => name);
      if (stale.length > 0) await storage.delete(stale);
      if (!waiting.has(key) && waiting.size - stale.length >= MAX_WAITING) return empty(429);
      const record: WaitingInstall = { app, ...claimant, lastSeen: new Date(now).toISOString() };
      await storage.put(key, record);
      return empty(202);
    });
  }

  /** The installs waiting for approval, newest first, and the account approved now. Changes nothing. */
  private async waiting(): Promise<Response> {
    const storage = this.state.storage;
    const waiting = await storage.list<WaitingInstall>({ start: "request:", end: "request;" });
    // Installs quiet for the retention period are gone, here as during a
    // claim, so nothing older is ever listed even if no install asks again.
    const cutoff = Date.now() - DIAGNOSTICS_RETENTION_MS;
    const stale = [...waiting].filter(([, each]) => Date.parse(each.lastSeen) < cutoff).map(([name]) => name);
    for (let i = 0; i < stale.length; i += 128) await storage.delete(stale.slice(i, i + 128));
    const installs = [...waiting]
      .filter(([, each]) => Date.parse(each.lastSeen) >= cutoff)
      .map(([key, each]) => ({ account: key.split(":")[1], ...each }));
    installs.sort((a, b) => b.lastSeen.localeCompare(a.lastSeen));
    return json(200, { approved: (await storage.get<string>("approved")) ?? null, waiting: installs });
  }

  /** Lines matching the search, newest first, and the installs they came from. Changes nothing. */
  private async search(params: URLSearchParams): Promise<Response> {
    const storage = this.state.storage;
    const now = Date.now();
    const since = Number(params.get("since") ?? now - DIAGNOSTICS_RETENTION_MS);
    const until = Number(params.get("until") ?? now + MAX_FUTURE_MS);
    const limit = Number(params.get("limit") ?? "500");
    const install = params.get("install");
    const log = params.get("log");
    const q = params.get("q");
    if (since > until) return json(200, { lines: [], installs: {} });

    // Scan hourly batches newest-first. Because every batch spans < HOUR_MS,
    // only keys in [since, until + HOUR_MS) can contain matching lines.
    const batchStart = `batch:${sortable(since)}`;
    let batchEnd = `batch:${sortable(until + HOUR_MS)}`;
    let matches: RankedLine[] = [];
    let cutoffAt = -Infinity;
    let done = false;
    while (!done) {
      const page = await storage.list<StoredBatch>({ start: batchStart, end: batchEnd, reverse: true, limit: BATCH_PAGE });
      if (page.size === 0) break;
      for (const [key, batch] of page) {
        batchEnd = key;
        if (matches.length >= limit && batch.maxAt < cutoffAt) {
          done = true;
          break;
        }
        if (install !== null && batch.install !== install) continue;
        if (batch.minAt > until || batch.maxAt < since) continue;
        for (const line of batch.lines) {
          const atMs = Date.parse(line.at);
          if (matches.length >= limit && atMs < cutoffAt) break;
          if (!matchesSearch(line, atMs, since, until, install, log, q)) continue;
          matches.push({ atMs, sortKey: lineKey(atMs, line.install, line.log, line.id), line });
        }
        if (matches.length >= limit) {
          matches.sort(compareRanked);
          if (matches.length > limit) matches = matches.slice(0, limit);
          cutoffAt = matches[limit - 1].atMs;
        }
      }
      if (page.size < BATCH_PAGE) break;
    }

    // Transition: also scan any remaining legacy `line:` / `term:` keys until
    // they age out, merging newest-first with batch matches.
    const legacyPrefix = q === null ? "line:" : `term:${encodeURIComponent(q)}:`;
    const legacyStart = `${legacyPrefix}${sortable(since)}`;
    let legacyEnd = `${legacyPrefix}${sortable(until)}~`;
    const legacy: RankedLine[] = [];
    let legacyDone = false;
    while (!legacyDone && legacy.length < limit) {
      const page = await storage.list<unknown>({ start: legacyStart, end: legacyEnd, reverse: true, limit: PAGE });
      if (page.size === 0) break;
      for (const [key, value] of page) {
        legacyEnd = key;
        const line = q === null ? (value as StoredLine) : await storage.get<StoredLine>(value as string);
        if (!line) continue;
        const atMs = Date.parse(line.at);
        if (matches.length >= limit && atMs < cutoffAt) {
          legacyDone = true;
          break;
        }
        if (install !== null && line.install !== install) continue;
        if (log !== null && line.log !== log) continue;
        legacy.push({ atMs, sortKey: lineKey(atMs, line.install, line.log, line.id), line });
        if (legacy.length >= limit) break;
      }
      if (page.size < PAGE) break;
    }

    let combined = legacy.length > 0 ? [...matches, ...legacy] : matches;
    combined.sort(compareRanked);
    if (legacy.length > 0) {
      const deduped: RankedLine[] = [];
      const seenKeys = new Set<string>();
      for (const item of combined) {
        if (seenKeys.has(item.sortKey)) continue;
        seenKeys.add(item.sortKey);
        deduped.push(item);
        if (deduped.length >= limit) break;
      }
      combined = deduped;
    } else if (combined.length > limit) {
      combined = combined.slice(0, limit);
    }

    const lines = combined.map((item) => item.line);
    const installs: Record<string, InstallRecord> = {};
    for (const id of new Set(lines.map((line) => line.install))) {
      const record = await storage.get<InstallRecord>(`install:${id}`);
      if (record) installs[id] = record;
    }
    return json(200, { lines, installs });
  }

  /** The daily alarm: removes what is past the retention, and comes again while anything is kept. */
  async alarm(): Promise<void> {
    await this.state.blockConcurrencyWhile(async () => {
      const storage = this.state.storage;
      const now = Date.now();
      const cutoff = now - DIAGNOSTICS_RETENTION_MS;
      const today = new Date(now).toISOString().slice(0, 10);

      // 1. Delete fully expired batches (`maxAt < cutoff`).
      let batchesDone = false;
      for (let pages = 0; pages < EXPIRE_PAGES; pages++) {
        const old = await storage.list<StoredBatch>({ start: "batch:", end: `batch:${sortable(cutoff)}`, limit: BATCH_PAGE });
        if (old.size === 0) {
          batchesDone = true;
          break;
        }
        await deleteAll(storage, [...old.keys()]);
      }
      if (!batchesDone) {
        await storage.setAlarm(now + 60_000);
        return;
      }

      // 2. Trim any batch straddling the cutoff (`cutoff <= maxAt < cutoff + HOUR_MS`).
      let straddleStart = `batch:${sortable(cutoff)}`;
      const straddleEnd = `batch:${sortable(cutoff + HOUR_MS)}`;
      while (true) {
        const page = await storage.list<StoredBatch>({ start: straddleStart, end: straddleEnd, limit: BATCH_PAGE });
        if (page.size === 0) break;
        let lastKey = "";
        const updates: Record<string, StoredBatch> = {};
        const removals: string[] = [];
        for (const [key, batch] of page) {
          lastKey = key;
          if (batch.minAt >= cutoff) continue;
          const kept = batch.lines.filter((line) => Date.parse(line.at) >= cutoff);
          if (kept.length === 0) {
            removals.push(key);
          } else if (kept.length < batch.lines.length) {
            updates[key] = {
              ...batch,
              minAt: Date.parse(kept[kept.length - 1].at),
              lines: kept,
            };
          }
        }
        if (removals.length > 0) await deleteAll(storage, removals);
        const updateKeys = Object.keys(updates);
        for (let start = 0; start < updateKeys.length; start += DELETE_BATCH) {
          const slice: Record<string, StoredBatch> = {};
          for (const key of updateKeys.slice(start, start + DELETE_BATCH)) slice[key] = updates[key];
          await storage.put(slice);
        }
        if (page.size < BATCH_PAGE) break;
        straddleStart = `${lastKey}!`;
      }

      // 3. Transition: drain expired legacy `line:` / `term:` keys under a
      // daily delete budget so ageing out pre-batching data stays well under
      // the free daily row-write cap.
      const legacyDelKey = `legacy_del:${today}`;
      let deletedToday = (await storage.get<number>(legacyDelKey)) ?? 0;
      const deletedStart = deletedToday;
      let legacyDone = false;
      let hitDailyBudget = false;
      for (let pages = 0; pages < EXPIRE_PAGES; pages++) {
        if (deletedToday >= LEGACY_DELETE_DAILY_LIMIT) {
          hitDailyBudget = true;
          break;
        }
        const old = await storage.list<StoredLine>({ start: "line:", end: `line:${sortable(cutoff)}`, limit: PAGE });
        if (old.size === 0) {
          legacyDone = true;
          break;
        }
        const keys: string[] = [];
        for (const [key, line] of old) {
          const atMs = Date.parse(line.at);
          const lineKeys = [key, ...termsOf(line).map((term) => termKey(term, atMs, line.install, line.log, line.id))];
          if (keys.length > 0 && deletedToday + keys.length + lineKeys.length > LEGACY_DELETE_DAILY_LIMIT) {
            hitDailyBudget = true;
            break;
          }
          keys.push(...lineKeys);
        }
        if (keys.length > 0) {
          await deleteAll(storage, keys);
          deletedToday += keys.length;
        }
        if (hitDailyBudget) break;
      }
      if (deletedToday > deletedStart) await storage.put(legacyDelKey, deletedToday);
      if (!legacyDone && !hitDailyBudget) {
        // More legacy keys fit in today's budget; continue a minute later.
        await storage.setAlarm(now + 60_000);
        return;
      }

      const oldBytes = [...(await storage.list<number>({ start: "bytes:", end: `bytes:${today}` })).keys()];
      const oldLegacyDel = [...(await storage.list<number>({ start: "legacy_del:", end: `legacy_del:${today}` })).keys()];
      const idle = [...(await storage.list<InstallRecord>({ start: "install:", end: "install;" })).entries()]
        .filter(([, record]) => Date.parse(record.lastSeen) < cutoff)
        .map(([key]) => key);
      await deleteAll(storage, [...oldBytes, ...oldLegacyDel, ...idle]);
      // An install record or a day's byte/delete count needs a later alarm to
      // remove it, even once its lines are gone. The pairing token stays and
      // needs none.
      for (const prefix of ["batch:", "line:", "install:", "bytes:", "legacy_del:"]) {
        if ((await storage.list({ start: prefix, end: `${prefix.slice(0, -1)};`, limit: 1 })).size > 0) {
          await storage.setAlarm(nextDayStart(now));
          break;
        }
      }
    });
  }
}
