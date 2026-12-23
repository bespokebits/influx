// Build numbers for the builds of Influx that the build machine makes
// (scripts/influx-testflight.sh), and how any two build numbers compare.
//
// Apple's rules for a build number (CFBundleVersion): one to three integers
// separated by periods, digits and periods only, at most 18 characters. A
// missing integer counts as zero, so 55 is 55.0.0. App Store Connect takes
// a build only when its number is above the last one it was sent.
//
// Xcode Cloud numbers Influx's builds 1, 2, 3 …. A build made on the build
// machine takes the first integer of the highest build TestFlight has and
// the UTC minute, such as 55.2612180317. That is above 55, so it installs
// over build 55; each later build is above the one before; and it is below
// 56, so Xcode Cloud's next build is still above them all. Once TestFlight
// has 56, the next build made here is 56.<minute>, with nothing to set
// anywhere. scripts/local-device-build.sh numbers its development builds of
// Influx the same way, so the two kinds share one order.

/** App Store Connect refuses a longer build number. */
export const MAX_LENGTH = 18;

/** A build number's integers, or null when the text isn't a build number. */
export function parseBuild(text) {
  if (typeof text !== "string" || text.length > MAX_LENGTH || !/^\d+(\.\d+){0,2}$/.test(text)) return null;
  return text.split(".").map(BigInt);
}

function parts(text) {
  const parsed = parseBuild(text);
  if (!parsed) throw new Error(`"${text}" is not a build number`);
  return parsed;
}

/** Below zero when `a` is the lower build number, zero when they are the same number (55 and 55.0), above zero otherwise. */
export function compareBuilds(a, b) {
  const [x, y] = [parts(a), parts(b)];
  for (let i = 0; i < 3; i++) {
    const [p, q] = [x[i] ?? 0n, y[i] ?? 0n];
    if (p !== q) return p < q ? -1 : 1;
  }
  return 0;
}

/** The highest of `numbers`, or undefined when there are none. */
export function highestBuild(numbers) {
  return numbers.reduce((highest, n) => (highest === undefined || compareBuilds(n, highest) > 0 ? n : highest), undefined);
}

/** The UTC minute as YYMMDDHHMM, which is also Influx Preview's whole build number. */
export function utcMinute(date) {
  return date.toISOString().replace(/^\d\d(\d\d)-(\d\d)-(\d\d)T(\d\d):(\d\d).*$/, "$1$2$3$4$5");
}

/**
 * The number for a build of Influx made at `now`, given every build number
 * TestFlight has for it. Throws when there is nothing to start from, and
 * when the number would not be above the highest one: a second build in the
 * same minute, or a clock that went back.
 */
export function nextBuild(existing, now = new Date()) {
  const highest = highestBuild(existing);
  if (highest === undefined) throw new Error("TestFlight has no build of Influx to number the next one from");
  const next = `${parts(highest)[0]}.${utcMinute(now)}`;
  if (!parseBuild(next)) throw new Error(`the next build number, ${next}, is not one App Store Connect takes (the highest is ${highest})`);
  if (compareBuilds(next, highest) <= 0) throw new Error(`the next build number, ${next}, would not be above the highest in TestFlight, ${highest}; try again in a minute`);
  return next;
}

/** The build numbers in an App Store Connect page of builds that includes
 *  their betaBuildLocalizations, highest first, each with the commit of main
 *  that its What to Test names ("Influx Preview 0.4.0, from main at 1a2b3c4.",
 *  written by scripts/ship.sh), or without one. Both platforms' builds of a
 *  number are one entry. */
export function buildCommits(page) {
  const notes = new Map((page.included ?? []).filter((i) => i.type === "betaBuildLocalizations").map((i) => [i.id, i.attributes.whatsNew ?? ""]));
  const commits = new Map();
  for (const b of page.data) {
    const text = (b.relationships?.betaBuildLocalizations?.data ?? []).map((l) => notes.get(l.id) ?? "");
    const commit = text.map((t) => /^Influx Preview [0-9.]+, from main at ([0-9a-f]{7,40})\.$/m.exec(t)?.[1]).find(Boolean);
    const number = b.attributes.version;
    commits.set(number, commits.get(number) ?? commit);
  }
  return [...commits].map(([build, commit]) => ({ build, commit })).sort((a, b) => compareBuilds(b.build, a.build));
}
