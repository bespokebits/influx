import SwiftUI

/// Each row owns both answers, including the order VoiceOver reads them in.
struct CloudComparisonSheet: View {
    struct Row: Identifiable {
        let topic: String
        let influx: String
        let premium: String
        var id: String { topic }
        var spoken: String { "\(topic). Influx. \(influx) Influx Premium. \(premium)" }
    }

    static let rows = [
        Row(topic: "Timeline sync across devices",
            influx: "About 2 seconds to 5 minutes, through iCloud.",
            premium: "About 1 to 3 seconds, through Influx Cloud Server."),
        Row(topic: "RSS feeds",
            influx: "Every device checks independently. Articles can be missed if a feed drops them before one of your devices checks.",
            premium: "Our Influx Cloud Server checks most feeds around the clock. Your devices pick up new articles from it."),
        Row(topic: "Social media posts",
            influx: "Your Bluesky and Mastodon session tokens stay on each device.",
            premium: "Your Bluesky and Mastodon session tokens stay on each device.\n\nOur Influx Cloud Server keeps your place in step, which helps keep posts you've passed from coming back as new on another device."),
        Row(topic: "Privacy",
            influx: "iCloud encrypts your data in transit and at rest.",
            premium: "iCloud encrypts your data in transit and at rest.\n\nYour place and a record of which posts you've passed are encrypted on your device before they reach our server. We can't read them.\n\nOur server can read the feed addresses it checks, their articles, your subscription status and the ID Apple gives us for your account, because it needs them to work.\n\nIt never gets your social posts or your social sign-ins."),
    ]

    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .body) private var minimumColumn: CGFloat = 140

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let width = geometry.size.width - 40
                let stacked = width < 2 * minimumColumn + 16
                let topicWidth: CGFloat = width >= 4 * minimumColumn + 32 ? width * 0.22 : 0
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !stacked {
                            HStack(spacing: 16) {
                                if topicWidth > 0 {
                                    Color.clear.frame(width: topicWidth, height: 1)
                                }
                                heading("Influx")
                                heading("Influx Premium")
                            }
                            .padding(.bottom, 12)
                            .accessibilityHidden(true)
                        }
                        ForEach(Self.rows) { row in
                            Divider().overlay(Color.paint(Broadsheet.rule))
                            HStack(alignment: .firstTextBaseline, spacing: 16) {
                                if topicWidth > 0 {
                                    Text(row.topic).bold().frame(width: topicWidth, alignment: .leading)
                                }
                                VStack(alignment: .leading, spacing: 10) {
                                    if topicWidth == 0 { Text(row.topic).bold() }
                                    if stacked {
                                        heading("Influx")
                                        Text(row.influx)
                                        heading("Influx Premium")
                                        Text(row.premium)
                                    } else {
                                        HStack(alignment: .top, spacing: 16) {
                                            Text(row.influx).frame(maxWidth: .infinity, alignment: .leading)
                                            Text(row.premium).frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 16)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(row.spoken))
                        }
                    }
                    .padding(20)
                }
                .accessibilityIdentifier("cloud-comparison")
            }
            .foregroundStyle(Color.paint(Broadsheet.ink))
            .background(Color.paint(Broadsheet.paper))
            .paperBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .buttonStyle(BarButtonStyle(confirms: true))
                        .accessibilityIdentifier("compare-done")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationBackground(Color.paint(Broadsheet.paper))
        .tint(Color.paint(Broadsheet.ink))
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 800, minHeight: 400, idealHeight: 620)
        #endif
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(.headline, design: .serif))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
