// Tests for scripts/build-number.mjs. Run: node --test scripts/test_build_number.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { buildCommits, compareBuilds, highestBuild, nextBuild, parseBuild, utcMinute } from "./build-number.mjs";

const NOW = new Date("2026-12-18T03:17:42Z");

test("a build number is one to three integers of at most 18 characters", () => {
  for (const good of ["0", "55", "55.2612180317", "1.2.3", "2612180317", "123456789012345678"]) {
    assert.notEqual(parseBuild(good), null, good);
  }
  for (const bad of ["", "55.", ".55", "55..1", "1.2.3.4", "55a", "55.1-beta", " 55", "1234567890123456789", "123456789.123456789"]) {
    assert.equal(parseBuild(bad), null, bad);
  }
  assert.equal(parseBuild(55), null);
  assert.equal(parseBuild(undefined), null);
});

test("build numbers compare by their integers, and a missing integer is zero", () => {
  assert.equal(compareBuilds("55", "55.0"), 0);
  assert.equal(compareBuilds("55", "55.0.0"), 0);
  assert.equal(compareBuilds("055", "55"), 0);
  assert.ok(compareBuilds("55.2612180317", "55") > 0);
  assert.ok(compareBuilds("55.2612180317", "56") < 0);
  assert.ok(compareBuilds("9", "10") < 0);
  assert.ok(compareBuilds("55.9", "55.10") < 0);
  assert.ok(compareBuilds("55.2612180318", "55.2612180317") > 0);
  assert.ok(compareBuilds("55.1.1", "55.1") > 0);
  // Past what a JavaScript number holds exactly.
  assert.ok(compareBuilds("1.9007199254740993", "1.9007199254740992") > 0);
  assert.throws(() => compareBuilds("55", "fifty"), /not a build number/);
});

test("the highest is by number, not by text or by position", () => {
  assert.equal(highestBuild(["9", "55", "54", "10"]), "55");
  assert.equal(highestBuild(["55", "55.2612180317", "54"]), "55.2612180317");
  assert.equal(highestBuild(["55.2612180317", "56"]), "56");
  assert.equal(highestBuild([]), undefined);
  assert.throws(() => highestBuild(["55", "?"]), /not a build number/);
});

test("the UTC minute is YYMMDDHHMM", () => {
  assert.equal(utcMinute(NOW), "2612180317");
  assert.equal(utcMinute(new Date("2027-01-02T00:05:00Z")), "2701020005");
  // A time given in another zone is still the UTC minute.
  assert.equal(utcMinute(new Date("2026-12-17T22:17:00-05:00")), "2612180317");
});

test("the first build made here is above Xcode Cloud's last and below its next", () => {
  const next = nextBuild(["53", "54", "55", "55"], NOW);
  assert.equal(next, "55.2612180317");
  assert.ok(compareBuilds(next, "55") > 0);
  assert.ok(compareBuilds(next, "56") < 0);
});

test("each later build is above the one before, under the same first integer", () => {
  const first = nextBuild(["55"], NOW);
  const second = nextBuild(["55", first], new Date(NOW.getTime() + 60_000));
  assert.equal(second, "55.2612180318");
  assert.ok(compareBuilds(second, first) > 0);
  assert.ok(compareBuilds(second, "56") < 0);
});

test("after Xcode Cloud builds again, the next build follows its number", () => {
  assert.equal(nextBuild(["55", "55.2612180317", "56"], NOW), "56.2612180317");
  assert.equal(nextBuild(["58", "55.2612180317"], NOW), "58.2612180317");
});

test("a number that would not be above the highest is refused", () => {
  // The same minute as the last build.
  assert.throws(() => nextBuild(["55", "55.2612180317"], NOW), /would not be above the highest in TestFlight, 55\.2612180317/);
  // A clock that went back.
  assert.throws(() => nextBuild(["55.2612180317"], new Date("2026-12-18T03:00:00Z")), /would not be above/);
});

test("nothing to start from, or a number too long to send, is refused", () => {
  assert.throws(() => nextBuild([], NOW), /no build of Influx/);
  // A minute-long first integer leaves no room for a second one.
  assert.throws(() => nextBuild(["2612180317"], NOW), /is not one App Store Connect takes/);
  assert.throws(() => nextBuild(["55", "main"], NOW), /not a build number/);
});

test("each Preview build is listed once, with the commit its What to Test names", () => {
  const build = (version, ...ids) => ({ attributes: { version }, relationships: { betaBuildLocalizations: { data: ids.map((id) => ({ id })) } } });
  const text = (id, whatsNew) => ({ type: "betaBuildLocalizations", id, attributes: { whatsNew } });
  const page = {
    data: [build("2612010001", "a"), build("2612010002", "b"), build("2612010002", "c"), build("2612010000"), build("2612010003", "d")],
    included: [
      text("a", "Influx Preview 0.4.0, from main at 1a2b3c4.\n\nNew in this build:\n- One."),
      text("b", null),
      text("c", "Influx Preview 0.4.0, from main at 2b3c4d5."),
      text("d", "Try the new icon, from main at 1a2b3c4 or so."),
    ],
  };
  assert.deepEqual(buildCommits(page), [
    { build: "2612010003", commit: undefined },
    { build: "2612010002", commit: "2b3c4d5" },
    { build: "2612010001", commit: "1a2b3c4" },
    { build: "2612010000", commit: undefined },
  ]);
  assert.deepEqual(buildCommits({ data: [] }), []);
});
