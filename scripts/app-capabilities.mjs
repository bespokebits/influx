#!/usr/bin/env node
// Shows the capabilities of Influx's app IDs, and enables Sign in with Apple
// on them, through the App Store Connect API. Influx Sync's sign-in needs it
// (ADR 0045): the Release and Preview entitlements carry
// com.apple.developer.applesignin, and a profile for an app ID without the
// capability can't sign them.
//
//   scripts/app-capabilities.mjs show                      each app ID and its capabilities
//   scripts/app-capabilities.mjs enable-sign-in-with-apple             what it would enable, changing nothing
//   scripts/app-capabilities.mjs enable-sign-in-with-apple --apply     enables it where it is missing
//
// The app IDs are Influx's and Influx Preview's (ADR 0042); each covers the
// iPhone and the Mac app. Without --apply nothing in the account changes.
// With it, the script enables Sign in with Apple as a primary app ID on
// Influx's app ID if it lacks it, and nothing else; run `show` after.
//
// Influx Preview's app ID is grouped under Influx's for Sign in with Apple
// (since 2026-12-10), so that one Sign in with Apple key serves both apps
// and Influx Sync can revoke a deleted reader's authorization from either.
// The script never enables Preview's as a primary app ID: that would split
// it from the key. If Preview's lacks the capability, it says how to group
// it in the Apple Developer portal, which the API does not describe.
//
// Credentials are those of scripts/testflight.mjs: an App Store Connect API
// key from the file named by INFLUX_ASC_ENV (default
// ~/.config/influx/asc.env), with ASC_KEY_ID, ASC_ISSUER_ID and
// ASC_P8_BASE64. Nothing here prints the key. Reading app IDs needs a key
// with access to Certificates, Identifiers & Profiles; changing a capability
// needs the Admin role, or App Manager with that access.
//
// The body it sends is from Apple's API description: the capability type
// (APPLE_ID_AUTH), the setting's key (APPLE_ID_AUTH_APP_CONSENT) and its
// option (PRIMARY_APP_CONSENT) are all values listed there, and Apple took
// it for both app IDs on 2026-12-06. If Apple refuses the body, the script
// stops with Apple's answer and has changed nothing.
import { createSign } from "node:crypto";
import { existsSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

export const BUNDLE_IDS = ["dev.bespokebits.influx", "dev.bespokebits.influx.preview"];
export const SIGN_IN_WITH_APPLE = "APPLE_ID_AUTH";
/** The primary app ID for Sign in with Apple; the others are grouped under it. */
export const PRIMARY_APP_ID = "dev.bespokebits.influx";
const API = "https://api.appstoreconnect.apple.com";

/** The body of `POST /v1/bundleIdCapabilities` that enables Sign in with
 *  Apple on the app ID whose resource ID is `id`, as a primary app ID. */
export function enableBody(id) {
  return {
    data: {
      type: "bundleIdCapabilities",
      attributes: {
        capabilityType: SIGN_IN_WITH_APPLE,
        settings: [{ key: "APPLE_ID_AUTH_APP_CONSENT", options: [{ key: "PRIMARY_APP_CONSENT" }] }],
      },
      relationships: { bundleId: { data: { type: "bundleIds", id } } },
    },
  };
}

/** The app IDs among `data` (a `GET /v1/bundleIds` page) whose identifier
 *  is exactly one of `identifiers`: the filter also matches longer ones. */
export function matching(data, identifiers = BUNDLE_IDS) {
  return data.filter((b) => identifiers.includes(b.attributes.identifier));
}

/** Each app ID with its capability types, and whether it has Sign in with
 *  Apple. `capabilities` maps a resource ID to its capability types. */
export function describe(bundleIds, capabilities) {
  return bundleIds.map((b) => {
    const types = [...(capabilities[b.id] ?? [])].sort();
    return {
      id: b.id,
      identifier: b.attributes.identifier,
      platform: b.attributes.platform,
      capabilities: types,
      signInWithApple: types.includes(SIGN_IN_WITH_APPLE),
    };
  });
}

/** Runs one command with `api(path, init)`, which answers with the parsed
 *  JSON (null for 204) and throws on any other failure. `print` takes each
 *  line. Returns the exit code. */
export async function run(args, api, print = console.log) {
  const [command, ...rest] = args;
  const apply = rest.includes("--apply");
  const unknown = rest.filter((a) => a !== "--apply");
  if (!["show", "enable-sign-in-with-apple"].includes(command) || unknown.length || (apply && command === "show")) {
    print("usage: scripts/app-capabilities.mjs show | enable-sign-in-with-apple [--apply]");
    return 2;
  }
  const page = await api(`/v1/bundleIds?filter[identifier]=${BUNDLE_IDS.join(",")}&limit=200`);
  const bundleIds = matching(page.data);
  const capabilities = {};
  for (const b of bundleIds) {
    // No `limit`: Apple refuses it on this relationship, and answers with
    // every capability.
    const listed = await api(`/v1/bundleIds/${b.id}/bundleIdCapabilities`);
    capabilities[b.id] = listed.data.map((c) => c.attributes.capabilityType);
  }
  const rows = describe(bundleIds, capabilities);
  for (const missing of BUNDLE_IDS.filter((id) => !rows.some((r) => r.identifier === id))) {
    print(`${missing}: no app ID with this identifier`);
  }
  for (const r of rows) {
    print(`${r.identifier} (${r.platform}): Sign in with Apple ${r.signInWithApple ? "on" : "off"}`);
    if (command === "show") print(`  ${r.capabilities.join(", ") || "no capabilities"}`);
  }
  if (command === "show") return 0;
  const todo = rows.filter((r) => !r.signInWithApple);
  if (!todo.length) {
    print("Sign in with Apple is already on for every app ID.");
    return 0;
  }
  for (const r of todo) {
    if (r.identifier !== PRIMARY_APP_ID) {
      print(
        `${r.identifier}: not enabled here. In the Apple Developer portal, turn on Sign in with Apple ` +
          `for it and group it with the primary app ID ${PRIMARY_APP_ID}.`,
      );
      continue;
    }
    if (!apply) {
      print(`would enable Sign in with Apple on ${r.identifier} (run again with --apply)`);
      continue;
    }
    await api("/v1/bundleIdCapabilities", { method: "POST", body: JSON.stringify(enableBody(r.id)) });
    print(`enabled Sign in with Apple on ${r.identifier}`);
  }
  return 0;
}

// The App Store Connect key, as scripts/testflight.mjs reads it.
function loadCredentials() {
  const file = process.env.INFLUX_ASC_ENV ?? join(homedir(), ".config/influx/asc.env");
  if (!existsSync(file)) throw new Error(`no credentials file at ${file} (see the header of this script)`);
  process.loadEnvFile(file);
  const { ASC_KEY_ID: kid, ASC_ISSUER_ID: iss, ASC_P8_BASE64: p8 } = process.env;
  if (!kid || !iss || !p8) throw new Error(`${file} needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_P8_BASE64`);
  return { kid, iss, key: Buffer.from(p8, "base64").toString("utf8") };
}

function token({ kid, iss, key }) {
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const unsigned = `${part({ alg: "ES256", kid, typ: "JWT" })}.${part({ iss, iat: now, exp: now + 1200, aud: "appstoreconnect-v1" })}`;
  const signature = createSign("SHA256").update(unsigned).sign({ key, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return `${unsigned}.${signature}`;
}

function liveAPI() {
  let jwt;
  return async (path, init = {}) => {
    jwt ??= token(loadCredentials());
    const response = await fetch(`${API}${path}`, {
      ...init,
      headers: { Authorization: `Bearer ${jwt}`, "Content-Type": "application/json" },
    });
    if (!response.ok) {
      const detail = (await response.text()).slice(0, 400);
      throw new Error(`${init.method ?? "GET"} ${path} answered ${response.status}: ${detail}`);
    }
    return response.status === 204 ? null : response.json();
  };
}

// Whether this file is the script node was started with. Node resolves the
// links in a module's own path, so the path it was given is resolved too:
// otherwise a run through a linked folder would do nothing and say nothing.
function isMain() {
  try {
    return import.meta.url === pathToFileURL(realpathSync(process.argv[1] ?? "")).href;
  } catch {
    return false;
  }
}

if (isMain()) {
  try {
    process.exit(await run(process.argv.slice(2), liveAPI()));
  } catch (error) {
    console.error(`app-capabilities: ${error.message}`);
    process.exit(1);
  }
}
