// Tests for scripts/diagnostics.mjs. Run: node --test scripts/test_diagnostics.mjs
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { describe, since } from "./diagnostics.mjs";

const SCRIPT = fileURLToPath(new URL("./diagnostics.mjs", import.meta.url));

/** A journal line as the Worker gives it. */
const journal = (id) => ({
  at: "2026-01-02T03:04:05.000Z",
  install: "0123456789abcdef",
  log: "journal",
  id,
  topic: "timeline",
  message: `line ${id} of a long answer, about as long as a real journal line, so that the answer is far larger than a pipe holds`,
});

/** Runs `find` against a Worker that answers with `lines`, through a pipe
 *  whose reader starts only after the script has had its answer for a
 *  while, as a workflow's log reader can. */
async function find(lines) {
  let answered;
  const hasAnswered = new Promise((resolve) => (answered = resolve));
  const server = createServer((request, response) => {
    assert.equal(request.headers.authorization, "Bearer a-test-key");
    response.setHeader("Content-Type", "application/json");
    response.end(JSON.stringify({ lines, installs: { "0123456789abcdef": { app: "Influx", platform: "iOS", build: "1", os: "27.0", device: "iPhone", lastSeen: "2026-01-02T03:04:05.000Z" } } }), answered);
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    const child = spawn(process.execPath, [SCRIPT, "find", "--limit", String(lines.length)], {
      // A key in the environment, so the script never opens a key file.
      env: { ...process.env, INFLUX_DIAGNOSTICS_URL: `http://127.0.0.1:${server.address().port}`, DIAGNOSTICS_READ_KEY: "a-test-key" },
      stdio: ["ignore", "pipe", "inherit"],
    });
    // The reader is there from the start, so that Node keeps what arrives,
    // but it takes nothing until the pause ends.
    let output = "";
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk) => (output += chunk));
    const status = new Promise((resolve) => child.on("close", resolve));
    if (lines.length) {
      child.stdout.pause();
      await hasAnswered;
      await sleep(300);
      child.stdout.resume();
    }
    return { status: await status, output };
  } finally {
    server.close();
  }
}

test("an age is the time that long ago, and a time is itself", () => {
  const now = Date.parse("2026-01-02T03:04:05.000Z");
  assert.equal(since("30m", now), "2026-01-02T02:34:05.000Z");
  assert.equal(since("2h", now), "2026-01-02T01:04:05.000Z");
  assert.equal(since("3d", now), "2025-12-30T03:04:05.000Z");
  assert.equal(since("2026-01-01T00:00:00Z", now), "2026-01-01T00:00:00Z");
});

test("a journal line names its device, log, topic and message", () => {
  const line = { ...journal(7), message: "sent 3 changes" };
  assert.equal(describe(line, { [line.install]: { device: "iPhone" } }), "2026-01-02T03:04:05.000Z iPhone journal#7 timeline: sent 3 changes");
  assert.equal(describe(line), "2026-01-02T03:04:05.000Z 01234567 journal#7 timeline: sent 3 changes");
});

test("a long answer reaches a slow reader whole, oldest line first", async () => {
  // Newest first, as the Worker answers: over 1 MB as text.
  const lines = Array.from({ length: 8000 }, (_, index) => journal(8000 - index));
  const { status, output } = await find(lines);
  const printed = output.split("\n").filter((line) => line.includes(" journal#"));
  assert.equal(printed.length, 8000);
  assert.match(printed[0], / journal#1 /);
  assert.match(printed.at(-1), / journal#8000 /);
  assert.match(output, /\n0123456789abcdef Influx iOS build 1, OS 27\.0, iPhone, last seen 2026-01-02T03:04:05\.000Z\n$/);
  assert.equal(status, 0);
});

test("nothing matched exits 1", async () => {
  const { status, output } = await find([]);
  assert.equal(output, "nothing matched\n");
  assert.equal(status, 1);
});
