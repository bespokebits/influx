import Foundation

/// How the loading screen moves: the app icon, three sheets of paper
/// standing in a slot. While the timeline loads, a sheet slips down into
/// the slot, a new one drops in from above and takes its place, and then
/// the next sheet does the same. When the posts are ready, all three slip
/// in and the timeline shows.
///
/// Plain geometry from the time alone, on the icon's 1024-point grid. The
/// view draws whatever this says, so the motion can be tested without a
/// screen.
enum SlotMotion {
    /// One sheet at a moment, against where it stands in the icon.
    struct Sheet: Equatable {
        /// How far it is below its place; negative above it.
        var drop = 0.0
        /// How far it is turned from its own lean, in degrees.
        var turn = 0.0
        var opacity = 1.0
        /// How strong its colour is over plain paper, for Reduce Motion:
        /// a pale sheet still hides the ones behind it.
        var tint = 1.0
    }

    /// A sheet's place in the icon: its rectangle, and its lean in degrees
    /// about the middle of its foot.
    struct Place {
        let rect: CGRect
        let lean: Double
        /// How far down hides it in the slot.
        let depth: Double
        /// How far it is turned as it starts to fall.
        let turn: Double
    }

    /// Violet, blue and orange, back to front.
    static let places = [
        Place(rect: CGRect(x: 236, y: 278, width: 410, height: 620), lean: -12, depth: 640, turn: -5),
        Place(rect: CGRect(x: 380, y: 260, width: 410, height: 640), lean: 9, depth: 660, turn: 5),
        Place(rect: CGRect(x: 276, y: 416, width: 472, height: 520), lean: -3, depth: 470, turn: -4),
    ]
    static let sheetRadius = 44.0
    static let slot = CGRect(x: 96, y: 690, width: 832, height: 116)
    /// Where the slot's front lip hides the sheets.
    static let lip = 778.0
    /// A new sheet starts this far above its place.
    static let fall = 430.0

    /// The icon stands still this long first, so a short wait shows it whole.
    static let still = 0.35
    /// The sheets take turns, one starting this long after the other.
    static let step = 1.3
    static var cycle: Double { step * Double(places.count) }

    /// The sheets slip in, then the screen fades off the timeline.
    static let leaving = 0.55

    /// Sheet `index` at `t` seconds, and `leave` seconds into leaving.
    static func sheet(_ index: Int, at t: Double, leave: Double? = nil) -> Sheet {
        var sheet = waiting(index, at: t)
        if let leave {
            let k = ease((leave - Double(index) * 0.05) / 0.3)
            sheet.drop += (places[index].depth - sheet.drop) * k
        }
        return sheet
    }

    private static func waiting(_ index: Int, at t: Double) -> Sheet {
        let since = t - still - Double(index) * step
        guard since > 0 else { return Sheet() }
        let place = places[index]
        let u = since.truncatingRemainder(dividingBy: cycle)
        if u < 0.7 { return Sheet(drop: place.depth * ease(u / 0.7)) }
        if u < 0.85 { return Sheet(drop: place.depth, opacity: 0) }
        let p = min(1, (u - 0.85) / 1.15)
        let left = 1 - ease(p)
        return Sheet(drop: -fall * left, turn: place.turn * left, opacity: min(1, p / 0.4))
    }

    /// With Reduce Motion nothing travels: the sheets dim and brighten in
    /// turn, and leaving is the fade alone.
    static func dimming(_ index: Int, at t: Double) -> Sheet {
        let since = t - still - Double(index) * step
        guard since > 0 else { return Sheet() }
        let u = since.truncatingRemainder(dividingBy: cycle)
        guard u < step else { return Sheet() }
        return Sheet(tint: 1 - 0.65 * pow(sin(.pi * u / step), 2))
    }

    /// The whole screen's opacity, `leave` seconds into leaving.
    static func opacity(leave: Double?, reduceMotion: Bool = false) -> Double {
        guard let leave else { return 1 }
        let start = reduceMotion ? 0 : 0.25
        return 1 - ease((leave - start) / (leaving - start))
    }

    static func ease(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        return x * x * (3 - 2 * x)
    }
}
