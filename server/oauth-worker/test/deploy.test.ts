// The deploy's key check, run as the workflow runs it: a key the Worker
// could not sign with must never deploy.
// Run: npm test (Node 24, no dependencies)

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const worker = join(import.meta.dirname, "..");
const workflow = join(worker, "../../.github/workflows/deploy-oauth-worker.yml");
const STEP = "      - name: Check the signing and App Attest keys sign as the Worker uses them";

/** The step's `run` block. */
function script(): string {
  const lines = readFileSync(workflow, "utf8").split("\n");
  const start = lines.indexOf("        run: |", lines.indexOf(STEP)) + 1;
  assert.ok(lines.includes(STEP) && start > 0, "the workflow has the step");
  const end = lines.findIndex((line, i) => i >= start && line.trim() !== "" && !line.startsWith(" ".repeat(10)));
  return lines.slice(start, end < 0 ? undefined : end).map((line) => line.slice(10)).join("\n");
}

test("only a signing key the Worker can import deploys", { skip: !existsSync(workflow) && "no deploy workflow in this copy" }, async () => {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const other = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const { kty, crv, x, y, d } = await crypto.subtle.exportKey("jwk", pair.privateKey);
  const { d: otherD } = await crypto.subtle.exportKey("jwk", other.privateKey);
  const key = { kty, crv, x, y, d, kid: "test-key" };
  const directory = mkdtempSync(join(tmpdir(), "deploy-check-"));
  const check = (jwk: object) => {
    const secrets = join(directory, "secrets.json");
    writeFileSync(secrets, JSON.stringify({ SIGNING_KEY_JWK: JSON.stringify(jwk), APP_ATTEST_KEY: "off" }), { mode: 0o600 });
    const run = spawnSync("bash", ["-e", "-c", script()], { cwd: worker, encoding: "utf8", env: { ...process.env, SECRETS_FILE: secrets } });
    assert.ok(!(run.stdout + run.stderr).includes(d as string), "the key is never printed");
    return run.status;
  };
  try {
    assert.equal(check(key), 0);
    assert.equal(check({ ...key, use: "sig", alg: "ES256", key_ops: ["sign"] }), 0);
    // Each imports once these members are dropped, and not as it is.
    for (const wrong of [{ key_ops: ["verify"] }, { use: "enc" }, { alg: "ES384" }]) {
      assert.equal(check({ ...key, ...wrong }), 1, JSON.stringify(wrong));
    }
    assert.equal(check({ ...key, d: otherD }), 1, "another key's private part");
  } finally {
    rmSync(directory, { recursive: true });
  }
});
