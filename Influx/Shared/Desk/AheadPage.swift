// What the reading pane shows with nothing open (ADR 0059): how much lies
// ahead of the reader's place in the view, and the articles among it, in
// timeline order. Any of them opens here.
import SwiftUI
import InfluxKit

struct AheadPage: View {
    let desk: Desk
    let viewName: String

    /// The most articles listed before "more further down".
    private static let listed = 12

    var body: some View {
        let ahead = desk.tally.ahead
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(Date.now, format: .dateTime.weekday(.wide).month(.wide).day())
                    .textCase(.uppercase)
                    .font(.system(size: 13, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                Text(ahead.total == 0 ? "You're up to date" : "Ahead of your place")
                    .font(.system(size: 40, weight: .semibold, design: .serif))
                    .padding(.top, 10)
                    .accessibilityAddTraits(.isHeader)
                Text(Self.summary(ahead, viewName: viewName))
                    .font(.system(size: 19, design: .serif))
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
                    .accessibilityIdentifier("ahead-summary")
                if !ahead.articles.isEmpty {
                    Text("Articles ahead, in timeline order")
                        .textCase(.uppercase)
                        .font(.system(size: 12, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                        .padding(.top, 30)
                        .padding(.bottom, 8)
                    rule
                    ForEach(ahead.articles.prefix(Self.listed), id: \.mergeKey) { row in
                        AheadRow(row: row) { desk.read(row) }
                        rule
                    }
                    let further = ahead.articleCount - min(ahead.articles.count, Self.listed)
                    if further > 0 {
                        HStack(spacing: 18) {
                            Text("+\(further)").font(.system(size: 14, weight: .semibold))
                            Text("more further down").font(.system(size: 14))
                        }
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                        .padding(.vertical, 14)
                        rule
                    }
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 56)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity)
        }
        // A container, so the controls inside keep their own identifiers.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ahead-page")
    }

    private var rule: some View {
        Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1)
    }

    /// "46 posts, 7 articles and 2 late arrivals since you stopped at
    /// 3:40 PM."
    static func summary(_ ahead: AheadSummary, viewName: String) -> String {
        guard ahead.total > 0 else {
            return "Nothing is ahead of your place in \(viewName). New posts will show here as they arrive."
        }
        var parts: [String] = []
        if ahead.posts > 0 { parts.append(count(ahead.posts, "post")) }
        if ahead.articleCount > 0 { parts.append(count(ahead.articleCount, "article")) }
        if ahead.lateArrivals > 0 { parts.append(count(ahead.lateArrivals, "late arrival")) }
        let list = parts.count > 1 ? parts.dropLast().joined(separator: ", ") + " and " + parts.last! : parts.joined()
        let since = ahead.stoppedAt.map { " since you stopped at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
        return "\(list)\(since). Nothing is open; choose any row to read it here."
    }

    private static func count(_ n: Int, _ noun: String) -> String {
        "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")"
    }
}

/// One article ahead: its time, its headline and its source.
private struct AheadRow: View {
    let row: TimelineRow
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Text(row.shownDate, format: .dateTime.hour().minute())
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .frame(width: 64, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title ?? row.sourceTitle)
                        .font(.system(size: 19, weight: .semibold, design: .serif))
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(Color.paint(Broadsheet.ink))
                    HStack(spacing: 6) {
                        Circle().fill(Color.paint(Broadsheet.sourceColor(row.colorIndex))).frame(width: 7, height: 7)
                        Text(row.sourceTitle)
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .hoverEffect(.highlight)
        #endif
        .accessibilityIdentifier("ahead-article")
    }
}
