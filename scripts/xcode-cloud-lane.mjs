// Which Xcode Cloud runs hold the account's one build lane, for
// scripts/testflight.mjs (its header says why `start` asks).

/**
 * The runs of one product that aren't complete, from the attributes of its
 * newest runs, and whether the lane passed each one over.
 *
 * A run can stay `PENDING` for good: it was created, never started, and
 * later runs of its product started and finished after it. Such a run holds
 * nothing, so it is marked `passedOver` and `start` doesn't count it. A run
 * that started, or one with no started run after it, holds the lane.
 */
export function unfinished(runs) {
  const started = runs.filter((r) => r.startedDate).map((r) => r.number);
  const newestStarted = started.length ? Math.max(...started) : -Infinity;
  return runs
    .filter((r) => r.executionProgress !== "COMPLETE")
    .map((r) => ({
      number: r.number,
      progress: r.executionProgress,
      passedOver: !r.startedDate && r.number < newestStarted,
    }));
}
