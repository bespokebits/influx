import SwiftUI

/// The row's identity also names it to accessibility and keyboard navigation.
struct FlatMenuItem: Identifiable {
    let id: String
    let title: String
    var symbol: String? = nil
    var dot: Int? = nil
    var selected = false
    var unread: Int? = nil
    var startsSection = false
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
    }
    var active: Presentation?

    func close() { active = nil }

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

private struct MenuAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

struct FlatMenuButton<Label: View>: View {
    let items: @MainActor () -> [FlatMenuItem]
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
            menus.active = .init(id: id, items: items)
        } label: { label }
        .focused($focused)
        .accessibilityFocused($spoken)
        .anchorPreference(key: MenuAnchor.self, value: .bounds) { open ? $0 : nil }
        .onChange(of: open) { _, showing in
            if !showing {
                spoken = true
                if restoreKeyboard { focused = true }
            }
        }
        .onDisappear { if menus.active?.id == id { menus.close() } }
    }
}

extension View {
    /// Outside the scrolling content, so the shield covers even the bar.
    func flatMenuHost(_ menus: FlatMenus) -> some View {
        environment(menus)
            .allowsHitTesting(menus.active == nil)
            .accessibilityHidden(menus.active != nil)
            .overlayPreferenceValue(MenuAnchor.self) { anchor in
                if let active = menus.active {
                    GeometryReader { proxy in
                        let bounds = anchor.map { proxy[$0] } ?? .zero
                        FlatMenuPanel(items: active.items(), menus: menus, origin: bounds, size: proxy.size)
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

    init(origin: CGRect, size: CGSize, largeText: Bool) {
        let margin: CGFloat = 12
        let available = max(0, size.width - 2 * margin)
        width = min(available, largeText ? 460 : min(340, max(240, size.width * 0.70)))
        left = max(margin, min(origin.minX, size.width - margin - width))
        let below = origin.maxY + 8
        let top = origin.minY - 8
        above = size.height - below < min(300, top)
        edge = above ? top : below
        height = max(0, (above ? edge : size.height - edge) - margin)
    }
}

private struct FlatMenuPanel: View {
    let items: [FlatMenuItem]
    let menus: FlatMenus
    let origin: CGRect
    let size: CGSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var scale
    @AccessibilityFocusState private var spoken: String?
    @FocusState private var focused: Bool
    @State private var cursor: String?
    @State private var contentHeight: CGFloat?

    var body: some View {
        let place = FlatMenuPlacement(origin: origin, size: size, largeText: typeSize.isAccessibilitySize)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        ZStack(alignment: .topLeading) {
            Color.clear.ignoresSafeArea().contentShape(Rectangle())
                .onTapGesture { menus.close() }
                .accessibilityHidden(true)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 0) {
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
        .foregroundStyle(Color.paint(Broadsheet.ink))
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
