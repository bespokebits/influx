import SwiftUI
import InfluxKit

/// Names a feed that has failed for more than a day and opens Settings
/// on tap. Stays over the timeline until the feed fetches or is removed.
struct FailingFeedsNotice: View {
    let feeds: Feeds
    let open: () -> Void

    var body: some View {
        let failing = feeds.failing
        if !failing.isEmpty {
            Button(action: open) {
                Label(Self.text(failing, states: feeds.states), systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .lineLimit(1)
            }
            .buttonStyle(PillButtonStyle(filled: true))
            .accessibilityIdentifier("failing-feeds-notice")
        }
    }

    /// "Six Colors hasn’t updated since Oct 27", or for several, how many
    /// and since when the first stopped.
    nonisolated static func text(_ failing: [Source], states: [String: SourceFetchState]) -> String {
        let since = failing.first.flatMap { states[$0.id]?.problemSince }
            .map { " since \($0.formatted(.dateTime.month(.abbreviated).day()))" } ?? ""
        if failing.count == 1, let feed = failing.first {
            return "\(feed.displayTitle) hasn’t updated\(since)"
        }
        return "\(failing.count) feeds haven’t updated\(since)"
    }
}
