// Diagnostics from the maintainer's paired test devices (ADR 0044). A
// paired install sends what it logged about its rows, its sync journal and
// its feed refreshes; the Worker keeps them 7 days, and a holder of the
// diagnostics read key looks a post up by its address, author, row or time.
// Only an attested install that also holds the current pairing token may
// send, and nothing about the request (its address or key) is kept.

import { PREVIEW_APP } from "./attest.ts";
import { attestationRequired, attestedCaller, note, rateLimited, type Options } from "./callers.ts";
import { bodyBytes, error, hasReadKey, json, jsonObject } from "./http.ts";
import type { Env } from "./index.ts";

/** The largest upload body: 2,000 lines leave room under it. */
export const MAX_UPLOAD_BYTES = 1_000_000;
/** The most lines one upload may carry. */
export const MAX_LINES = 2_000;
/** The most copies a row line may carry. */
export const MAX_COPIES = 20;
/** How long lines are kept, from their own time. */
export const DIAGNOSTICS_RETENTION_MS = 7 * 24 * 60 * 60 * 1000;
/** How far ahead of the Worker's clock a line's time may be; a device clock can run fast. */
export const MAX_FUTURE_MS = 24 * 60 * 60 * 1000;
/** The bytes of lines one install may store in a UTC day. */
export const DAILY_BYTES_PER_INSTALL = 20 * 1024 * 1024;
/**
 * The bytes all installs together may store in a UTC day. The install ID is
 * the caller's own, so a fresh one gets a fresh allowance; this bounds the
 * token as a whole.
 */
export const DAILY_BYTES_TOTAL = 5 * DAILY_BYTES_PER_INSTALL;
/** The most lines a search answers with, and how many when it isn't told. */
export const MAX_SEARCH_LINES = 5_000;
export const DEFAULT_SEARCH_LINES = 500;

/** A pairing token: "dg_" and 32 random bytes, base64url. */
export const TOKEN_FORMAT = /^dg_[A-Za-z0-9_-]{43}$/;

type FieldType = "string" | "time" | "int" | "bool" | "copies";
interface Field {
  type: FieldType;
  required?: boolean;
  /** The longest a string may be, or the values it may take. */
  max?: number;
  values?: readonly string[];
}

const COMMON: Record<string, Field> = {
  log: { type: "string", required: true, values: ["row", "journal", "refresh"] },
  id: { type: "int", required: true },
  at: { type: "time", required: true },
};

/** Each log's fields beside the common ones. */
export const LOG_FIELDS: Record<string, Record<string, Field>> = {
  // A row event (ADR 0043) and the row's copies when it was sent.
  row: {
    event: { type: "string", required: true, values: ["placed", "joined", "moved"] },
    mergeKey: { type: "string", required: true, max: 600 },
    sortDate: { type: "time", required: true },
    how: { type: "string", max: 40 },
    via: { type: "string", max: 40 },
    previous: { type: "time" },
    line: { type: "string", max: 300 },
    offered: { type: "bool" },
    source: { type: "string", max: 300 },
    remoteID: { type: "string", max: 600 },
    published: { type: "time" },
    fetched: { type: "time" },
    copies: { type: "copies", required: true },
  },
  // A sync journal line (ADR 0026).
  journal: {
    topic: { type: "string", required: true, max: 40 },
    message: { type: "string", required: true, max: 4_000 },
  },
  // One refresh of one source and what it came to.
  refresh: {
    source: { type: "string", required: true, max: 300 },
    sourceTitle: { type: "string", max: 300 },
    sourceKind: { type: "string", max: 40 },
    direction: { type: "string", required: true, values: ["newer", "older", "stream", "page"] },
    started: { type: "time", required: true },
    outcome: { type: "string", required: true, max: 40 },
    newItems: { type: "int" },
    until: { type: "time" },
    detail: { type: "string", max: 1_000 },
  },
};

const COPY_FIELDS: Record<string, Field> = {
  source: { type: "string", required: true, max: 300 },
  sourceTitle: { type: "string", max: 300 },
  sourceKind: { type: "string", max: 40 },
  remoteID: { type: "string", required: true, max: 600 },
  address: { type: "string", max: 2_000 },
  author: { type: "string", max: 300 },
  handle: { type: "string", max: 300 },
  postKey: { type: "string", max: 600 },
  published: { type: "time", required: true },
  fetched: { type: "time", required: true },
  shown: { type: "bool" },
};

/** One line as the app sends it: the common fields and its log's. */
export type Line = Record<string, unknown> & { log: string; id: number; at: string };

/** An upload as the app sends it. */
export interface Upload {
  /** A random UUID the install made for this, which names no person. */
  install: string;
  platform: "ios" | "mac";
  build: string;
  os: string;
  device: string;
  lines: Line[];
}

const UPLOAD_FIELDS = new Set(["install", "platform", "build", "os", "device", "lines"]);
const UUID = /^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$/;
const DOTTED = /^\d+(\.\d+)*$/;
const DEVICE = /^[A-Za-z0-9,]{1,24}$/;
const RFC3339 = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$/;

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function isTime(value: unknown): value is string {
  return typeof value === "string" && value.length <= 40 && RFC3339.test(value) && !Number.isNaN(Date.parse(value));
}

/** Whether `value` is of the field's type and within its bounds. */
function fits(field: Field, value: unknown): boolean {
  switch (field.type) {
    case "string":
      if (typeof value !== "string" || value.length === 0) return false;
      if (field.values) return field.values.includes(value);
      return value.length <= (field.max ?? 300);
    case "time":
      return isTime(value);
    case "int":
      return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
    case "bool":
      return typeof value === "boolean";
    case "copies":
      return Array.isArray(value) && value.length <= MAX_COPIES && value.every((copy) => fields(copy, COPY_FIELDS) !== undefined);
  }
}

/** `value` with only the fields of `spec`, each fitting it and the required ones present; otherwise nothing. */
function fields(value: unknown, spec: Record<string, Field>): Record<string, unknown> | undefined {
  if (!isObject(value)) return undefined;
  for (const [name, each] of Object.entries(value)) {
    const field = spec[name];
    if (!field || !fits(field, each)) return undefined;
  }
  for (const [name, field] of Object.entries(spec)) {
    if (field.required && !(name in value)) return undefined;
  }
  return value;
}

/** The line if it is well formed, otherwise nothing. */
export function validLine(value: unknown): Line | undefined {
  if (!isObject(value) || typeof value.log !== "string" || !Object.hasOwn(LOG_FIELDS, value.log)) return undefined;
  const line = fields(value, { ...COMMON, ...LOG_FIELDS[value.log] });
  if (!line || (line.id as number) < 1) return undefined;
  return line as Line;
}

/** The upload, if it and every line in it are well formed; otherwise nothing. */
export function validUpload(value: unknown): Upload | undefined {
  if (!isObject(value) || !Object.keys(value).every((key) => UPLOAD_FIELDS.has(key))) return undefined;
  const { install, platform, build, os, device, lines } = value;
  if (typeof install !== "string" || !UUID.test(install)) return undefined;
  if (platform !== "ios" && platform !== "mac") return undefined;
  for (const version of [build, os]) {
    if (typeof version !== "string" || version.length > 20 || !DOTTED.test(version)) return undefined;
  }
  if (typeof device !== "string" || !DEVICE.test(device)) return undefined;
  if (!Array.isArray(lines) || lines.length === 0 || lines.length > MAX_LINES) return undefined;
  const checked: Line[] = [];
  for (const line of lines) {
    const valid = validLine(line);
    if (!valid) return undefined;
    checked.push(valid);
  }
  return { install, platform, build: build as string, os: os as string, device, lines: checked };
}

/**
 * The words a line can be found by, lower-cased: its row, and for each
 * copy its address, author handle (without a leading @), post ID and post
 * key; for a refresh, its source and the source's title. Each is at most
 * 600 characters, so it fits in a storage key.
 */
export function termsOf(line: Line): string[] {
  const terms = new Set<string>();
  const add = (value: unknown) => {
    if (typeof value !== "string") return;
    const term = value.trim().toLowerCase().replace(/^@/, "");
    if (term.length > 0 && term.length <= 600) terms.add(term);
  };
  if (line.log === "row") {
    add(line.mergeKey);
    add(line.remoteID);
    for (const copy of (line.copies as Record<string, unknown>[]) ?? []) {
      add(copy.address);
      add(copy.handle);
      add(copy.remoteID);
      add(copy.postKey);
    }
  } else if (line.log === "refresh") {
    add(line.source);
    add(line.sourceTitle);
  }
  return [...terms];
}

/** The pairing token's SHA-256, hex, as the store keeps it. */
export async function tokenHash(token: string): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)));
  return [...digest].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function store(env: Env) {
  return env.DIAGNOSTICS.get(env.DIAGNOSTICS.idFromName("diagnostics"));
}

/** Whether the request carries the diagnostics read key; a 503 or 401 answer when it doesn't. */
async function readKeyRefusal(request: Request, env: Env): Promise<Response | undefined> {
  if (!env.DIAGNOSTICS_READ_KEY || env.DIAGNOSTICS_READ_KEY === "off") return error(503, "not_configured");
  if (!(await hasReadKey(request, env.DIAGNOSTICS_READ_KEY))) return error(401, "read_key_required", { "WWW-Authenticate": "Bearer" });
  return undefined;
}

/**
 * POST /diagnostics/pair: makes a new pairing token, for a holder of the
 * diagnostics read key. The token replaces the one before, so every device
 * holding the old one stops sending at once. Only its hash is kept.
 */
export async function pair(request: Request, env: Env): Promise<Response> {
  if (request.method !== "POST") return error(405, "method_not_allowed", { Allow: "POST" });
  if (await rateLimited(request, env)) return error(429, "rate_limited", { "Retry-After": "60" });
  const refusal = await readKeyRefusal(request, env);
  if (refusal) return refusal;
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  const token = `dg_${btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")}`;
  const stored = await store(env).fetch(new Request("https://diagnostics/pair", { method: "POST", body: JSON.stringify({ hash: await tokenHash(token) }) }));
  if (stored.status !== 204) return error(503, "unavailable");
  return json(200, { token }, { "Cache-Control": "no-store" });
}

/**
 * POST /diagnostics/upload: stores an upload from an attested install
 * holding the current pairing token. Body `{"challenge", "token",
 * "upload"}`, the challenge fresh from `/oauth/challenge`, attested like a
 * performance report. The token is checked first, so an install that isn't
 * paired spends neither a challenge nor its key's allowance. A line already
 * stored (the same install, log, line ID and time) is stored once, so an
 * upload whose answer was lost can be sent again. Lines older than the
 * retention or a day ahead of the Worker's clock are skipped. With
 * `DIAGNOSTICS_READ_KEY` unset or "off", every upload is refused (503).
 */
export async function upload(request: Request, env: Env, options: Options): Promise<Response> {
  if (request.method !== "POST") return error(405, "method_not_allowed", { Allow: "POST" });
  // The key unset or "off" switches diagnostics off: devices already paired
  // stop being heard, not only new pairings.
  if (!env.DIAGNOSTICS_READ_KEY || env.DIAGNOSTICS_READ_KEY === "off") return error(503, "not_configured");
  if (await rateLimited(request, env)) return error(429, "rate_limited", { "Retry-After": "60" });
  const raw = await bodyBytes(request, MAX_UPLOAD_BYTES);
  if (!raw) return error(413, "too_large");
  const body = jsonObject(raw);
  if (!body || !Object.keys(body).every((key) => ["challenge", "token", "upload"].includes(key))) return error(400, "invalid_request");
  const { token } = body;
  if (typeof token !== "string" || !TOKEN_FORMAT.test(token)) return error(403, "not_paired");
  const sent = validUpload(body.upload);
  if (!sent) {
    await note(env, "diagnostics: invalid");
    return error(400, "invalid_upload");
  }
  const hash = await tokenHash(token);
  const paired = await store(env).fetch(new Request("https://diagnostics/check", { method: "POST", body: JSON.stringify({ hash }) }));
  if (paired.status !== 204) {
    await note(env, "diagnostics: not paired");
    return error(403, "not_paired");
  }

  const { attested: attestation, appId } = await attestedCaller(request, raw, body, env, options);
  if (attestation === "unknown") return error(401, "key_unknown");
  if (attestation === "policy") return attestationRequired(env) ? error(403, "app_not_accepted") : error(403, "report_not_accepted");
  if (attestation === "limited") return error(429, "rate_limited", { "Retry-After": "3600" });
  if (attestation !== "attested") {
    await note(env, "diagnostics: not attested");
    return error(401, "attestation_required");
  }

  const app = appId === PREVIEW_APP ? "preview" : "influx";
  const added = await store(env).fetch(new Request("https://diagnostics/add", { method: "POST", body: JSON.stringify({ hash, app, upload: sent }) }));
  if (added.status === 403) return error(403, "not_paired");
  if (added.status === 429) {
    await note(env, "diagnostics: daily limit");
    return error(429, "daily_limit", { "Retry-After": "3600" });
  }
  if (added.status !== 200) return error(503, "unavailable");
  await note(env, "diagnostics: stored");
  const counts = (await added.json()) as { stored: number; repeated: number; skipped: number };
  return json(200, counts, { "Cache-Control": "no-store" });
}

/**
 * GET /diagnostics/search: lines from every paired install, newest first,
 * for a holder of the diagnostics read key. `q` finds the lines of a row, a
 * copy's address, author handle, post ID or post key, or a refresh's
 * source or its title (any case); `since` and `until` (RFC 3339) bound
 * their times; `install` and `log` narrow them; `limit` is 1 to 5,000
 * (default 500). With the lines come the installs they came from: app,
 * platform, build, OS and hardware model as each last sent them.
 */
export async function search(request: Request, env: Env): Promise<Response> {
  if (request.method !== "GET") return error(405, "method_not_allowed", { Allow: "GET" });
  if (await rateLimited(request, env)) return error(429, "rate_limited", { "Retry-After": "60" });
  const refusal = await readKeyRefusal(request, env);
  if (refusal) return refusal;
  const params = new URL(request.url).searchParams;
  const asked: Record<string, string> = {};
  const q = params.get("q");
  if (q !== null) {
    const term = q.trim().toLowerCase().replace(/^@/, "");
    if (term.length === 0 || term.length > 600) return error(400, "invalid_q");
    asked.q = term;
  }
  for (const name of ["since", "until"] as const) {
    const value = params.get(name);
    if (value === null) continue;
    if (!isTime(value)) return error(400, `invalid_${name}`);
    asked[name] = String(Date.parse(value));
  }
  const install = params.get("install");
  if (install !== null) {
    if (!UUID.test(install)) return error(400, "invalid_install");
    asked.install = install;
  }
  const log = params.get("log");
  if (log !== null) {
    if (!Object.hasOwn(LOG_FIELDS, log)) return error(400, "invalid_log");
    asked.log = log;
  }
  const limit = params.get("limit");
  const count = limit === null ? DEFAULT_SEARCH_LINES : /^\d{1,4}$/.test(limit) ? Number(limit) : 0;
  if (count < 1 || count > MAX_SEARCH_LINES) return error(400, "invalid_limit");
  asked.limit = String(count);
  const read = await store(env).fetch(new Request(`https://diagnostics/search?${new URLSearchParams(asked)}`));
  if (read.status !== 200) return error(503, "unavailable");
  return json(200, await read.json(), { "Cache-Control": "no-store" });
}
