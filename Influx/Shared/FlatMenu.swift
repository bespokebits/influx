import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The row's identity also names it to accessibility and keyboard navigation.
struct FlatMenuItem: Identifiable {
    let id: String
    let title: String
    var symbol: String? = nil
    var dot: Int? = nil
    var selected = false
    var unread: Int? = nil
    var startsSection = false
    var destructive = false
    let action: @MainActor () -> Void

    var leadingSymbol: String? { selected ? "checkmark" : symbol }
}

/// One presentation per window or sheet. Resolve the contents while open so
/// the counts and the selection follow changes to the library.
@MainActor @Observable
final class FlatMenus {
    struct Presentation {
        let id: UUID
        let items: @MainActor () -> [FlatMenuItem]
        var sync: Sync? = nil
        var timelinePoint: CGPoint? = nil
        var origin: CGRect? = nil
    }
    var active: Presentation?

    func close() { active = nil }

    /// A row can disappear or finish layout after another control opened.
    func position(_ id: UUID, in bounds: CGRect) {
        guard let current = active, current.id == id, !bounds.isEmpty else { return }
        let origin = current.timelinePoint.map {
            CGRect(x: bounds.minX + $0.x, y: bounds.minY + $0.y, width: 0, height: 0)
        } ?? bounds
        if current.origin != origin { active?.origin = origin }
    }

    func handle(_ key: KeyEquivalent, shift: Bool, items: [FlatMenuItem], cursor: String?) -> String? {
        guard key != .escape, !items.isEmpty else { close(); return nil }
        let current = items.firstIndex { $0.id == cursor } ?? 0
        if key == .return || key == .space {
            choose(items[current])
            return nil
        }
        let back = key == .upArrow || (key == .tab && shift)
        return items[(current + (back ? -1 : 1) + items.count) % items.count].id
    }

    func choose(_ item: FlatMenuItem) {
        close()
        item.action()
    }
}

struct FlatMenuButton<Label: View>: View {
    let items: @MainActor () -> [FlatMenuItem]
    var sync: Sync? = nil
    @ViewBuilder let label: Label
    @Environment(FlatMenus.self) private var menus
    @State private var id = UUID()
    @AccessibilityFocusState private var spoken: Bool
    @FocusState private var focused: Bool
    @State private var restoreKeyboard = false

    var body: some View {
        let open = menus.active?.id == id
        Button {
            restoreKeyboard = focused
            sync?.tapped()
            menus.active = .init(id: id, items: items, sync: sync)
        } label: { label }
        .focused($focused)
        .accessibilityFocused($spoken)
        .menuOrigin(open ? id : nil, menus: menus)
        .onChange(of: open) { _, showing in
            if !showing {
                spoken = true
                if restoreKeyboard { focused = true }
            }
        }
        .onDisappear { if menus.active?.id == id { menus.close() } }
    }
}

/// A sheet owns a separate presentation, including while the window behind
/// it has a different panel open.
private struct SheetMenus: ViewModifier {
    @State private var menus = FlatMenus()

    func body(content: Content) -> some View { content.flatMenuHost(menus) }
}

#if os(macOS)
/// Only take the secondary button. Selecting a row, clicking its switch
/// and scrolling still belong to the original controls.
private struct SecondaryClick: NSViewRepresentable {
    let show: @MainActor () -> Void

    final class Target: NSView {
        var show: (@MainActor () -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown ||
                  (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) { show?() }
        override func mouseDown(with event: NSEvent) { show?() }
    }

    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) { view.show = show }
}
#else
private struct SecondaryClick: UIGestureRecognizerRepresentable {
    let show: @MainActor () -> Void

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let tap = UITapGestureRecognizer()
        tap.buttonMaskRequired = .secondary
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        return tap
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        if recognizer.state == .ended { show() }
    }
}
#endif

private struct FlatContext: ViewModifier {
    let items: [FlatMenuItem]
    @State private var id = UUID()
    @Environment(FlatMenus.self) private var menus

    private func show() {
        menus.active = .init(id: id, items: { items })
    }

    func body(content: Content) -> some View {
        let open = menus.active?.id == id
        content.contentShape(Rectangle())
            #if os(iOS)
            .onLongPressGesture(perform: show)
            .gesture(SecondaryClick(show: show))
            #else
            .overlay { SecondaryClick(show: show) }
            #endif
            .menuOrigin(open ? id : nil, menus: menus)
            .onDisappear { if menus.active?.id == id { menus.close() } }
            .accessibilityActions {
                ForEach(items) { item in Button(item.title, action: item.action) }
            }
    }
}

extension View {
    func sheetMenus() -> some View { modifier(SheetMenus()) }

    @ViewBuilder func flatContextMenu(_ items: [FlatMenuItem]) -> some View {
        if items.isEmpty { self } else { modifier(FlatContext(items: items)) }
    }

    /// List cells can lose a named coordinate space across a navigation
    /// boundary. Measure the active opener and its overlay in window
    /// coordinates so the safe area is accounted for exactly once.
    func menuOrigin(_ id: UUID?, menus: FlatMenus) -> some View {
        background {
            if let id {
                Color.clear
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        menus.position(id, in: $0)
                    }
            }
        }
    }

    func paperBar() -> some View {
        #if os(iOS)
        toolbarBackground(Color.paint(Broadsheet.paper), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        #else
        self
        #endif
    }

    /// Outside the scrolling content, so the shield covers even the bar.
    func flatMenuHost(_ menus: FlatMenus) -> some View {
        environment(menus)
            .allowsHitTesting(menus.active == nil)
            .disabled(menus.active != nil)
            .accessibilityHidden(menus.active != nil)
            .overlay {
                if let active = menus.active, let origin = active.origin {
                    GeometryReader { proxy in
                        let host = proxy.frame(in: .global)
                        let local = origin.offsetBy(dx: -host.minX, dy: -host.minY)
                        FlatMenuPanel(items: active.items(), menus: menus, sync: active.sync, origin: local, size: proxy.size)
                            .id(active.id)
                    }
                }
            }
            .onDisappear { menus.close() }
    }
}

struct FlatMenuPlacement {
    let width: CGFloat
    let left: CGFloat
    let edge: CGFloat
    let above: Bool
    let height: CGFloat

    init(origin: CGRect, size: CGSize, largeText: Bool, contentHeight: CGFloat? = nil) {
        let margin: CGFloat = 12
        let available = max(0, size.width - 2 * margin)
        width = min(available, largeText ? 460 : min(340, max(240, size.width * 0.70)))
        left = max(margin, min(origin.minX, size.width - margin - width))
        let below = max(margin, min(size.height, origin.maxY + 8))
        let top = min(size.height - margin, max(0, origin.minY - 8))
        let bottom = size.height - margin
        let needed = contentHeight ?? 0
        above = bottom - below < min(max(300, needed), top - margin)
        // Prefer the gap beside the button. When a menu such as Choose
        // Icon fits on screen but neither side can hold it, let it cover
        // the button just enough to show the last row. Keep the top strip
        // clear and let menus taller than the screen scroll as usual.
        if top > margin, needed <= bottom - margin {
            edge = above ? max(top, margin + needed) : min(below, bottom - needed)
        } else {
            edge = above ? top : below
        }
        height = max(0, (above ? edge : size.height - edge) - margin)
    }
}

private struct FlatMenuPanel: View {
    let items: [FlatMenuItem]
    let menus: FlatMenus
    let sync: Sync?
    let origin: CGRect
    let size: CGSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var scale
    @AccessibilityFocusState private var spoken: String?
    @FocusState private var focused: Bool
    @State private var cursor: String?
    @State private var contentHeight: CGFloat?

    var body: some View {
        let place = FlatMenuPlacement(origin: origin, size: size, largeText: typeSize.isAccessibilitySize,
                                      contentHeight: contentHeight)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        ZStack(alignment: .topLeading) {
            Color.clear.ignoresSafeArea().contentShape(Rectangle())
                .onTapGesture { menus.close() }
                .accessibilityHidden(true)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 0) {
                        if let sync {
                            SyncStatusView(sync: sync)
                        }
                        ForEach(items) { item in
                            if item.startsSection {
                                Rectangle().fill(Color.paint(Broadsheet.rule))
                                    .frame(height: 1 / scale).padding(.horizontal, 14)
                            }
                            row(item)
                                .id(item.id)
                                .accessibilityFocused($spoken, equals: item.id)
                        }
                    }
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("flat-menu")
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .onKeyPress(keys: [.upArrow, .downArrow, .tab, .return, .space, .escape], phases: .down) { press in
                    if sync != nil {
                        guard press.key == .escape else { return .ignored }
                        menus.close()
                        return .handled
                    }
                    cursor = menus.handle(press.key, shift: press.modifiers.contains(.shift), items: items, cursor: cursor)
                    if let cursor { reader.scrollTo(cursor) }
                    return .handled
                }
                .task {
                    focused = true
                    spoken = items.first?.id
                }
            }
            .frame(width: place.width, height: min(contentHeight ?? place.height, place.height))
            .background(Color.paint(Broadsheet.paper))
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.paint(Broadsheet.rule), lineWidth: 1 / scale))
            .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { menus.close() }
            .frame(height: place.height, alignment: place.above ? .bottom : .top)
            .offset(x: place.left, y: place.above ? place.edge - place.height : place.edge)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // No motion, including when the caller is in an animated transaction.
        .transaction { $0.animation = nil }
    }

    private func row(_ item: FlatMenuItem) -> some View {
        Button { menus.choose(item) } label: {
            HStack(spacing: 10) {
                Group {
                    if let dot = item.dot {
                        SourceDot(color: .paint(Broadsheet.sourceColor(dot)))
                    } else if let symbol = item.leadingSymbol {
                        Image(systemName: symbol)
                            .font(.system(size: 17, weight: item.selected ? .bold : .regular))
                            .foregroundStyle(Color.paint(item.selected ? Broadsheet.ink : Broadsheet.ink2))
                    }
                }
                .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .fontWeight(item.selected ? .bold : .regular)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if typeSize.isAccessibilitySize, let count = item.unread { number(count) }
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize, let count = item.unread { number(count) }
            }
            .font(.body)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .background(cursor == item.id ? Color.paint(Broadsheet.selected) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.paint(item.destructive ? Broadsheet.alarm : Broadsheet.ink))
        .accessibilityLabel(item.title)
        .accessibilityValue(item.unread.map { "\($0) unread" } ?? "")
        .accessibilityAddTraits(item.selected ? .isSelected : [])
        .accessibilityIdentifier(item.id)
    }

    private func number(_ count: Int) -> some View {
        Text(count.formatted()).font(.subheadline.monospacedDigit())
            .foregroundStyle(Color.paint(Broadsheet.ink2))
    }
}
