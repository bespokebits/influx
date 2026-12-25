// node --test scripts/test_testflight.mjs
// Runs scripts/testflight.mjs itself with a made-up key and a stand-in for
// the network: nothing here reaches App Store Connect.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";

const folder = mkdtempSync(join(tmpdir(), "influx-testflight-"));
after(() => rmSync(folder, { recursive: true, force: true }));
// A key made for this run, handed over in the environment: no credentials
// file is written or read (/dev/null stands where one would be named).
const key = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey.export({ type: "pkcs8", format: "pem" });
const madeUp = {
  INFLUX_ASC_ENV: "/dev/null", ASC_KEY_ID: "TESTKEY", ASC_ISSUER_ID: "test-issuer", ASC_P8_BASE64: Buffer.from(key).toString("base64"),
};

/** Runs a command with `answers`, the JSON for each path without its query.
 *  A path whose answer is "offline" fails before any answer, and one whose
 *  answer is "cut" fails while its body is read. */
function run(args, answers) {
  const network = join(folder, "network.mjs");
  writeFileSync(network, `
    const answers = ${JSON.stringify(answers)};
    globalThis.fetch = async (url) => {
      const path = new URL(url).pathname;
      const answer = answers[path];
      if (answer === "offline") throw new TypeError("fetch failed", { cause: Object.assign(new Error("getaddrinfo ENOTFOUND"), { code: "ENOTFOUND" }) });
      if (answer === "cut") return new Response(new ReadableStream({ start(c) { c.error(new TypeError("terminated")); } }), { status: 200 });
      if (answer === undefined) return new Response("not here: " + path, { status: 404 });
      return Response.json(answer);
    };
  `);
  const script = fileURLToPath(new URL("testflight.mjs", import.meta.url));
  const result = spawnSync(process.execPath, ["--import", network, script, ...args], {
    encoding: "utf8", timeout: 20_000, env: { ...process.env, ...madeUp },
  });
  return { status: result.status, out: result.stdout, err: result.stderr };
}

const app = { type: "apps", id: "app1", attributes: { name: "Influx", bundleId: "dev.bespokebits.influx", primaryLocale: "en-US" } };
const preview = { type: "apps", id: "app2", attributes: { name: "Influx Preview", bundleId: "dev.bespokebits.influx.preview" } };

function external(group) {
  return run(["external"], {
    "/v1/apps": { data: [app] },
    "/v1/apps/app1/ciProduct": { data: { id: "ci1", attributes: { name: "Influx" } } },
    "/v1/apps/app1/betaAppLocalizations": { data: [] },
    "/v1/apps/app1/betaAppReviewDetail": { data: null },
    "/v1/apps/app1/betaLicenseAgreement": { data: null },
    "/v1/apps/app1/betaGroups": { data: [{ id: "g1", attributes: { name: "Public Beta", isInternalGroup: false, publicLinkEnabled: true,
      publicLink: "https://testflight.example.com/join", ...group } }] },
    "/v1/ciProducts/ci1/workflows": { data: [{ id: "w1", attributes: { name: "TestFlight (manual)", isEnabled: true } }] },
    "/v1/ciWorkflows/w1": { data: { attributes: { actions: [] } } },
    "/v1/builds": { data: [] },
  });
}

test("a tester limit is shown only while it is on", () => {
  const on = external({ publicLinkLimitEnabled: true, publicLinkLimit: 5 });
  assert.equal(on.status, 0, on.err);
  assert.match(on.out, /public link on \(\S+, limit 5\)/);
  // App Store Connect keeps the number of a limit that was switched off.
  const off = external({ publicLinkLimitEnabled: false, publicLinkLimit: 5 });
  assert.equal(off.status, 0, off.err);
  assert.match(off.out, /public link on \(\S+, no limit\)/);
});

test("no answer from App Store Connect is not a failed build", () => {
  const none = run(["preview-wait", "2612250000"], { "/v1/apps": "offline" });
  assert.equal(none.status, 4, none.err);
  assert.match(none.err, /^testflight: App Store Connect could not be reached \(GET \/v1\/apps/);
  assert.doesNotMatch(none.err, /\n\s+at /, "a plain sentence, not a stack");
  // The same while it was already following the build, or halfway an answer.
  assert.equal(run(["preview-wait", "2612250000"], { "/v1/apps": { data: [preview] }, "/v1/builds": "offline" }).status, 4);
  assert.equal(run(["preview-wait", "2612250000"], { "/v1/apps": { data: [preview] }, "/v1/builds": "cut" }).status, 4);
});

test("a build that failed, and an answer that is an error, keep their own statuses", () => {
  const failed = run(["preview-wait", "2612250000"], {
    "/v1/apps": { data: [preview] },
    "/v1/builds": { data: [{ id: "b1", attributes: { version: "2612250000", processingState: "INVALID" }, relationships: {} }] },
  });
  assert.equal(failed.status, 1, failed.err);
  assert.equal(run(["preview-wait", "2612250000"], {}).status, 2);
});
