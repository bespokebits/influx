// Tests for scripts/app-capabilities.mjs. Run: node --test scripts/test_app_capabilities.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { BUNDLE_IDS, describe, enableBody, run } from "./app-capabilities.mjs";

const bundle = (id, identifier, platform = "UNIVERSAL") => ({ id, attributes: { identifier, platform } });

/** An API with Influx's app ID holding iCloud, Preview's holding Sign in
 *  with Apple already, and an app ID whose identifier only starts the same. */
function fakeAPI() {
  const calls = [];
  const capabilities = {
    A1: [{ attributes: { capabilityType: "ICLOUD" } }],
    B2: [{ attributes: { capabilityType: "APPLE_ID_AUTH" } }, { attributes: { capabilityType: "APP_ATTEST" } }],
  };
  const api = async (path, init = {}) => {
    calls.push({ path, method: init.method ?? "GET", body: init.body && JSON.parse(init.body) });
    if (path.startsWith("/v1/bundleIds?")) {
      return {
        data: [
          bundle("A1", "dev.bespokebits.influx"),
          bundle("B2", "dev.bespokebits.influx.preview"),
          bundle("C3", "dev.bespokebits.influx.dev"),
        ],
      };
    }
    // The whole path: Apple refuses a `limit` on this relationship.
    const id = path.match(/^\/v1\/bundleIds\/(\w+)\/bundleIdCapabilities$/)?.[1];
    if (id) return { data: capabilities[id] ?? [] };
    if (path === "/v1/bundleIdCapabilities") return { data: {} };
    throw new Error(`unexpected ${path}`);
  };
  return { api, calls };
}

test("each app ID says whether it has Sign in with Apple", () => {
  const rows = describe([bundle("A1", "dev.bespokebits.influx", "IOS")], { A1: ["ICLOUD", "APPLE_ID_AUTH"] });
  assert.deepEqual(rows, [
    { id: "A1", identifier: "dev.bespokebits.influx", platform: "IOS", capabilities: ["APPLE_ID_AUTH", "ICLOUD"], signInWithApple: true },
  ]);
});

test("the body enables Sign in with Apple as a primary app ID on that app ID", () => {
  const body = enableBody("A1");
  assert.equal(body.data.type, "bundleIdCapabilities");
  assert.equal(body.data.attributes.capabilityType, "APPLE_ID_AUTH");
  assert.deepEqual(body.data.attributes.settings, [{ key: "APPLE_ID_AUTH_APP_CONSENT", options: [{ key: "PRIMARY_APP_CONSENT" }] }]);
  assert.deepEqual(body.data.relationships.bundleId.data, { type: "bundleIds", id: "A1" });
});

test("show only reads", async () => {
  const { api, calls } = fakeAPI();
  const lines = [];
  assert.equal(await run(["show"], api, (l) => lines.push(l)), 0);
  assert.deepEqual(BUNDLE_IDS, ["dev.bespokebits.influx", "dev.bespokebits.influx.preview"]);
  assert.ok(calls.every((c) => c.method === "GET"));
  assert.ok(lines.includes("dev.bespokebits.influx (UNIVERSAL): Sign in with Apple off"));
  assert.ok(lines.includes("dev.bespokebits.influx.preview (UNIVERSAL): Sign in with Apple on"));
  assert.ok(!lines.some((l) => l.includes("influx.dev")));
});

test("without --apply nothing changes", async () => {
  const { api, calls } = fakeAPI();
  const lines = [];
  assert.equal(await run(["enable-sign-in-with-apple"], api, (l) => lines.push(l)), 0);
  assert.ok(calls.every((c) => c.method === "GET"));
  assert.ok(lines.includes("would enable Sign in with Apple on dev.bespokebits.influx (run again with --apply)"));
});

test("with --apply it enables Sign in with Apple only where it is missing", async () => {
  const { api, calls } = fakeAPI();
  assert.equal(await run(["enable-sign-in-with-apple", "--apply"], api, () => {}), 0);
  const posts = calls.filter((c) => c.method === "POST");
  assert.equal(posts.length, 1);
  assert.equal(posts[0].path, "/v1/bundleIdCapabilities");
  assert.deepEqual(posts[0].body, enableBody("A1"));
});

test("a missing app ID is named, and anything else is a usage error", async () => {
  const lines = [];
  const empty = async () => ({ data: [] });
  assert.equal(await run(["show"], empty, (l) => lines.push(l)), 0);
  assert.ok(lines.includes("dev.bespokebits.influx: no app ID with this identifier"));
  const { api, calls } = fakeAPI();
  assert.equal(await run(["show", "--apply"], api, () => {}), 2);
  assert.equal(await run(["enable"], api, () => {}), 2);
  assert.equal(await run(["enable-sign-in-with-apple", "--force"], api, () => {}), 2);
  assert.equal(calls.length, 0);
});

test("it never enables Preview's app ID as a primary app ID: Preview is grouped under Influx's", async () => {
  const { api, calls } = fakeAPI();
  const lines = [];
  const noSignIn = async (path, init) =>
    /\/v1\/bundleIds\/B2\/bundleIdCapabilities$/.test(path) ? { data: [] } : api(path, init);
  assert.equal(await run(["enable-sign-in-with-apple", "--apply"], noSignIn, (l) => lines.push(l)), 0);
  const posts = calls.filter((c) => c.method === "POST");
  assert.equal(posts.length, 1);
  assert.equal(posts[0].body.data.relationships.bundleId.data.id, "A1");
  assert.ok(lines.some((l) => l.startsWith("dev.bespokebits.influx.preview: not enabled here.") && l.includes("group it")));
});

test("only development, tests and Preview enable on-device translation", async () => {
  const { readFile } = await import("node:fs/promises");
  const enabled = [];
  for (const name of ["project.yml", "project-direct.yml"]) {
    const spec = await readFile(new URL("../" + name, import.meta.url), "utf8");
    let section;
    for (const line of spec.split("\n")) {
      if (/^    \w+:$/.test(line)) section = line.trim().slice(0, -1);
      if (line.includes("INFLUX_TRANSLATION")) {
        assert.match(line, /^      SWIFT_ACTIVE_COMPILATION_CONDITIONS:/);
        enabled.push([name, section]);
      }
    }
  }
  assert.deepEqual(enabled, ["Debug", "Test", "Preview"].map(config => ["project.yml", config]));
});
