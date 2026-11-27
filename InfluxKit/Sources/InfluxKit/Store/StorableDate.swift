import Foundation

/// The dates the store can keep. The store writes a date as text with a
/// four-digit year and reads nothing else back, so a date past the year
/// 9999 would be written and then fail every read of its row. Dates come
/// from feeds, servers and synced records, so each is brought into this
/// range, or refused, before it reaches the store.
enum StorableDate {
    /// 0001-01-01 00:00:00 UTC.
    static let earliest = Date(timeIntervalSince1970: -62_135_596_800)
    /// 9999-12-31 23:59:59 UTC.
    static let latest = Date(timeIntervalSince1970: 253_402_300_799)

    // Both compare seconds, not dates: a date can hold a value that isn't a
    // number, and the comparisons `Date` derives (`>=`, `min`) then answer
    // as if it were in range.

    /// Whether the store can keep `date`. A date that isn't a number can't be kept.
    static func contains(_ date: Date) -> Bool {
        let seconds = date.timeIntervalSinceReferenceDate
        return seconds >= earliest.timeIntervalSinceReferenceDate && seconds <= latest.timeIntervalSinceReferenceDate
    }

    /// `date`, or the nearest date the store can keep; the earliest for a
    /// date that isn't a number.
    static func clamped(_ date: Date) -> Date {
        let seconds = date.timeIntervalSinceReferenceDate
        guard !seconds.isNaN else { return earliest }
        return Date(timeIntervalSinceReferenceDate: min(max(seconds, earliest.timeIntervalSinceReferenceDate), latest.timeIntervalSinceReferenceDate))
    }
}
