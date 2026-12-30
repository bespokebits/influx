// The pictures of one post, over the timeline or a thread.
import SwiftUI
import InfluxKit

/// Keep the whole width for text. Only a short window needs to share
/// space with the controls. Hiding them never changes the zoom viewport.
struct PictureLayout {
    let controls: CGRect
    let viewport: CGRect

    init(in size: CGSize) {
        controls = CGRect(x: 0, y: 0, width: size.width, height: 52)
        let top = size.height >= 412 ? controls.height : 0
        viewport = CGRect(x: 0, y: top, width: size.width, height: size.height - top)
    }
}

struct ImageViewer: View {
    let pictures: PostPictures
    var close: () -> Void
    @State private var index: Int
    @State private var hidden = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    private enum Control: Hashable { case picture, retry, previous, next, done }
    @FocusState private var focus: Control?
    @AccessibilityFocusState private var spoken: Control?

    #if os(macOS)
    // Movement extends one deadline without rebuilding the viewer for
    // every point the pointer crosses.
    private final class Activity {
        var deadline = ContinuousClock.now
        func moved() { deadline = .now + .seconds(2) }
    }
    @State private var activity = Activity()
    @State private var image: CGImage?
    @State private var failed = false
    @State private var retry = 0
    #endif

    init(_ pictures: PostPictures, close: @escaping () -> Void) {
        self.pictures = pictures
        self.close = close
        _index = State(initialValue: pictures.opened)
    }

    private var hasOthers: Bool { pictures.all.count > 1 }
    private var visible: Bool { !hidden || (focus != nil && focus != .picture) || spoken != nil }

    var body: some View {
        GeometryReader { geometry in
            let layout = PictureLayout(in: geometry.size)
            ZStack(alignment: .top) {
                #if os(iOS)
                PicturePager(pictures: pictures, index: $index) { hidden.toggle() }
                    .padding(.top, layout.viewport.minY)
                #else
                // Keep focus on a stable container. The picture's identity
                // changes on each turn, which would move focus to a button
                // and bring back the controls on an arrow key.
                ZStack { picture }
                    .padding(.top, layout.viewport.minY)
                    .focusable(interactions: .edit)
                    .focusEffectDisabled()
                    .focused($focus, equals: .picture)
                #endif
                controls
                    .frame(height: layout.controls.height)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: visible)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .accessibilityAction(.escape, close)
        #if os(macOS)
        .contentShape(Rectangle())
        .onKeyPress(keys: [.tab], phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            moveFocus(backwards: press.modifiers.contains(.shift))
            return .handled
        }
        .onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            switch focus {
            case .previous: advance(by: -1)
            case .next: advance(by: 1)
            case .retry: tryAgain()
            case .done: close()
            default: return .ignored
            }
            return .handled
        }
        .onContinuousHover { phase in
            if case .active = phase {
                activity.moved()
                if hidden { hidden = false }
            }
        }
        .task(id: hidden) {
            guard !hidden else { return }
            activity.moved()
            while !Task.isCancelled {
                do { try await Task.sleep(until: activity.deadline, clock: .continuous) }
                catch { return }
                if ContinuousClock.now >= activity.deadline {
                    hidden = true
                    return
                }
            }
        }
        #endif
    }

    /// Fade the paint inside each control. Removing the buttons or hiding
    /// their whole subtree would also remove keyboard and VoiceOver targets.
    private var controls: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 0) {
                if hasOthers {
                    #if os(macOS)
                    turn(by: -1, name: "Previous image", symbol: "chevron.left", key: .leftArrow)
                        .accessibilityIdentifier("image-previous")
                    #endif
                    Text("\(index + 1) of \(pictures.all.count)")
                        .monospacedDigit()
                        .frame(minWidth: 72, minHeight: 32)
                        .foregroundStyle(.white.opacity(visible ? 1 : 0))
                        .background(.black.opacity(visible ? 0.8 : 0), in: Capsule())
                        .accessibilityLabel("Image \(index + 1) of \(pictures.all.count)")
                        .accessibilityIdentifier("image-place")
                        .allowsHitTesting(false)
                    #if os(macOS)
                    turn(by: 1, name: "Next image", symbol: "chevron.right", key: .rightArrow)
                        .accessibilityIdentifier("image-next")
                    #endif
                }
            }
            .frame(maxWidth: .infinity)
            Button(action: close) {
                Text("Done")
                    .foregroundStyle(.black)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 7)
                    .background(.white, in: Capsule())
                    .opacity(visible ? 1 : 0)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Done")
            .accessibilityIdentifier("image-done")
            #if os(macOS)
            .focusable(interactions: .edit)
            #endif
            .focused($focus, equals: .done)
            .accessibilityFocused($spoken, equals: .done)
            .keyboardShortcut(.cancelAction)
            #if os(iOS)
            .allowsHitTesting(visible || voiceOver)
            // The restored button can retain its hidden accessibility hit
            // state. Refresh it on tap, keeping its identity for VoiceOver
            // and when keyboard focus alone reveals the controls.
            .id(hidden && !voiceOver)
            .transition(.identity)
            #endif
            .padding(.trailing, 12)
        }
        .font(.system(size: 13, weight: .semibold))
    }

    /// `media` decoded at its own size (within the decode budget), so text
    /// in a screenshot stays sharp at full screen and when zoomed in.
    static func request(for media: Item.Media) -> MediaRequest {
        MediaRequest(url: media.url, pixels: MediaGrid.largestDecode(pixelWidth: media.width, pixelHeight: media.height),
                     original: SammyMediaReference(media.url) != nil)
    }

    #if os(macOS)
    /// Plain buttons drop out of the Tab loop when the system Keyboard
    /// Navigation setting is off. Give the sheet its own loop, starting
    /// on the picture so opening it doesn't keep the controls on screen.
    private func moveFocus(backwards: Bool) {
        var stops: [Control] = [.picture]
        if failed { stops.append(.retry) }
        if index > 0 { stops.append(.previous) }
        if index + 1 < pictures.all.count { stops.append(.next) }
        stops.append(.done)
        let current = stops.firstIndex(of: focus ?? .picture) ?? 0
        focus = stops[(current + (backwards ? stops.count - 1 : 1)) % stops.count]
    }

    private func advance(by step: Int) {
        let target = index + step
        guard pictures.all.indices.contains(target) else { return }
        if target == 0, focus == .previous { focus = .next }
        if target == pictures.all.count - 1, focus == .next { focus = .previous }
        if focus == .retry { focus = .picture }
        image = nil
        failed = false
        index = target
    }

    private func tryAgain() {
        focus = .picture
        failed = false
        retry += 1
    }

    private var picture: some View {
        let media = pictures.all[index]
        let request = ImageViewer.request(for: media)
        return ZStack {
            if let image = image ?? MediaImages.shared.image(for: request) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .accessibilityLabel(media.altText ?? "Image")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)
            } else if failed {
                VStack {
                    Text(request.failureMessage)
                    Button("Try again", action: tryAgain)
                        .buttonStyle(.plain).underline()
                        .focusable(interactions: .edit)
                        .focused($focus, equals: .retry)
                }
                .foregroundStyle(.white)
            } else {
                ProgressView("Loading image").colorScheme(.dark)
            }
        }
        .task(id: retry) {
            failed = false
            let loaded = await MediaImages.shared.loadViewer(request)
            guard !Task.isCancelled else { return }
            guard let loaded else { failed = true; return }
            image = loaded
            await loadNeighbours()
        }
        .id(index)
    }

    /// Has the pictures on either side ready, the next one first.
    private func loadNeighbours() async {
        for near in [index + 1, index - 1] where pictures.all.indices.contains(near) {
            guard !Task.isCancelled else { return }
            _ = await MediaImages.shared.loadViewer(Self.request(for: pictures.all[near]), visible: { false })
        }
    }

    /// Keep the end button's space, so an extra click at the end of a
    /// post never reaches the picture underneath and dismisses it.
    private func turn(by step: Int, name: String, symbol: String, key: KeyEquivalent) -> some View {
        let isThere = pictures.all.indices.contains(index + step)
        return Button {
            advance(by: step)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.8), in: Circle())
                .opacity(visible && isThere ? 1 : 0)
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: [])
        .accessibilityLabel(name)
        .accessibilityHidden(!isThere)
        .focusable(isThere, interactions: .edit)
        .focused($focus, equals: step < 0 ? .previous : .next)
        .accessibilityFocused($spoken, equals: step < 0 ? .previous : .next)
    }

    #endif
}
