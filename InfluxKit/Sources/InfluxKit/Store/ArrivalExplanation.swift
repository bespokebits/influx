import Foundation

// Why a row's received time shows (#415). A row that came after its own
// time shows a second time, with an arrow: when it got to this device
// (#261, #282). In the late colour that time says something is out of the
// ordinary, so a tap on it says what, in a few short plain sentences, from
// what this device recorded: the row's copies and history (ADR 0043) and,
// while the device keeps its refresh log (ADR 0044), the checks of its
// source. It says only what those records hold, never a cause they don't
// show, and leaves the records themselves to Row Details.

/// The plain-language account of one row's received time.
public struct ArrivalExplanation: Sendable, Hashable {
    /// The question it answers, as the sheet's title.
    public var title: String
    /// Short paragraphs, in reading order.
    public var paragraphs: [String]

    /// What the device knows about a row, gathered for an explanation.
    public struct Facts: Sendable, Hashable {
        public var history: RowHistory?
        /// The refreshes of the source that brought the row's first copy,
        /// oldest first. Empty while the refresh log isn't kept.
        public var refreshes: [RefreshEvent]

        public init(history: RowHistory?, refreshes: [RefreshEvent] = []) {
            self.history = history
            self.refreshes = refreshes
        }
    }

    /// A gap between two checks of a source longer than this is worth
    /// naming: more than twice the slowest a signed-in account's source is
    /// checked while the app runs (`RefreshCadence.slow`, and longer for a
    /// Sammy feed).
    static func longGap(of sourceID: String) -> TimeInterval {
        2 * (sourceID.hasPrefix("sammy:") ? RefreshCadence.sammyOffScreen : RefreshCadence.slow)
    }

    /// The explanation of `row`'s received time; nil for a row that shows
    /// none. `device` names this device in a sentence ("this Mac"), and
    /// `time` writes a time as the row shows it.
    public static func make(_ row: TimelineRow, facts: Facts, device: String = "this device",
                            time: (Date) -> String) -> ArrivalExplanation? {
        guard let received = row.receivedAt else { return nil }
        let history = facts.history
        let first = history?.copies.min { ($0.fetchedAt, $0.isShown ? 0 : 1) < ($1.fetchedAt, $1.isShown ? 0 : 1) }
        var paragraphs = [when(row, received, device: device, time: time)]
        if let first, row.servedAt == nil,
           let reason = why(row, source: first.sourceTitle ?? first.sourceID, sourceID: first.sourceID,
                         fetchedAt: first.fetchedAt, refreshes: facts.refreshes, device: device, time: time) {
            paragraphs.append(reason)
        }
        paragraphs += placement(history, time: time)
        let title = row.isLate ? "Why is this time yellow?" : "Why this time?"
        return ArrivalExplanation(title: title, paragraphs: paragraphs)
    }

    /// The text to copy or read aloud: the title, then each paragraph.
    public var text: String {
        ([title] + paragraphs).joined(separator: "\n\n")
    }

    /// When the post was written, and when it got here.
    private static func when(_ row: TimelineRow, _ received: Date, device: String, time: (Date) -> String) -> String {
        capitalized(sentence(row, received, device: device, time: time))
    }

    private static func sentence(_ row: TimelineRow, _ received: Date, device: String, time: (Date) -> String) -> String {
        let late = row.isLate ? "It arrived late: " : ""
        let elsewhere = row.arrivedElsewhereAt == received
        let reached = elsewhere ? "reached another of your devices at \(time(received)), the time all of them show"
            : "reached \(device) at \(time(received))"
        if row.hasUndatedBoost, !row.placedByRepost {
            return late + "posted \(time(row.shownDate)), \(reached). \(boosters(row)) reposted it after."
        }
        if row.hasUndatedBoost {
            return "Posted \(time(row.shownDate)) and reposted by \(boosters(row)). The feed didn't say when, so this shows when the repost \(reached)."
        }
        if !row.boostedBy.isEmpty, let boosted = row.boostedAt {
            return late + "posted \(time(row.shownDate)), boosted by \(boosters(row)) at \(time(boosted)), \(reached)."
        }
        if let served = row.servedAt {
            return late + "posted \(time(row.shownDate)), reached Influx Premium at \(time(served)). That's the time all your devices show."
        }
        return late + "posted \(time(row.shownDate)), \(reached)."
    }

    /// Why it got here when it did, from this device's checks of `source`:
    /// the source didn't have it yet, or no check ran for a long while, or
    /// checks failed. Nil when the log shows none of those.
    static func why(_ row: TimelineRow, source: String, sourceID: String, fetchedAt: Date,
                    refreshes: [RefreshEvent], device: String, time: (Date) -> String) -> String? {
        guard let previous = previousCheck(before: fetchedAt, of: sourceID, in: refreshes) else { return nil }
        let failed = refreshes
            .filter { $0.sourceID == sourceID && $0.outcome == "failed" && $0.direction != .older && $0.at > previous && $0.at < fetchedAt }
            .map(\.startedAt)
            .sorted()
        let ownTime = row.boostedAt ?? row.shownDate
        let gapEnd = failed.first ?? fetchedAt
        var sentences: [String] = []
        var namedGap = false
        if previous >= ownTime {
            sentences.append("\(source) didn't have it yet when \(device) checked at \(time(previous)).")
        } else if gapEnd.timeIntervalSince(previous) > longGap(of: sourceID) {
            sentences.append("\(capitalized(device)) didn't check \(source) between \(time(previous)) and \(time(gapEnd)).")
            namedGap = true
        }
        if let firstFailure = failed.first {
            switch (namedGap, failed.count) {
            case (true, 1): sentences.append("That check failed, and the next one brought it at \(time(fetchedAt)).")
            case (true, _): sentences.append("Checks failed from then until one brought it at \(time(fetchedAt)).")
            case (false, 1): sentences.append("A check of \(source) at \(time(firstFailure)) failed, and the next one brought it at \(time(fetchedAt)).")
            case (false, _): sentences.append("Checks of \(source) failed from \(time(firstFailure)) until one brought it at \(time(fetchedAt)).")
            }
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    /// Where it was put, when that wasn't its own time, and any move since.
    private static func placement(_ history: RowHistory?, time: (Date) -> String) -> [String] {
        var paragraphs: [String] = []
        switch history?.events.first(where: { $0.kind == .placed })?.how {
        case .belowLine:
            paragraphs.append("You had already read past that time, so it's placed just below where you were reading, where you won't miss it.")
        case .belowScreen:
            paragraphs.append("It's placed just below what was on your screen, where you won't miss it.")
        case .iCloud:
            paragraphs.append("Another of your devices placed it first, so it's in the same spot here.")
        case .server:
            paragraphs.append("It's in the same spot on all your devices.")
        case .relisted, .ownTime, nil:
            break
        }
        for moved in history?.events ?? [] where moved.kind == .moved {
            paragraphs.append("At \(time(moved.at)) it moved to match another of your devices.")
        }
        return paragraphs
    }

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    private static func boosters(_ row: TimelineRow) -> String {
        switch row.boostedBy.count {
        case 0: "no one"
        case 1: row.boostedBy[0]
        case 2: "\(row.boostedBy[0]) and \(row.boostedBy[1])"
        default: "\(row.boostedBy[0]) and \(row.boostedBy.count - 1) others"
        }
    }

    /// The end of the last check of `sourceID` that fetched before
    /// `fetchedAt`, from the refresh log.
    static func previousCheck(before fetchedAt: Date, of sourceID: String, in refreshes: [RefreshEvent]) -> Date? {
        refreshes
            .filter { $0.sourceID == sourceID && $0.outcome == "fetched" && $0.direction != .older && $0.at < fetchedAt }
            .map(\.at)
            .max()
    }
}

extension InfluxStore {
    /// What this device knows about `row` for its explanation: its
    /// history, and the refreshes of the source its first copy came from.
    public func arrivalFacts(for row: TimelineRow) async -> ArrivalExplanation.Facts {
        let history = try? await rowHistory(mergeKey: row.mergeKey, shownItemID: row.id)
        var refreshes: [RefreshEvent] = []
        if let first = history?.copies.min(by: { $0.fetchedAt < $1.fetchedAt }) {
            refreshes = ((try? await refreshEvents(since: first.fetchedAt.addingTimeInterval(-RefreshLog.keptFor))) ?? [])
                .filter { $0.sourceID == first.sourceID && $0.at <= first.fetchedAt.addingTimeInterval(60) }
        }
        return ArrivalExplanation.Facts(history: history, refreshes: refreshes)
    }
}
