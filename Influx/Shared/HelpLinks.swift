// Where to get help, and the pages that say what Influx does with what it
// knows. In Settings on every platform, with or without Influx Premium, and
// in the Mac's Help menu.
import SwiftUI

enum HelpLinks {
    /// The support page, with the address to write to.
    static let contact = URL(string: "https://influxreader.com/support.html")!
    static let privacy = URL(string: "https://influx.bespokebits.dev/privacy")!
    static let terms = URL(string: "https://influx.bespokebits.dev/terms")!
}

/// Settings' own section for them.
struct HelpSection: View {
    var body: some View {
        Section {
            SectionLabel(title: "Help").labelRow()
            row("Contact Us", symbol: "envelope", page: HelpLinks.contact, id: "help-contact")
            row("Privacy Policy", symbol: "hand.raised", page: HelpLinks.privacy, id: "help-privacy")
            row("Terms of Use", symbol: "doc.text", page: HelpLinks.terms, id: "help-terms")
        }
        .flatSection()
    }

    private func row(_ title: String, symbol: String, page: URL, id: String) -> some View {
        Link(destination: page) {
            HStack {
                Image(systemName: symbol).accessibilityHidden(true)
                Text(title)
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .foregroundStyle(Color.paint(Broadsheet.ink))
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens in your browser")
        .accessibilityIdentifier(id)
        .flatRow()
    }
}

#if os(macOS)
/// The Mac's Help menu: the same three pages.
struct HelpCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .help) {
            Link("Contact Us", destination: HelpLinks.contact)
            Divider()
            Link("Privacy Policy", destination: HelpLinks.privacy)
            Link("Terms of Use", destination: HelpLinks.terms)
        }
    }
}
#endif
