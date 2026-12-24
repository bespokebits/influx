// The "Syncing in Progress" screen: the app icon, with sheets dropping into
// its slot, over the timeline until the catch-up sync lands (see
// SyncingGate). It is drawn from the time alone (SlotMotion), so it starts
// on the first frame and needs nothing loaded.
import SwiftUI

/// The screen while the gate holds, and the note under the bar after it
/// lifts on this device's own place.
struct SyncingOverlay: View {
    let gate: SyncingGate
    @State private var note: SyncingGate.Lift?
    /// The screen is up, or on its way out.
    @State private var isUp = false
    /// When the gate lifted, while the sheets slip in and the screen fades.
    @State private var leftAt: Date?

    var body: some View {
        ZStack(alignment: .top) {
            if gate.coversTimeline || isUp {
                SyncingScreen(leftAt: gate.coversTimeline ? nil : leftAt)
                    // The timeline is the reader's from the moment it lifts.
                    .accessibilityHidden(!gate.coversTimeline)
            }
            if !gate.coversTimeline, let note, let text = Self.text(for: note) {
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.paint(Broadsheet.ink))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.paint(Broadsheet.wash)))
                    .overlay(Capsule().strokeBorder(Color.paint(Broadsheet.rule), lineWidth: 1))
                    .padding(.top, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .accessibilityIdentifier("syncing-note")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.easeOut(duration: 0.25), value: note)
        // Only the screen itself takes touches; the note doesn't.
        .allowsHitTesting(gate.coversTimeline)
        .onChange(of: gate.coversTimeline, initial: true) { _, covers in
            leftAt = covers || !isUp ? nil : Date()
            if covers { isUp = true }
        }
        .task(id: leftAt) {
            guard leftAt != nil else { return }
            do { try await Task.sleep(for: .seconds(SlotMotion.leaving)) } catch { return }
            isUp = false
            leftAt = nil
        }
        .onChange(of: gate.lifted) { _, lifted in
            note = lifted
            guard let lifted else { return }
            Task {
                try? await Task.sleep(for: .seconds(3))
                if note == lifted { note = nil }
            }
        }
    }

    /// What the note says after the screen lifted, or nil when it needs no
    /// word: a sync that landed brought the place, and one still on its way
    /// at the limit is just slow, so the screen lifts quietly and the place
    /// it brings is followed when it lands, unless the reader moved first.
    static func text(for lift: SyncingGate.Lift) -> String? {
        #if os(iOS)
        let device = "this iPhone"
        #else
        let device = "this Mac"
        #endif
        switch lift {
        case .synced, .slow: return nil
        case .offline: return "Offline · where \(device) left off"
        case .failed: return "Couldn’t sync · where \(device) left off"
        }
    }
}

struct SyncingScreen: View {
    /// When the timeline was ready, or nil while it isn't.
    var leftAt: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// When the animation started, or nil while it holds still. At launch
    /// it stands as the icon until the timeline's first rows are drawn
    /// underneath, so it doesn't take frames from them.
    @State private var start: Date?

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 / 30 : nil, paused: start == nil && leftAt == nil)) { context in
            let t = start.map { max(0, context.date.timeIntervalSince($0)) } ?? 0
            let leave = leftAt.map { max(0, context.date.timeIntervalSince($0)) }
            SlotFigure(sheets: SlotMotion.places.indices.map {
                reduceMotion ? SlotMotion.dimming($0, at: t) : SlotMotion.sheet($0, at: t, leave: leave)
            })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.paint(Broadsheet.paper))
            .opacity(SlotMotion.opacity(leave: leave, reduceMotion: reduceMotion))
        }
        .task {
            // The rows are "shown" once placed, on every run, and "drawn" a
            // frame or so later, which only perf runs mark; a quarter of a
            // second after shown stands in for drawn. Coming back, they're
            // long shown, and the animation starts at once.
            let began = ContinuousClock.now
            var shownAt: ContinuousClock.Instant?
            let longShown = LaunchClock.has("shown")
            while !longShown, ContinuousClock.now - began < .seconds(1), !LaunchClock.has("drawn") {
                if shownAt == nil, LaunchClock.has("shown") { shownAt = .now }
                if let shownAt, ContinuousClock.now - shownAt >= .milliseconds(250) { break }
                // Gone already: the screen lifted before the rows drew.
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
            }
            start = Date()
        }
        .contentShape(Rectangle())
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Syncing in Progress")
        .accessibilityIdentifier("syncing-screen")
    }
}

/// The app icon, flat and without its plate: the sheets where `sheets` puts
/// them, and the slot.
struct SlotFigure: View {
    let sheets: [SlotMotion.Sheet]
    /// The icon's own width; the drawing's middle is the icon's.
    var width: CGFloat = 156

    static let colors = [Color.paint(Broadsheet.sheetViolet), Color.paint(Broadsheet.sheetBlue), Color.paint(Broadsheet.sheetOrange)]

    var body: some View {
        // Twice as tall as the icon, for the sheets on their way down.
        Canvas { g, size in
            g.translateBy(x: 0, y: size.height / 2)
            g.scaleBy(x: size.width / 1024, y: size.width / 1024)
            // The icon's middle, by eye: halfway down its sheets and slot.
            g.translateBy(x: 0, y: -532)
            g.fill(Path(roundedRect: SlotMotion.slot, cornerRadius: SlotMotion.slot.height / 2),
                   with: .color(.paint(Broadsheet.ink)))
            g.clip(to: Self.opening)
            for (index, sheet) in sheets.enumerated() where sheet.opacity > 0 {
                let place = SlotMotion.places[index]
                var layer = g
                layer.opacity = sheet.opacity
                layer.translateBy(x: place.rect.midX, y: place.rect.maxY + sheet.drop)
                layer.translateBy(x: 0, y: -place.rect.height / 2)
                layer.rotate(by: .degrees(sheet.turn))
                layer.translateBy(x: 0, y: place.rect.height / 2)
                layer.rotate(by: .degrees(place.lean))
                let local = CGRect(x: -place.rect.width / 2, y: -place.rect.height, width: place.rect.width, height: place.rect.height)
                let shape = Path(roundedRect: local, cornerRadius: SlotMotion.sheetRadius)
                if sheet.tint < 1 { layer.fill(shape, with: .color(.paint(Broadsheet.paper))) }
                layer.fill(shape, with: .color(Self.colors[index].opacity(sheet.tint)))
            }
        }
        .frame(width: width, height: width * 2)
    }

    /// Everything above the slot's front lip, which has the slot's round ends.
    private static let opening: Path = {
        var path = Path(CGRect(x: -200, y: -1024, width: 1424, height: 1766))
        let lip = CGRect(x: 118, y: 700, width: 788, height: SlotMotion.lip - 700)
        path.addPath(Path(roundedRect: lip, cornerRadius: 36))
        return path
    }()
}
