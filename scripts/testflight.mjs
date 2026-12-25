#!/usr/bin/env node
// Starts and follows Influx's TestFlight builds: the Xcode Cloud workflow
// "TestFlight (manual)", which archives iOS and macOS and hands both to the
// internal testers. Builds reach the test devices only this way (AGENTS.md).
//
//   scripts/testflight.mjs start [branch] [--dry-run] [--anyway]   default branch: main
//   scripts/testflight.mjs status                       the last runs and builds
//   scripts/testflight.mjs lane                         every Xcode Cloud product's runs in progress
//   scripts/testflight.mjs wait <run number>            until the run ends
//   scripts/testflight.mjs external                     what external (public) testing has and lacks
//   scripts/testflight.mjs texts [--premium]            print what prepare would send; asks App Store Connect nothing
//   scripts/testflight.mjs prepare [--premium]          set the test information, review details and public group;
//                                                       --premium for a build that offers Influx Premium
//   scripts/testflight.mjs submit <build> <file>        send a build to the public group and Beta App Review
//   scripts/testflight.mjs public-link <limit>          open the public group's link to at most <limit> testers
//
// Influx Preview, the app development builds ship as (ADR 0042), is built
// and uploaded by scripts/preview-testflight.sh, not by Xcode Cloud. Here:
//
//   scripts/testflight.mjs preview-setup                make its internal group, with Influx's internal testers
//   scripts/testflight.mjs preview-status               its newest builds
//   scripts/testflight.mjs preview-builds               the builds testers can have, newest first, each with the
//                                                       commit of main it was made from, or "-" (scripts/ship.sh)
//   scripts/testflight.mjs preview-wait <build>         until both platforms' builds of that number reach testers
//   scripts/testflight.mjs preview-notes <build> <file> set that build's "What to Test" (scripts/ship.sh)
//
// When Xcode Cloud can't build, scripts/influx-testflight.sh builds Influx
// itself on the build machine and uploads it (private/device-builds.md). Such a
// build belongs to no Xcode Cloud run, so `status` and `wait` don't see it.
// Here:
//
//   scripts/testflight.mjs next-build                   the number for a build made there (scripts/build-number.mjs)
//   scripts/testflight.mjs builds                       Influx's newest builds, whatever made them
//   scripts/testflight.mjs upload-wait <build>          until both platforms' builds of that number reach testers
//
// The account's Xcode Cloud products share one build lane, so `start` refuses
// (exit 3) while a run of any product is in progress, this one's included,
// and says which. `--anyway` starts regardless. A run that never started
// doesn't count once a later run of its product has started: the lane
// passed it over (scripts/xcode-cloud-lane.mjs). Nor does a run still
// marked running long after a later run of its product finished: Xcode
// Cloud lost it, and it holds nothing. `lane` lists both as such.
//
// `wait` exits 0 when the run succeeded and its builds are ready for internal
// testing, 1 when it failed, and 2 on a usage or setup error.
//
// Any command exits 4 when App Store Connect could not be reached or stopped
// halfway an answer. That says nothing about a build: one being waited for may
// still reach testers, so ask again before making another.
//
// Credentials: an App Store Connect API key, from the file named by
// INFLUX_ASC_ENV (default ~/.config/influx/asc.env, mode 600, never
// committed), with ASC_KEY_ID, ASC_ISSUER_ID and ASC_P8_BASE64 (the .p8,
// base64). The key needs the App Manager role: `start` and `wait` would do
// with less, but App Store Connect refuses `prepare`, `submit` and
// `public-link` to any role below App Manager. Nothing here prints the key.
//
// Public testing also needs the workflow's archives to be made for the App
// Store: Distribution Preparation "App Store Connect", not "TestFlight
// (Internal Testing Only)". A build archived for internal testing only can
// never join an external group. `external` shows the setting; it can be
// changed only in the workflow editor, as the API refuses it.
//
// `prepare` also reads the Beta App Review contact, which Apple keeps private,
// from INFLUX_REVIEW_CONTACT (default ~/.config/influx/review-contact.env,
// never committed): CONTACT_FIRST_NAME, CONTACT_LAST_NAME and CONTACT_PHONE.
// Nothing here prints them.
import { createSign } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { buildCommits, nextBuild, parseBuild } from "./build-number.mjs";
import { unfinished } from "./xcode-cloud-lane.mjs";

const BUNDLE_ID = "dev.bespokebits.influx";
const PREVIEW_BUNDLE_ID = "dev.bespokebits.influx.preview";
/** The internal testers' group, under this name in both apps. */
const INTERNAL_GROUP = "Internal";
/** How long `preview-wait` and `upload-wait` wait for an upload to show up at all, and for its builds to reach testers. */
const UPLOAD_MINUTES = 30;
const PROCESSING_MINUTES = 90;
const WORKFLOW = "TestFlight (manual)";
const API = "https://api.appstoreconnect.apple.com";
const POLL_SECONDS = 60;
/** Build states that end a wait as a failure: they don't clear by themselves. */
const FAILED_PROCESSING = new Set(["INVALID", "FAILED"]);
const FAILED_TESTING = new Set(["PROCESSING_EXCEPTION", "MISSING_EXPORT_COMPLIANCE", "EXPIRED"]);

// External (public) testing. These are shown on the TestFlight page.
const LOCALE = "en-US";
const PUBLIC_GROUP = "Public Beta";
const FEEDBACK_EMAIL = "influx-feedback@bespokebits.dev";
const PRIVACY_URL = "https://influx.bespokebits.dev/privacy";
const DESCRIPTION =
  "A news & social media reader designed for completionists. " +
  "Influx shows Bluesky, Mastodon and RSS together in one timeline.\n\n" +
  "Add a Bluesky or Mastodon account or an RSS feed, and read down from the top. Your place syncs through iCloud. " +
  "Please tell us about anything that shows up twice, goes missing or moves your place.";
// For Beta App Review only.
const REVIEW_NOTES =
  "No sign-in is needed. On the first screen, choose Add an RSS feed; later, on iPhone open Settings and choose Add Feed, " +
  "and on the Mac choose File > Add Feed…. " +
  "Any RSS feed address works, " +
  "for example https://www.apple.com/newsroom/rss-feed.rss. Bluesky and Mastodon timelines need an " +
  "account of the reviewer's own on those services; Influx has no account of its own.";
// In place of the last clause for a build that names Influx Premium's server.
const PREMIUM_REVIEW_NOTES =
  REVIEW_NOTES.replace("; Influx has no account of its own.", ".") +
  " Influx Premium, in Settings, is optional: it syncs faster than iCloud, and Sign in with Apple is its only sign-in. " +
  "It costs nothing in this test. To delete its account and data, use the same section of Settings.";
/** External states in which a build is already with Beta App Review or past it. */
const SUBMITTED = new Set(["WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW", "BETA_APPROVED", "IN_BETA_TESTING"]);

function fail(message, code = 2) {
  console.error(`testflight: ${message}`);
  process.exit(code);
}

let credentials;
function loadCredentials() {
  const file = process.env.INFLUX_ASC_ENV ?? join(homedir(), ".config/influx/asc.env");
  if (!existsSync(file)) fail(`no credentials file at ${file} (see the header of this script)`);
  process.loadEnvFile(file);
  const { ASC_KEY_ID: kid, ASC_ISSUER_ID: iss, ASC_P8_BASE64: p8 } = process.env;
  if (!kid || !iss || !p8) fail(`${file} needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_P8_BASE64`);
  return { kid, iss, key: Buffer.from(p8, "base64").toString("utf8") };
}

// Apple allows a token at most 20 minutes, and a run takes longer, so `wait`
// makes a new one a minute before the last one expires.
const TOKEN_SECONDS = 1200;
let jwt;
let jwtExpires = 0;
function token() {
  credentials ??= loadCredentials();
  const { kid, iss, key } = credentials;
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const unsigned = `${part({ alg: "ES256", kid, typ: "JWT" })}.${part({ iss, iat: now, exp: now + TOKEN_SECONDS, aud: "appstoreconnect-v1" })}`;
  const signature = createSign("SHA256").update(unsigned).sign({ key, dsaEncoding: "ieee-p1363" }).toString("base64url");
  jwtExpires = now + TOKEN_SECONDS;
  return `${unsigned}.${signature}`;
}

function request(path, init = {}) {
  if (!jwt || Date.now() / 1000 > jwtExpires - 60) jwt = token();
  return fetch(`${API}${path}`, {
    ...init,
    headers: { Authorization: `Bearer ${jwt}`, "Content-Type": "application/json", ...init.headers },
  }).catch(unreachable(path, init));
}

/** Ends the run when a request got no whole answer, which says nothing
 *  about any build. */
function unreachable(path, init) {
  return (error) => fail(`App Store Connect could not be reached (${init.method ?? "GET"} ${path}): ${error.cause?.code ?? error.message}`, 4);
}

async function api(path, init = {}) {
  const response = await request(path, init);
  const body = await response.text().catch(unreachable(path, init));
  if (!response.ok) fail(`${init.method ?? "GET"} ${path} answered ${response.status}: ${body.slice(0, 400)}`);
  return response.status === 204 ? null : JSON.parse(body);
}

async function influxApp() {
  const apps = await api(`/v1/apps?filter[bundleId]=${BUNDLE_ID}`);
  const app = apps.data.find((a) => a.attributes.bundleId === BUNDLE_ID);
  if (!app) fail(`no App Store Connect app for ${BUNDLE_ID}`);
  return app;
}

/** Influx and its Xcode Cloud product. Only what runs or reads Xcode Cloud
 *  asks for the product: the rest works while Xcode Cloud is unavailable. */
async function product() {
  const app = await influxApp();
  return { app, product: (await api(`/v1/apps/${app.id}/ciProduct`)).data };
}

async function workflow(productID) {
  const workflows = await api(`/v1/ciProducts/${productID}/workflows`);
  const found = workflows.data.find((w) => w.attributes.name === WORKFLOW);
  if (!found) fail(`no Xcode Cloud workflow named "${WORKFLOW}"`);
  if (!found.attributes.isEnabled) fail(`the "${WORKFLOW}" workflow is disabled`);
  return found;
}

async function branchRef(workflowID, branch) {
  const repository = (await api(`/v1/ciWorkflows/${workflowID}/repository`)).data;
  let next = `/v1/scmRepositories/${repository.id}/gitReferences?limit=200`;
  while (next) {
    const page = await api(next);
    const ref = page.data.find((r) => r.attributes.kind === "BRANCH" && r.attributes.name === branch && !r.attributes.isDeleted);
    if (ref) return ref;
    next = page.links?.next?.replace(API, "");
  }
  fail(`Xcode Cloud doesn't know a branch "${branch}" (push it first)`);
}

/** The runs in progress, per Xcode Cloud product of the account, and apart
 *  from them the runs that hold nothing: passed over or stalled. */
async function busy() {
  const out = [];
  for (const p of (await api("/v1/ciProducts?limit=200")).data) {
    const open = unfinished((await runs(p.id, 5)).map((r) => r.attributes));
    const label = (r) => `run ${r.number} ${r.progress}`;
    out.push({
      name: p.attributes.name,
      active: open.filter((r) => !r.passedOver && !r.stalled).map(label),
      passedOver: open.filter((r) => r.passedOver).map(label),
      stalled: open.filter((r) => r.stalled).map(label),
    });
  }
  return out;
}

/** What `lane` and `start` say of runs that hold nothing, or "". */
function idleNote(p) {
  const notes = [];
  if (p.passedOver.length) notes.push(`never started, and a later run did: ${p.passedOver.join(", ")}`);
  if (p.stalled.length) notes.push(`stalled, and a later run finished: ${p.stalled.join(", ")}`);
  return notes.join("; ");
}

async function lane() {
  for (const p of await busy()) {
    const state = p.active.length ? p.active.join(", ") : "idle";
    const note = idleNote(p);
    console.log(`${p.name}: ${state}${note ? ` (${note})` : ""}`);
  }
}

async function start(branch, dryRun, anyway) {
  if (!anyway) {
    const products = await busy();
    const running = products.filter((p) => p.active.length);
    if (running.length) {
      for (const p of running) console.error(`testflight: ${p.name} is building: ${p.active.join(", ")}`);
      fail("the Xcode Cloud lane is busy; try again when it is idle, or pass --anyway", 3);
    }
    for (const p of products.filter((q) => idleNote(q))) console.error(`testflight: not counted for ${p.name}: ${idleNote(p)}`);
  }
  const { product: ciProduct } = await product();
  const flow = await workflow(ciProduct.id);
  const ref = await branchRef(flow.id, branch);
  if (dryRun) {
    console.log(`would start "${WORKFLOW}" on ${ref.attributes.canonicalName}`);
    return;
  }
  const run = await api("/v1/ciBuildRuns", {
    method: "POST",
    body: JSON.stringify({
      data: {
        type: "ciBuildRuns",
        relationships: {
          workflow: { data: { type: "ciWorkflows", id: flow.id } },
          sourceBranchOrTag: { data: { type: "scmGitReferences", id: ref.id } },
        },
      },
    }),
  });
  console.log(`started run ${run.data.attributes.number} of "${WORKFLOW}" on ${branch}`);
  console.log(`follow it with: scripts/testflight.mjs wait ${run.data.attributes.number}`);
}

async function runs(productID, limit) {
  return (await api(`/v1/ciProducts/${productID}/buildRuns?limit=${limit}&sort=-number`)).data;
}

async function describe(run) {
  const a = run.attributes;
  const lines = [`run ${a.number}: ${a.executionProgress} ${a.completionStatus ?? ""} commit ${a.sourceCommit?.commitSha?.slice(0, 7) ?? "?"}`.trimEnd()];
  for (const action of (await api(`/v1/ciBuildRuns/${run.id}/actions`)).data) {
    const s = action.attributes;
    const issues = s.issueCounts ?? {};
    lines.push(`  ${s.name}: ${s.executionProgress} ${s.completionStatus ?? ""} errors=${issues.errors ?? 0} testFailures=${issues.testFailures ?? 0}`);
  }
  return lines;
}

/** The TestFlight builds from `run`, with their internal testing state. */
async function buildsOf(run) {
  // The run's own list names its builds but leaves their details empty, so
  // they are read again by ID.
  const ids = (await api(`/v1/ciBuildRuns/${run.id}/builds`)).data.map((b) => b.id);
  if (ids.length === 0) return [];
  return buildStates(await api(`/v1/builds?filter[id]=${ids.join(",")}&include=preReleaseVersion,buildBetaDetail`));
}

/** Each build of a `/v1/builds` answer that includes its version and beta detail. */
function buildStates(builds) {
  const included = Object.fromEntries((builds.included ?? []).map((i) => [`${i.type}:${i.id}`, i.attributes]));
  return builds.data.map((b) => {
    const version = included[`preReleaseVersions:${b.relationships.preReleaseVersion?.data?.id}`] ?? {};
    const beta = included[`buildBetaDetails:${b.relationships.buildBetaDetail?.data?.id}`] ?? {};
    return { platform: version.platform ?? "?", version: version.version ?? "?", build: b.attributes.version, processing: b.attributes.processingState, testing: beta.internalBuildState ?? "?" };
  });
}

const buildLine = (b) => `TestFlight ${b.platform} ${b.version} (${b.build}): ${b.processing}, internal ${b.testing}`;
const buildsReady = (builds) => builds.every((b) => b.processing === "VALID" && b.testing === "IN_BETA_TESTING");
const buildsFailed = (builds) => builds.some((b) => FAILED_PROCESSING.has(b.processing) || FAILED_TESTING.has(b.testing));

/** Influx Preview's App Store Connect app. The record is made once, by hand: the API can't make one. */
async function previewApp() {
  const apps = await api(`/v1/apps?filter[bundleId]=${PREVIEW_BUNDLE_ID}`);
  const app = apps.data.find((a) => a.attributes.bundleId === PREVIEW_BUNDLE_ID);
  if (!app) fail(`no App Store Connect app for ${PREVIEW_BUNDLE_ID}; make it in App Store Connect first`);
  return app;
}

/** An app's internal testers' group, or undefined. */
async function internalGroup(appID) {
  return (await api(`/v1/apps/${appID}/betaGroups?limit=200`)).data
    .find((g) => g.attributes.isInternalGroup && g.attributes.name === INTERNAL_GROUP);
}

/** Makes Preview's internal group, which gets every build, and puts
 *  Influx's internal testers in it. Safe to run again. Prints counts only. */
async function previewSetup() {
  const preview = await previewApp();
  let group = await internalGroup(preview.id);
  if (!group) {
    group = (await api("/v1/betaGroups", {
      method: "POST",
      body: JSON.stringify({
        data: {
          type: "betaGroups",
          attributes: { name: INTERNAL_GROUP, isInternalGroup: true, hasAccessToAllBuilds: true },
          relationships: { app: { data: { type: "apps", id: preview.id } } },
        },
      }),
    })).data;
    console.log(`group "${INTERNAL_GROUP}": made`);
  } else {
    console.log(`group "${INTERNAL_GROUP}": there already`);
  }
  const influx = await influxApp();
  const source = await internalGroup(influx.id);
  if (!source) fail(`Influx has no group "${INTERNAL_GROUP}" to copy testers from`);
  const wanted = (await api(`/v1/betaGroups/${source.id}/betaTesters?limit=200`)).data;
  const have = (await api(`/v1/betaGroups/${group.id}/betaTesters?limit=200`)).data;
  const known = new Set(have.flatMap((t) => [t.id, t.attributes.email?.toLowerCase()]));
  const missing = wanted.filter((t) => !known.has(t.id) && !known.has(t.attributes.email?.toLowerCase()));
  let added = 0;
  for (const tester of missing) {
    // A tester record belongs to the apps it tests, so one of Influx's may
    // not be assignable here; the person is then added by their address.
    const byRecord = await request(`/v1/betaGroups/${group.id}/relationships/betaTesters`, {
      method: "POST",
      body: JSON.stringify({ data: [{ type: "betaTesters", id: tester.id }] }),
    });
    const a = tester.attributes;
    const result = byRecord.ok ? byRecord : await request("/v1/betaTesters", {
      method: "POST",
      body: JSON.stringify({
        data: {
          type: "betaTesters",
          attributes: { email: a.email, firstName: a.firstName, lastName: a.lastName },
          relationships: { betaGroups: { data: [{ type: "betaGroups", id: group.id }] } },
        },
      }),
    });
    if (result.ok) added++;
    else console.log(`a tester could not be added: ${result.status} ${JSON.parse(await result.text()).errors?.[0]?.detail ?? ""}`);
  }
  console.log(`testers: ${wanted.length} in Influx's group, ${have.length} here already, ${added} added`);
  if (added < missing.length) process.exit(1);
}

/** An app's builds of one number, or its newest when no number is given. */
async function uploadedBuilds(app, number) {
  const which = number ? `&filter[version]=${number}` : "&sort=-uploadedDate";
  return buildStates(await api(`/v1/builds?filter[app]=${app.id}${which}&limit=6&include=preReleaseVersion,buildBetaDetail`));
}

async function uploadedStatus(app) {
  const builds = await uploadedBuilds(app);
  if (builds.length === 0) console.log(`${app.attributes.name} has no builds yet`);
  for (const b of builds) console.log(buildLine(b));
}

/** Prints the newest builds an app's testers can have, one number a line,
 *  each with the commit its What to Test names. */
async function previewBuilds(app) {
  const page = await api(`/v1/builds?filter[app]=${app.id}&filter[processingState]=VALID&sort=-uploadedDate&limit=40&include=betaBuildLocalizations`);
  for (const { build, commit } of buildCommits(page)) console.log(`${build} ${commit ?? "-"}`);
}

/** Every build number TestFlight has for an app, on either platform and in any version, expired ones too. */
async function buildNumbers(app) {
  const numbers = [];
  let next = `/v1/builds?filter[app]=${app.id}&fields[builds]=version&limit=200`;
  while (next) {
    const page = await api(next);
    numbers.push(...page.data.map((b) => b.attributes.version));
    next = page.links?.next?.replace(API, "");
  }
  return numbers;
}

/** Prints the number for a build of Influx made now on the build machine,
 *  and nothing else, so a script can take it. Exits 1 when no number above
 *  the highest in TestFlight can be made. */
async function nextBuildNumber() {
  const numbers = await buildNumbers(await influxApp());
  try {
    console.log(nextBuild(numbers));
  } catch (error) {
    fail(error.message, 1);
  }
}

/** Waits until an app's iOS and macOS builds of `number` are with the internal
 *  testers. Exits 1 when one fails, or when either hasn't shown up
 *  UPLOAD_MINUTES after the wait began: an upload App Store Connect refuses
 *  after accepting the file never becomes a build. It also gives up after
 *  PROCESSING_MINUTES, so builds that no group takes never hold it open. */
async function uploadWait(app, number) {
  const started = Date.now();
  const deadline = started + UPLOAD_MINUTES * 60_000;
  for (;;) {
    const builds = await uploadedBuilds(app, number);
    const both = ["IOS", "MAC_OS"].every((p) => builds.some((b) => b.platform === p));
    if ((both && buildsReady(builds)) || buildsFailed(builds)) {
      for (const b of builds) console.log(buildLine(b));
      process.exit(buildsFailed(builds) ? 1 : 0);
    }
    if (!both && Date.now() > deadline) {
      for (const b of builds) console.log(buildLine(b));
      fail(`build ${number} has not shown up for both platforms after ${UPLOAD_MINUTES} minutes`, 1);
    }
    if (Date.now() > started + PROCESSING_MINUTES * 60_000) {
      for (const b of builds) console.log(buildLine(b));
      fail(`build ${number} has not reached the internal testers after ${PROCESSING_MINUTES} minutes`, 1);
    }
    await new Promise((resolve) => setTimeout(resolve, POLL_SECONDS * 1000));
  }
}

/** What external testing needs, read only: test information, the Beta App
 *  Review contact, the beta licence, the groups and public links, and the
 *  newest builds' external state. Prints values that are public on the
 *  TestFlight page, and only whether the review contact is filled in. */
async function external() {
  const { app, product: ci } = await product();
  const set = (value) => (value ? "set" : "MISSING");
  console.log(`app: ${app.attributes.name} (${app.attributes.bundleId}), primary locale ${app.attributes.primaryLocale}`);
  const localizations = (await api(`/v1/apps/${app.id}/betaAppLocalizations`)).data;
  if (localizations.length === 0) console.log("test information: MISSING (no beta app localization)");
  for (const l of localizations) {
    const a = l.attributes;
    console.log(`test information (${a.locale}): description ${set(a.description)}, feedback email ${set(a.feedbackEmail)}, ` +
      `privacy policy ${a.privacyPolicyUrl ?? "MISSING"}, marketing ${a.marketingUrl ?? "none"}`);
  }
  const review = (await api(`/v1/apps/${app.id}/betaAppReviewDetail`)).data?.attributes ?? {};
  console.log(`beta review contact: name ${set(review.contactFirstName && review.contactLastName)}, email ${set(review.contactEmail)}, ` +
    `phone ${set(review.contactPhone)}; sign-in required ${review.demoAccountRequired ? "yes" : "no"}; notes ${set(review.notes)}`);
  const licence = (await api(`/v1/apps/${app.id}/betaLicenseAgreement`)).data?.attributes ?? {};
  console.log(`beta licence agreement: ${licence.agreementText ? "custom" : "Apple's standard"}`);
  const groups = (await api(`/v1/apps/${app.id}/betaGroups`)).data;
  for (const g of groups) {
    const a = g.attributes;
    console.log(`group "${a.name}": ${a.isInternalGroup ? `internal, ${a.hasAccessToAllBuilds ? "gets every build" : "gets only the builds added to it"}` : "external"}` +
      (a.isInternalGroup ? "" : `, public link ${a.publicLinkEnabled ? `on (${a.publicLink}, ${a.publicLinkLimitEnabled ? `limit ${a.publicLinkLimit ?? "unknown"}` : "no limit"})` : "off"}`));
  }
  if (!groups.some((g) => !g.attributes.isInternalGroup)) console.log("external group: MISSING");
  for (const a of (await api(`/v1/ciWorkflows/${(await workflow(ci.id)).id}`)).data.attributes.actions ?? []) {
    if (a.actionType !== "ARCHIVE") continue;
    const audience = { APP_STORE_ELIGIBLE: "App Store Connect", INTERNAL_ONLY: "internal testing only: its builds can't go external" };
    console.log(`workflow "${WORKFLOW}", ${a.name}: ${audience[a.buildDistributionAudience] ?? a.buildDistributionAudience ?? "?"}`);
  }
  const builds = await api(`/v1/builds?filter[app]=${app.id}&sort=-uploadedDate&limit=4&include=buildBetaDetail,preReleaseVersion`);
  const included = Object.fromEntries((builds.included ?? []).map((i) => [`${i.type}:${i.id}`, i.attributes]));
  for (const b of builds.data) {
    const version = included[`preReleaseVersions:${b.relationships.preReleaseVersion?.data?.id}`] ?? {};
    const beta = included[`buildBetaDetails:${b.relationships.buildBetaDetail?.data?.id}`] ?? {};
    console.log(`build ${version.platform ?? "?"} ${version.version ?? "?"} (${b.attributes.version}): ${b.attributes.processingState}, ` +
      `encryption declared ${b.attributes.usesNonExemptEncryption === false ? "none" : b.attributes.usesNonExemptEncryption ?? "?"}, ` +
      `internal ${beta.internalBuildState ?? "?"}, external ${beta.externalBuildState ?? "?"}`);
  }
}

/** The external group that the public link belongs to, or undefined. */
async function publicGroup(appID) {
  return (await api(`/v1/apps/${appID}/betaGroups?limit=200`)).data
    .find((g) => !g.attributes.isInternalGroup && g.attributes.name === PUBLIC_GROUP);
}

/** The private review contact, or undefined when its file is missing. */
function reviewContact() {
  const file = process.env.INFLUX_REVIEW_CONTACT ?? join(homedir(), ".config/influx/review-contact.env");
  if (!existsSync(file)) return undefined;
  process.loadEnvFile(file);
  const { CONTACT_FIRST_NAME: first, CONTACT_LAST_NAME: last, CONTACT_PHONE: phone } = process.env;
  if (!first || !last || !phone) fail(`${file} needs CONTACT_FIRST_NAME, CONTACT_LAST_NAME and CONTACT_PHONE`);
  return { contactFirstName: first, contactLastName: last, contactPhone: phone };
}

/** Sets what external testing needs and makes the public group, with its
 *  link closed. Safe to run again: it updates what is there. */
/** What `prepare` sends, for the maintainer to read first. */
function texts(premium) {
  console.log(`Test description:\n\n${DESCRIPTION}\n\nFeedback email: ${FEEDBACK_EMAIL}\nPrivacy policy: ${PRIVACY_URL}\n\n` +
    `Notes for Beta App Review, which testers don't see:\n\n${premium ? PREMIUM_REVIEW_NOTES : REVIEW_NOTES}`);
}

async function prepare(premium) {
  const app = await influxApp();
  const info = { description: DESCRIPTION, feedbackEmail: FEEDBACK_EMAIL, privacyPolicyUrl: PRIVACY_URL };
  const existing = (await api(`/v1/apps/${app.id}/betaAppLocalizations`)).data.find((l) => l.attributes.locale === LOCALE);
  if (existing) {
    await api(`/v1/betaAppLocalizations/${existing.id}`, {
      method: "PATCH",
      body: JSON.stringify({ data: { type: "betaAppLocalizations", id: existing.id, attributes: info } }),
    });
  } else {
    await api("/v1/betaAppLocalizations", {
      method: "POST",
      body: JSON.stringify({
        data: {
          type: "betaAppLocalizations",
          attributes: { locale: LOCALE, ...info },
          relationships: { app: { data: { type: "apps", id: app.id } } },
        },
      }),
    });
  }
  console.log(`test information (${LOCALE}): set`);
  const contact = reviewContact();
  const detail = (await api(`/v1/apps/${app.id}/betaAppReviewDetail`)).data;
  await api(`/v1/betaAppReviewDetails/${detail.id}`, {
    method: "PATCH",
    body: JSON.stringify({
      data: {
        type: "betaAppReviewDetails",
        id: detail.id,
        attributes: { contactEmail: FEEDBACK_EMAIL, demoAccountRequired: false, notes: premium ? PREMIUM_REVIEW_NOTES : REVIEW_NOTES, ...contact },
      },
    }),
  });
  console.log(`beta review details: set${contact ? "" : "; contact name and phone MISSING (no review contact file)"}`);
  if (await publicGroup(app.id)) {
    console.log(`group "${PUBLIC_GROUP}": already there`);
  } else {
    await api("/v1/betaGroups", {
      method: "POST",
      body: JSON.stringify({
        data: {
          type: "betaGroups",
          attributes: { name: PUBLIC_GROUP, publicLinkEnabled: false, feedbackEnabled: true },
          relationships: { app: { data: { type: "apps", id: app.id } } },
        },
      }),
    });
    console.log(`group "${PUBLIC_GROUP}": made, link closed`);
  }
  if (!contact) process.exit(1);
}

/** Gives one build the "What to Test" text its testers see. */
async function setWhatToTest(buildID, whatsNew) {
  const localizations = (await api(`/v1/builds/${buildID}/betaBuildLocalizations`)).data;
  const localization = localizations.find((l) => l.attributes.locale === LOCALE);
  if (localization) {
    await api(`/v1/betaBuildLocalizations/${localization.id}`, {
      method: "PATCH",
      body: JSON.stringify({ data: { type: "betaBuildLocalizations", id: localization.id, attributes: { whatsNew } } }),
    });
    return;
  }
  await api("/v1/betaBuildLocalizations", {
    method: "POST",
    body: JSON.stringify({
      data: {
        type: "betaBuildLocalizations",
        attributes: { locale: LOCALE, whatsNew },
        relationships: { build: { data: { type: "builds", id: buildID } } },
      },
    }),
  });
}

/** Sets "What to Test" on both platforms' builds `number` of Influx Preview,
 *  from `file`, cut at a line to what TestFlight takes. */
async function previewNotes(number, file) {
  if (!existsSync(file)) fail(`no file ${file}`);
  let whatsNew = readFileSync(file, "utf8").trim();
  if (!whatsNew) fail(`${file} is empty`);
  if (whatsNew.length > 4000) whatsNew = `${whatsNew.slice(0, 3990).replace(/\n[^\n]*$/, "")}\n…`;
  const app = await previewApp();
  const builds = (await api(`/v1/builds?filter[app]=${app.id}&filter[version]=${number}&limit=10`)).data;
  if (builds.length === 0) fail(`no build ${number}`);
  for (const b of builds) await setWhatToTest(b.id, whatsNew);
  console.log(`What to Test: set on ${builds.length} builds numbered ${number}`);
}

/** Gives every platform's build `number` the "What to Test" text in `file`,
 *  adds it to the public group and submits it for Beta App Review. Builds
 *  already submitted or approved are left as they are. */
async function submit(number, file) {
  if (!existsSync(file)) fail(`no file ${file}`);
  const whatsNew = readFileSync(file, "utf8").trim();
  if (!whatsNew || whatsNew.length > 4000) fail(`${file} must hold 1 to 4,000 characters of "What to Test"`);
  const app = await influxApp();
  const group = await publicGroup(app.id);
  if (!group) fail(`no group "${PUBLIC_GROUP}": run prepare first`);
  const builds = await api(`/v1/builds?filter[app]=${app.id}&filter[version]=${number}&include=buildBetaDetail,preReleaseVersion&limit=10`);
  if (builds.data.length === 0) fail(`no build ${number}`);
  const included = Object.fromEntries((builds.included ?? []).map((i) => [`${i.type}:${i.id}`, i.attributes]));
  const platformOf = (b) => included[`preReleaseVersions:${b.relationships.preReleaseVersion?.data?.id}`]?.platform ?? "?";
  const stateOf = (b) => included[`buildBetaDetails:${b.relationships.buildBetaDetail?.data?.id}`]?.externalBuildState;
  // Every build is checked before anything changes, so a refusal leaves
  // none of them half sent.
  for (const b of builds.data) {
    if (b.attributes.processingState !== "VALID") fail(`${platformOf(b)} build ${number} is ${b.attributes.processingState}, not VALID`);
    if (stateOf(b) === "NOT_APPLICABLE") {
      fail(`${platformOf(b)} build ${number} was archived for internal testing only and can never go external; ` +
        `set the workflow's archives to "App Store Connect" (see the header) and make a new build`);
    }
  }
  for (const b of builds.data) {
    const platform = platformOf(b);
    const state = stateOf(b);
    await setWhatToTest(b.id, whatsNew);
    await api(`/v1/betaGroups/${group.id}/relationships/builds`, {
      method: "POST",
      body: JSON.stringify({ data: [{ type: "builds", id: b.id }] }),
    });
    if (SUBMITTED.has(state)) {
      console.log(`${platform} build ${number}: in the group; already ${state}`);
      continue;
    }
    await api("/v1/betaAppReviewSubmissions", {
      method: "POST",
      body: JSON.stringify({
        data: { type: "betaAppReviewSubmissions", relationships: { build: { data: { type: "builds", id: b.id } } } },
      }),
    });
    console.log(`${platform} build ${number}: in the group, submitted for Beta App Review`);
  }
}

/** Opens the public group's link, capped at `limit` testers. */
async function publicLink(limit) {
  const app = await influxApp();
  const group = await publicGroup(app.id);
  if (!group) fail(`no group "${PUBLIC_GROUP}": run prepare first`);
  const updated = await api(`/v1/betaGroups/${group.id}`, {
    method: "PATCH",
    body: JSON.stringify({
      data: {
        type: "betaGroups",
        id: group.id,
        attributes: { publicLinkEnabled: true, publicLinkLimitEnabled: true, publicLinkLimit: limit },
      },
    }),
  });
  const a = updated.data.attributes;
  console.log(`group "${PUBLIC_GROUP}": public link ${a.publicLinkEnabled ? "on" : "off"}, ${a.publicLink ?? "no link yet"}, limit ${a.publicLinkLimit}`);
}

async function status() {
  const { product: ciProduct } = await product();
  for (const run of await runs(ciProduct.id, 3)) {
    console.log((await describe(run)).join("\n"));
    for (const b of await buildsOf(run)) console.log(`  ${buildLine(b)}`);
  }
}

/** The run with `number`, looked up once across every page of runs. */
async function runID(productID, number) {
  let next = `/v1/ciProducts/${productID}/buildRuns?limit=200&sort=-number`;
  while (next) {
    const page = await api(next);
    const found = page.data.find((r) => r.attributes.number === number);
    if (found) return found.id;
    next = page.links?.next?.replace(API, "");
  }
  fail(`no run ${number}`);
}

async function wait(number) {
  const { product: ciProduct } = await product();
  // Polled by ID, so newer runs can't push it out of sight.
  const id = await runID(ciProduct.id, number);
  for (;;) {
    const run = (await api(`/v1/ciBuildRuns/${id}`)).data;
    const a = run.attributes;
    if (a.executionProgress === "COMPLETE") {
      console.log((await describe(run)).join("\n"));
      if (a.completionStatus !== "SUCCEEDED") process.exit(1);
      // The builds then process in App Store Connect before testers get them.
      for (;;) {
        const builds = await buildsOf(run);
        const ready = builds.length > 0 && buildsReady(builds);
        const failed = buildsFailed(builds);
        if (ready || failed) {
          for (const b of builds) console.log(buildLine(b));
          process.exit(ready ? 0 : 1);
        }
        await new Promise((r) => setTimeout(r, POLL_SECONDS * 1000));
      }
    }
    await new Promise((r) => setTimeout(r, POLL_SECONDS * 1000));
  }
}

const USAGE = "usage: scripts/testflight.mjs start [branch] [--dry-run] [--anyway] | status | lane | external | texts [--premium] | prepare [--premium] | submit <build> <what-to-test file> | public-link <limit> | wait <run number> | preview-setup | preview-status | preview-builds | preview-wait <build> | preview-notes <build> <file> | next-build | builds | upload-wait <build>";
const [command, ...rest] = process.argv.slice(2);
const flags = rest.filter((r) => r.startsWith("-"));
const args = rest.filter((r) => !r.startsWith("-"));
// Anything unexpected is refused before any request: a mistyped --dry-run
// must not start a real build.
const allowedFlags = { start: ["--dry-run", "--anyway"], prepare: ["--premium"], texts: ["--premium"] }[command] ?? [];
const maxArgs = { start: 1, status: 0, lane: 0, external: 0, texts: 0, prepare: 0, submit: 2, "public-link": 1, wait: 1, "preview-setup": 0, "preview-status": 0, "preview-builds": 0, "preview-wait": 1, "preview-notes": 2, "next-build": 0, builds: 0, "upload-wait": 1 }[command];
const minArgs = { submit: 2, "public-link": 1, wait: 1, "preview-wait": 1, "preview-notes": 2, "upload-wait": 1 }[command] ?? 0;
if (maxArgs === undefined || args.length > maxArgs || args.length < minArgs || flags.some((f) => !allowedFlags.includes(f))) fail(USAGE);
switch (command) {
  case "start":
    await start(args[0] ?? "main", flags.includes("--dry-run"), flags.includes("--anyway"));
    break;
  case "lane":
    await lane();
    break;
  case "external":
    await external();
    break;
  case "status":
    await status();
    break;
  case "texts":
    texts(flags.includes("--premium"));
    break;
  case "prepare":
    await prepare(flags.includes("--premium"));
    break;
  case "submit":
    // A build made on the build machine has a dotted number.
    if (!parseBuild(args[0])) fail(USAGE);
    await submit(args[0], args[1]);
    break;
  case "public-link": {
    // TestFlight allows 1 to 10,000 testers per link.
    const limit = /^\d+$/.test(args[0]) ? Number(args[0]) : NaN;
    if (!(limit >= 1 && limit <= 10000)) fail(USAGE);
    await publicLink(limit);
    break;
  }
  case "preview-setup":
    await previewSetup();
    break;
  case "preview-status":
    await uploadedStatus(await previewApp());
    break;
  case "preview-builds":
    await previewBuilds(await previewApp());
    break;
  case "preview-wait":
    if (!/^\d+$/.test(args[0])) fail(USAGE);
    await uploadWait(await previewApp(), args[0]);
    break;
  case "preview-notes":
    if (!/^\d+$/.test(args[0])) fail(USAGE);
    await previewNotes(args[0], args[1]);
    break;
  case "next-build":
    await nextBuildNumber();
    break;
  case "builds":
    await uploadedStatus(await influxApp());
    break;
  case "upload-wait":
    if (!parseBuild(args[0])) fail(USAGE);
    await uploadWait(await influxApp(), args[0]);
    break;
  case "wait": {
    const number = /^\d+$/.test(args[0] ?? "") ? Number(args[0]) : NaN;
    if (!Number.isInteger(number)) fail(USAGE);
    await wait(number);
    break;
  }
}
