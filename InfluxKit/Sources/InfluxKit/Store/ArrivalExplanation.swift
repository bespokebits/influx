import Foundation
import GRDB

// Why a row's received time shows (#415). A row that came after its own
// time shows a second time, with an arrow: when it got to this device
// (#261, #282). In the late colour that time says something is out of the
// ordinary, so a tap on it says what, in plain sentences, from what this
// device recorded: the row's copies and history (ADR 0043) and, while the
// device shares its diagnostics, its refresh log (ADR 0044). It says only
// what those records hold, never a cause they don't show.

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
        /// Saved views' names by ID, for naming the line that held the row.
        public var viewNames: [String: String]

        public init(history: RowHistory?, refreshes: [RefreshEvent] = [], viewNames: [String: String] = [:]) {
            self.history = history
            self.refreshes = refreshes
            self.viewNames = viewNames
        }
    }

    /// The explanation of `row`'s received time; nil for a row that shows
    /// none. `time` writes a time as the row shows it, with its day.
    public static func make(_ row: TimelineRow, facts: Facts, time: (Date) -> String) -> ArrivalExplanation? {
        guard let received = row.receivedAt else { return nil }
        var paragraphs: [String] = []
        let history = facts.history
        let first = history?.copies.min { ($0.fetchedAt, $0.isShown ? 0 : 1) < ($1.fetchedAt, $1.isShown ? 0 : 1) }
        let firstSource = first.map { $0.sourceTitle ?? $0.sourceID }

        // What the times are.
        if row.hasUndatedBoost, !row.placedByRepost {
            paragraphs.append("Written \(time(row.shownDate)). Boosted by \(boosters(row)), through a Sammy feed that didn't say when. \(firstGot(row, received)) first got the post itself at \(time(received)), before the repost.")
        } else if row.hasUndatedBoost {
            paragraphs.append("Written \(time(row.shownDate)). Boosted by \(boosters(row)).")
            paragraphs.append("\(firstSource.map { "\($0) is a" } ?? "This came from a") Sammy feed. It didn't say when this post was reposted, so Influx can't show when it was boosted. It shows when \(firstGot(row, received).lowercased()) first got the repost instead: \(time(received)).")
        } else if !row.boostedBy.isEmpty, let boosted = row.boostedAt {
            paragraphs.append("Written \(time(row.shownDate)), and boosted by \(boosters(row)) at \(time(boosted)). \(arrival(row, received, time: time))")
        } else if let served = row.servedAt {
            paragraphs.append("Written \(time(row.shownDate)). Influx Cloud first stored it at \(time(served)), more than one of its feed checks later. Its time on every device is when Influx Cloud stored it.")
        } else {
            paragraphs.append("Written \(time(row.shownDate)). \(arrival(row, received, time: time))")
        }

        // Where it came from, and this device's check before.
        if let first, row.servedAt == nil {
            let placed = history?.events.first { $0.kind == .placed }
            var sentence = "It came from \(firstSource ?? first.sourceID)"
            if let via = placed?.via, placed?.sourceID == first.sourceID { sentence += viaPhrase(via) }
            paragraphs.append(sentence + ".")
            if let previous = previousCheck(before: first.fetchedAt, of: first.sourceID, in: facts.refreshes) {
                paragraphs.append("This device's check of that source before that ended at \(time(previous)) and didn't bring it. So the source first offered it to this device between \(time(previous)) and \(time(first.fetchedAt)).")
            }
        }

        // Where it was put, and why there.
        paragraphs += placement(row, history: history, facts: facts, time: time)

        // Why the colour.
        if row.isLate {
            paragraphs.append("The time after the arrow is yellow because the post got here at least a minute after its own time, and Influx put it lower in the timeline than that time.")
        } else {
            paragraphs.append("The time after the arrow isn't yellow: a repost coming in after its post is expected.")
        }
        let title = row.isLate ? "Why is this time yellow?" : "Why this time?"
        return ArrivalExplanation(title: title, paragraphs: paragraphs)
    }

    /// The text to copy or read aloud: the title, then each paragraph.
    public var text: String {
        ([title] + paragraphs).joined(separator: "\n\n")
    }

    /// "This device", or "Another of your devices" when one got the row
    /// first (#419).
    private static func firstGot(_ row: TimelineRow, _ received: Date) -> String {
        row.arrivedElsewhereAt == received ? "Another of your devices" : "This device"
    }

    /// Which device first got the row, and when (#419).
    private static func arrival(_ row: TimelineRow, _ received: Date, time: (Date) -> String) -> String {
        guard row.arrivedElsewhereAt == received, let fetched = row.fetchedAt else {
            return "This device first got it at \(time(received))."
        }
        return "Another of your devices first got it at \(time(received)), and shared where it put it through iCloud. This device first got it at \(time(fetched)). The time after the arrow is the first, the same on each device."
    }

    private static func boosters(_ row: TimelineRow) -> String {
        switch row.boostedBy.count {
        case 0: "no one"
        case 1: row.boostedBy[0]
        case 2: "\(row.boostedBy[0]) and \(row.boostedBy[1])"
        default: "\(row.boostedBy[0]) and \(row.boostedBy.count - 1) others"
        }
    }

    private static func viaPhrase(_ via: RowEvent.Via) -> String {
        switch via {
        case .firstFetch: ", the first time this device fetched that source"
        case .refresh: ", in a check for new posts"
        case .olderPage: ", while loading older posts"
        case .stream: ", through its live stream"
        case .bookmarks: ", with your bookmarks"
        case .direct: ""
        case .server: ", through Influx Cloud"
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

    private static func placement(_ row: TimelineRow, history: RowHistory?, facts: Facts, time: (Date) -> String) -> [String] {
        var paragraphs: [String] = []
        // A row stored before the history was kept can still have later
        // events, such as a copy joining it, but never its placing.
        if let placed = history?.events.first(where: { $0.kind == .placed }) {
            switch placed.how {
            case .belowLine:
                if let lineDate = placed.lineDate {
                    paragraphs.append("By then you had read past its time: \(lineName(placed, facts: facts)) was at \(time(lineDate)). Influx never puts a new post above where you have read, so it put this post just below that point, out of time order.")
                } else {
                    paragraphs.append("By then you had read past its time. Influx never puts a new post above where you have read, so it put this post below that point, out of time order.")
                }
            case .iCloud:
                paragraphs.append("Another of your devices had already placed this post, and this device used that place, from iCloud: \(time(placed.sortDate)).")
            case .server:
                paragraphs.append("Influx put it where Influx Cloud stored it, the same place on every device.")
            case .belowScreen:
                paragraphs.append("Influx Cloud had stored it at or above the last post on your screen, so Influx put it just below that post instead, on this device only.")
            case .relisted, .ownTime, nil:
                paragraphs.append("Influx put it at its own time, \(time(placed.sortDate)).")
            }
        } else {
            paragraphs.append("This device has no record of how it placed this post: it was stored before Influx kept that record.")
        }
        for moved in history?.events ?? [] where moved.kind == .moved {
            let from = moved.previous.map { " from \(time($0))" } ?? ""
            paragraphs.append("At \(time(moved.at)), a place from another of your devices won through iCloud, and the post moved\(from) to \(time(moved.sortDate)).")
        }
        return paragraphs
    }

    /// "your last-read line in All", and so on.
    private static func lineName(_ event: RowEvent, facts: Facts) -> String {
        let point = switch PlacementLine.Bound.Kind(rawValue: event.lineBound ?? "") {
        case .marker: "your last-read line"
        case .place: "your reading place"
        case .screen: "the last post on your screen"
        case nil: "where you had read to"
        }
        let view = switch event.lineView {
        case SavedView.allID?: "All"
        case SavedView.bookmarksID?: "Bookmarks"
        case let id?: facts.viewNames[id] ?? "a saved view"
        case nil: nil as String?
        }
        return view.map { "\(point) in \($0)" } ?? point
    }
}

extension InfluxStore {
    /// What this device knows about `row` for its explanation: its
    /// history, the refreshes of the source its first copy came from, and
    /// the saved views' names.
    public func arrivalFacts(for row: TimelineRow) async -> ArrivalExplanation.Facts {
        let history = try? await rowHistory(mergeKey: row.mergeKey, shownItemID: row.id)
        var refreshes: [RefreshEvent] = []
        if let first = history?.copies.min(by: { $0.fetchedAt < $1.fetchedAt }) {
            refreshes = ((try? await refreshEvents(since: first.fetchedAt.addingTimeInterval(-RefreshLog.keptFor))) ?? [])
                .filter { $0.sourceID == first.sourceID && $0.at <= first.fetchedAt.addingTimeInterval(60) }
        }
        let names = ((try? await savedViews()) ?? []).map { ($0.id, $0.name) }
        return ArrivalExplanation.Facts(history: history, refreshes: refreshes,
                                        viewNames: Dictionary(names, uniquingKeysWith: { first, _ in first }))
    }
}
