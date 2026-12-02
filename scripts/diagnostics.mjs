#!/usr/bin/env node
// Reads what the maintainer's paired test devices sent (ADR 0044): their
// row events with each row's copies, their sync journals and their feed
// refreshes, kept 7 days by the OAuth Worker. An agent looks a post up by
// its address, author, row or post ID here instead of asking for Row
// Details to be copied.
//
//   scripts/diagnostics.mjs find [term] [--since 2h] [--until <RFC 3339>]
//                                [--log row|journal|refresh] [--install <id>]
//                                [--limit n] [--json]
//   scripts/diagnostics.mjs pair
//
// `find` prints matching lines, oldest first, then the installs they came
// from. A term is a post's address, an author's handle (with or without
// @), a row's merge key, a post ID or post key, or a source's ID or title;
// without one, every line in the window. `--since` takes a time or an age
// such as 30m, 2h or 3d (default 24h). `--json` prints the Worker's answer
// as it came.
//
// `pair` makes a new pairing token and prints it, to paste into Share
// Diagnostics in each device's sync panel. Only one token works at a time:
// making one retires the last, so every device paired with it stops
// sending until it is given the new one.
//
// Exits 0 on success, 1 when nothing matched, 2 on a usage or network
// error. INFLUX_DIAGNOSTICS_URL points it at another Worker.
//
// Credentials: the diagnostics read key, DIAGNOSTICS_READ_KEY, from the
// environment or from the file named by INFLUX_DIAGNOSTICS_ENV (default
// ~/.config/influx/diagnostics.env, mode 600, never committed). Nothing
// here prints the key.

import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const ORIGIN = process.env.INFLUX_DIAGNOSTICS_URL ?? "https://influx.bespokebits.dev";

function fail(message) {
  console.error(`diagnostics: ${message}`);
  process.exit(2);
}

const USAGE = "usage: diagnostics.mjs find [term] [--since 2h] [--until time] [--log row|journal|refresh] [--install id] [--limit n] [--json] | pair";

/** An age such as 30m, 2h or 3d as the time that long ago, or an RFC 3339 time as it is. */
export function since(value, now = Date.now()) {
  const age = /^(\d{1,4})([mhd])$/.exec(value);
  if (age) {
    const unit = { m: 60_000, h: 3_600_000, d: 86_400_000 }[age[2]];
    return new Date(now - Number(age[1]) * unit).toISOString();
  }
  if (Number.isNaN(Date.parse(value))) fail(`not a time or an age: ${value}`);
  return value;
}

/** One line as text: when, which device, which log, and what it says. */
export function describe(line, installs = {}) {
  const device = installs[line.install]?.device ?? line.install.slice(0, 8);
  const head = `${line.at} ${device} ${line.log}#${line.id}`;
  if (line.log === "journal") return `${head} ${line.topic}: ${line.message}`;
  if (line.log === "refresh") {
    const parts = [`${line.sourceTitle ?? line.source} [${line.sourceKind ?? "?"}] ${line.direction} ${line.outcome}`];
    if (line.newItems !== undefined) parts.push(`${line.newItems} new`);
    parts.push(`took ${Date.parse(line.at) - Date.parse(line.started)} ms`);
    if (line.until) parts.push(`waiting until ${line.until}`);
    if (line.detail) parts.push(line.detail);
    return `${head} ${parts.join(", ")}`;
  }
  const parts = [`${line.event} ${line.mergeKey} at ${line.sortDate}`];
  if (line.how) parts.push(`by ${line.how}`);
  if (line.previous) parts.push(`from ${line.previous}`);
  if (line.source) parts.push(`copy ${line.source}/${line.remoteID ?? "?"}`);
  if (line.via) parts.push(`via ${line.via}`);
  if (line.published) parts.push(`published ${line.published}`);
  if (line.fetched) parts.push(`fetched ${line.fetched}`);
  if (line.line) parts.push(`line ${line.line}`);
  if (line.offered) parts.push("offered to iCloud");
  const copies = (line.copies ?? []).map(
    (copy) =>
      `    ${copy.shown ? "*" : " "} ${copy.sourceTitle ?? copy.source} [${copy.sourceKind ?? "?"}] ${copy.remoteID}` +
      ` ${copy.handle ?? ""} published ${copy.published}, fetched ${copy.fetched}${copy.address ? `\n      ${copy.address}` : ""}`,
  );
  return [`${head} ${parts.join(", ")}`, ...copies].join("\n");
}

function readKey() {
  const keyFile = process.env.INFLUX_DIAGNOSTICS_ENV ?? join(homedir(), ".config/influx/diagnostics.env");
  if (!process.env.DIAGNOSTICS_READ_KEY && existsSync(keyFile)) process.loadEnvFile(keyFile);
  const key = process.env.DIAGNOSTICS_READ_KEY;
  if (!key) fail("no DIAGNOSTICS_READ_KEY in the environment or ~/.config/influx/diagnostics.env");
  return key;
}

async function call(path, init = {}) {
  let response;
  try {
    response = await fetch(`${ORIGIN}${path}`, { ...init, headers: { Authorization: `Bearer ${readKey()}`, ...init.headers } });
  } catch (cause) {
    fail(`couldn't reach the Worker: ${cause.message}`);
  }
  const text = await response.text();
  if (!response.ok) fail(`the Worker answered ${response.status}: ${text.slice(0, 200)}`);
  return JSON.parse(text);
}

async function main(args) {
  const [command, ...rest] = args;
  if (command === "pair") {
    if (rest.length > 0) fail(USAGE);
    const { token } = await call("/diagnostics/pair", { method: "POST" });
    console.log(token);
    return 0;
  }
  if (command !== "find") fail(USAGE);
  const params = new URLSearchParams({ since: since("24h") });
  let asJson = false;
  for (let index = 0; index < rest.length; index += 1) {
    const arg = rest[index];
    const value = () => rest[++index] ?? fail(`${arg} needs a value`);
    if (arg === "--json") asJson = true;
    else if (arg === "--since") params.set("since", since(value()));
    else if (arg === "--until") params.set("until", since(value()));
    else if (arg === "--log") params.set("log", value());
    else if (arg === "--install") params.set("install", value());
    else if (arg === "--limit") params.set("limit", value());
    else if (arg.startsWith("--")) fail(USAGE);
    else if (params.has("q")) fail("one term at a time");
    else params.set("q", arg);
  }
  const answer = await call(`/diagnostics/search?${params}`);
  if (asJson) {
    console.log(JSON.stringify(answer, null, 2));
    return answer.lines.length > 0 ? 0 : 1;
  }
  if (answer.lines.length === 0) {
    console.log("nothing matched");
    return 1;
  }
  for (const line of [...answer.lines].reverse()) console.log(describe(line, answer.installs));
  console.log("");
  for (const [id, install] of Object.entries(answer.installs ?? {})) {
    console.log(`${id} ${install.app ?? "?"} ${install.platform} build ${install.build}, OS ${install.os}, ${install.device}, last seen ${install.lastSeen}`);
  }
  return 0;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  process.exit(await main(process.argv.slice(2)));
}
