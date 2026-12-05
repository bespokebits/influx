// Tests for scripts/xcode-cloud-lane.mjs. Run: node --test scripts/test_xcode_cloud_lane.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { unfinished } from "./xcode-cloud-lane.mjs";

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
  assert.deepEqual(unfinished(runs), [{ number: 788, progress: "PENDING", passedOver: true }]);
});

test("a later run that is still running passes it over too, and holds the lane itself", () => {
  assert.deepEqual(unfinished([running(12), pending(11), complete(10)]), [
    { number: 12, progress: "RUNNING", passedOver: false },
    { number: 11, progress: "PENDING", passedOver: true },
  ]);
});

test("a new run that hasn't started yet holds the lane", () => {
  assert.deepEqual(unfinished([pending(26), complete(25), complete(24)]), [
    { number: 26, progress: "PENDING", passedOver: false },
  ]);
});

test("a run waiting behind an older one that is running holds the lane", () => {
  assert.deepEqual(unfinished([pending(31), running(30)]), [
    { number: 31, progress: "PENDING", passedOver: false },
    { number: 30, progress: "RUNNING", passedOver: false },
  ]);
});

test("a run that started and isn't complete holds the lane, whatever came after", () => {
  assert.deepEqual(unfinished([complete(42), running(41)]), [
    { number: 41, progress: "RUNNING", passedOver: false },
  ]);
});

test("a product with every run complete, or none, has nothing unfinished", () => {
  assert.deepEqual(unfinished([complete(3), complete(2)]), []);
  assert.deepEqual(unfinished([]), []);
});

test("a first run that hasn't started holds the lane", () => {
  assert.deepEqual(unfinished([pending(1)]), [{ number: 1, progress: "PENDING", passedOver: false }]);
});
