// Tests for scripts/xcode-cloud-lane.mjs. Run: node --test scripts/test_xcode_cloud_lane.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { STALLED_AFTER_MS, unfinished } from "./xcode-cloud-lane.mjs";

// Just after the fixtures' runs, so none has gone on long.
const NOW = Date.parse("2026-01-01T00:30:00Z");

const complete = (number) => ({
  number,
  executionProgress: "COMPLETE",
  startedDate: "2026-01-01T00:00:10Z",
  finishedDate: "2026-01-01T00:20:00Z",
});
const pending = (number) => ({ number, executionProgress: "PENDING", startedDate: null });
const running = (number) => ({ number, executionProgress: "RUNNING", startedDate: "2026-01-01T00:00:10Z" });

test("a run that never started is passed over once a later run started", () => {
  const runs = [complete(790), complete(789), pending(788), complete(787), complete(786)];
  assert.deepEqual(unfinished(runs, NOW), [{ number: 788, progress: "PENDING", passedOver: true, stalled: false }]);
});

test("a later run that is still running passes it over too, and holds the lane itself", () => {
  assert.deepEqual(unfinished([running(12), pending(11), complete(10)], NOW), [
    { number: 12, progress: "RUNNING", passedOver: false, stalled: false },
    { number: 11, progress: "PENDING", passedOver: true, stalled: false },
  ]);
});

test("a new run that hasn't started yet holds the lane", () => {
  assert.deepEqual(unfinished([pending(26), complete(25), complete(24)], NOW), [
    { number: 26, progress: "PENDING", passedOver: false, stalled: false },
  ]);
});

test("a run waiting behind an older one that is running holds the lane", () => {
  assert.deepEqual(unfinished([pending(31), running(30)], NOW), [
    { number: 31, progress: "PENDING", passedOver: false, stalled: false },
    { number: 30, progress: "RUNNING", passedOver: false, stalled: false },
  ]);
});

test("a run that started and isn't complete holds the lane, whatever came after", () => {
  assert.deepEqual(unfinished([complete(42), running(41)], NOW), [
    { number: 41, progress: "RUNNING", passedOver: false, stalled: false },
  ]);
});

test("a product with every run complete, or none, has nothing unfinished", () => {
  assert.deepEqual(unfinished([complete(3), complete(2)], NOW), []);
  assert.deepEqual(unfinished([], NOW), []);
});

test("a first run that hasn't started holds the lane", () => {
  assert.deepEqual(unfinished([pending(1)], NOW), [{ number: 1, progress: "PENDING", passedOver: false, stalled: false }]);
});

const at = (minutes) => new Date(Date.parse("2026-01-01T00:00:00Z") + minutes * 60_000).toISOString();
const ran = (number, start, end) => ({ number, executionProgress: "COMPLETE", startedDate: at(start), finishedDate: at(end) });
const runningSince = (number, start) => ({ number, executionProgress: "RUNNING", startedDate: at(start) });
const minutes = (m) => Date.parse(at(m));

test("a run still marked running long after a later run finished is stalled and holds nothing", () => {
  // Xcode Cloud lost 947: 948 started after it and finished in 28 minutes.
  const runs = [ran(948, 1, 29), runningSince(947, 0), ran(946, -40, -10)];
  assert.deepEqual(unfinished(runs, minutes(120)), [
    { number: 947, progress: "RUNNING", passedOver: false, stalled: true },
  ]);
});

test("a long run still holds the lane until it passes the stall limit", () => {
  const runs = [ran(948, 1, 29), runningSince(947, 0)];
  const limit = STALLED_AFTER_MS / 60_000;
  assert.equal(unfinished(runs, minutes(limit))[0].stalled, false);
  assert.equal(unfinished(runs, minutes(limit + 1))[0].stalled, true);
});

test("a long run with no later finished run holds the lane", () => {
  // Only earlier runs finished, or the later one is still going.
  assert.equal(unfinished([runningSince(50, 0), ran(49, -40, -10)], minutes(600))[0].stalled, false);
  const later = unfinished([runningSince(51, 5), runningSince(50, 0)], minutes(600));
  assert.deepEqual(later.map((r) => r.stalled), [false, false]);
});

test("a later run that started at the same moment doesn't stall it", () => {
  assert.equal(unfinished([ran(61, 0, 20), runningSince(60, 0)], minutes(600))[0].stalled, false);
});
