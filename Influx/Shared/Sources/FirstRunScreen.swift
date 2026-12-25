import SwiftUI
import InfluxKit

/// What a timeline with nothing in it shows (influx-dev#548): what Influx
/// is, and the four ways to put something in it. It goes as soon as a
/// source arrives, added here or synced from another device.
struct FirstRunScreen: View {
    let open: (LibrarySheet) -> Void
    let importOPML: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    static let title = "A news & social media reader designed for completionists"
    static let direction = "New posts arrive at the bottom. Scroll down to read them."

    /// The title as it is set: its last two words stay together, so none is
    /// left alone on a line. At the accessibility sizes the two don't fit on
    /// one line, and a line break inside a word would be worse.
    private var titleAsSet: String {
        typeSize.isAccessibilitySize ? Self.title : Self.title.replacingOccurrences(of: "for ", with: "for\u{A0}")
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Text(titleAsSet)
                    .font(.system(.title, design: .serif, weight: .semibold))
                    // Any larger and its longest word breaks on an iPhone.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .accessibilityLabel(Self.title)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("first-run-title")
                    .padding(.bottom, 24)
                VStack(spacing: 0) {
                    row("Add Bluesky", Accounts.Account.Service.bluesky.dotColor, "first-run-bluesky") { open(.addAccount(.bluesky)) }
                    row("Add Mastodon", Accounts.Account.Service.mastodon.dotColor, "first-run-mastodon") { open(.addAccount(.mastodon)) }
                    row("Add an RSS feed", .paint(Broadsheet.sourceColor(6)), "first-run-feed") { open(.addFeed) }
                    row("Import feeds from another reader", .paint(Broadsheet.sourceColor(3)), "first-run-import", action: importOPML)
                    rule
                }
                .padding(.bottom, 20)
                Text(Self.direction)
                    .font(.footnote)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 380)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .background(Color.paint(Broadsheet.paper))
    }

    private var rule: some View {
        Rectangle()
            .fill(Color.paint(Broadsheet.rule))
            .frame(height: 1)
    }

    private func row(_ title: String, _ dot: Color, _ id: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            rule
            Button(action: action) {
                HStack(spacing: 12) {
                    SourceDot(color: dot)
                    Text(title)
                        .fontWeight(.medium)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
        }
    }
}
