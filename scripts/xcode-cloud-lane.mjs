// Which Xcode Cloud runs hold the account's one build lane, for
// scripts/testflight.mjs (its header says why `start` asks).

/**
 * How long a run may go on before a later run's finish marks it stalled.
 * A normal run of any of the account's products takes under 30 minutes.
 */
export const STALLED_AFTER_MS = 90 * 60 * 1000;

/**
 * The runs of one product that aren't complete, from the attributes of its
 * newest runs, and whether each one holds the lane.
 *
 * A run can stay `PENDING` for good: it was created, never started, and
 * later runs of its product started and finished after it. Such a run holds
 * nothing, so it is marked `passedOver` and `start` doesn't count it.
 *
 * A run can also stay `RUNNING` for good: Xcode Cloud lost it, and later
 * runs of its product started after it and finished. When a run started
 * over `STALLED_AFTER_MS` ago and a run of its product that started after
 * it is complete, it is marked `stalled` and `start` doesn't count it
 * either. Any other run that started, or one with no started run after it,
 * holds the lane.
 */
export function unfinished(runs, now = Date.now()) {
  const started = runs.filter((r) => r.startedDate).map((r) => r.number);
  const newestStarted = started.length ? Math.max(...started) : -Infinity;
  const time = (date) => (date ? Date.parse(date) : NaN);
  const stalled = (r) =>
    r.executionProgress !== "PENDING" &&
    now - time(r.startedDate) > STALLED_AFTER_MS &&
    runs.some((later) => later.executionProgress === "COMPLETE" && time(later.startedDate) > time(r.startedDate));
  return runs
    .filter((r) => r.executionProgress !== "COMPLETE")
    .map((r) => ({
      number: r.number,
      progress: r.executionProgress,
      passedOver: !r.startedDate && r.number < newestStarted,
      stalled: Boolean(r.startedDate) && stalled(r),
    }));
}
