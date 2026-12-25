// The pictures of one post, over the timeline or a thread.
import SwiftUI
import InfluxKit

/// A picture opened from the timeline or a thread: all of it, as large as
/// fits, with pinch-to-zoom on iPhone and iPad. A post with several goes on
/// to the others: with a swipe on iPhone and iPad, and with a button at
/// either side, or the arrow keys, on the Mac.
struct ImageViewer: View {
    let pictures: PostPictures
    var close: () -> Void
    /// The place, among the post's pictures, of the one on screen.
    @State private var index: Int

    init(_ pictures: PostPictures, close: @escaping () -> Void) {
        self.pictures = pictures
        self.close = close
        _index = State(initialValue: pictures.opened)
    }

    private var hasOthers: Bool { pictures.all.count > 1 }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            #if os(iOS)
            PicturePager(pictures: pictures, index: $index, close: close)
                .ignoresSafeArea()
            #else
            picture
            if hasOthers {
                HStack(spacing: 0) {
                    turn(by: -1, name: "Previous image", symbol: "chevron.left", key: .leftArrow)
                        .accessibilityIdentifier("image-previous")
                    Spacer(minLength: 0)
                    turn(by: 1, name: "Next image", symbol: "chevron.right", key: .rightArrow)
                        .accessibilityIdentifier("image-next")
                }
            }
            #endif
            Button("Done", action: close)
                .buttonStyle(InkPillStyle())
                .padding(16)
                .accessibilityIdentifier("image-done")
        }
        .overlay(alignment: .bottom) {
            if hasOthers { place }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: Self.idealSize(pictures.all).width, minHeight: 360, idealHeight: Self.idealSize(pictures.all).height)
        #endif
    }

    /// "2 of 4", in the Done button's colours.
    private var place: some View {
        Text("\(index + 1) of \(pictures.all.count)")
            .font(.system(size: 13, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(Color.paint(Broadsheet.paper))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule(style: .circular).fill(Color.paint(Broadsheet.ink)))
            .padding(.bottom, 16)
            .allowsHitTesting(false)
            .accessibilityLabel("Image \(index + 1) of \(pictures.all.count)")
            .accessibilityIdentifier("image-place")
    }

    /// `media` decoded at its own size (within the decode budget), so text
    /// in a screenshot stays sharp at full screen and when zoomed in.
    static func request(for media: Item.Media) -> MediaRequest {
        MediaRequest(url: media.url, pixels: MediaGrid.largestDecode(pixelWidth: media.width, pixelHeight: media.height))
    }

    #if os(macOS)
    private var picture: some View {
        let media = pictures.all[index]
        return RemoteImage(media: media, maxHeight: .infinity, contentMode: .fit, pixels: Self.request(for: media).pixels)
            // A view of its own per picture, so one never shows in the
            // next one's frame while that loads.
            .id(index)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture(perform: close)
            .task(id: index) { await loadNeighbours() }
    }

    /// Has the pictures on either side ready, the next one first.
    private func loadNeighbours() async {
        for near in [index + 1, index - 1] where pictures.all.indices.contains(near) {
            _ = await MediaImages.shared.load(Self.request(for: pictures.all[near]), priority: 1)
        }
    }

    /// A button down the whole of one side. At the first or last picture it
    /// shows nothing and does nothing, so one click too many doesn't fall
    /// through to the picture, which closes the window.
    private func turn(by step: Int, name: String, symbol: String, key: KeyEquivalent) -> some View {
        let isThere = pictures.all.indices.contains(index + step)
        return Button {
            // Worked out here: the arrow key keeps the action the button had
            // when the viewer opened.
            let target = index + step
            if pictures.all.indices.contains(target) { index = target }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.paint(Broadsheet.paper))
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color.paint(Broadsheet.ink)))
                .opacity(isThere ? 1 : 0)
                .frame(width: 68)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: [])
        .accessibilityLabel(name)
        .accessibilityHidden(!isThere)
    }

    /// The window's first size: the picture's own shape, at most 1100 by
    /// 800 points, so a tall or wide one isn't letterboxed in a fixed
    /// window. Several share the size that holds each of them, so the
    /// buttons stay where they are from one to the next.
    static func idealSize(_ pictures: [Item.Media]) -> CGSize {
        pictures.reduce(CGSize(width: 480, height: 360)) { size, media in
            let fit = min(1100 / CGFloat(media.width), 800 / CGFloat(media.height), 1)
            return CGSize(width: max(size.width, CGFloat(media.width) * fit), height: max(size.height, CGFloat(media.height) * fit))
        }
    }
    #endif
}
