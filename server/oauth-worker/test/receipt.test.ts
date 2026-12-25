// A registration's receipt must be for its own challenge.
// Run: npm test (Node 24, no dependencies)

import assert from "node:assert/strict";
import { test } from "node:test";

import { Refusal } from "../src/bytes.ts";
import { verifyAttestation } from "../src/attest.ts";
import { verifyReceipt } from "../src/receipt.ts";
import { makeAttestation, makePki, makeReceipt, RELEASE, TEAM } from "./helpers.ts";

const appId = `${TEAM}.${RELEASE}`;
const refused = (e: unknown) => e instanceof Refusal && e.kind === "invalid" && /receipt: challenge/.test(e.message);

test("a registration's receipt must be for its challenge", async () => {
  const pki = await makePki();
  const register = async (receiptChallenge?: string) => {
    const challenge = "this-registrations-challenge";
    const made = await makeAttestation(pki, { challenge, receiptChallenge });
    return verifyAttestation({ attestation: made.attestation, keyId: made.keyId, challenge, appId, environment: "production", platform: "ios" }, pki.roots);
  };
  await register();
  await assert.rejects(register("an-earlier-challenge"), refused);
});

test("a receipt without the hash is refused at registration, and only there", async () => {
  const pki = await makePki();
  const credCert = pki.intermediateCertificate;
  const check = async (type: "ATTEST" | "RECEIPT", field: Uint8Array | null, clientDataHash?: Uint8Array) =>
    verifyReceipt({ receipt: await makeReceipt(pki.receipt, { appId, credCert, type, fields: { 4: field } }), appId, credCert, type, clientDataHash }, pki.receipt.rootCertificate);
  const hash = new Uint8Array(32).fill(7);
  assert.deepEqual((await check("ATTEST", hash, hash)).clientDataHash, hash);
  await assert.rejects(check("ATTEST", null, hash), refused);
  await assert.rejects(check("ATTEST", hash.slice(1), hash), refused);
  // One Apple renews is checked against the key, long after the challenge is gone.
  await check("RECEIPT", hash);
  await check("RECEIPT", null);
});
