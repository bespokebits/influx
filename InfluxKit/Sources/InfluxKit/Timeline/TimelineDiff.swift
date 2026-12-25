/// What changed between the rows a timeline shows and the rows the store
/// now holds. Rows are matched by merge key, which names a row on every
/// device and never changes, so a merged post keeps its identity when a new
/// copy joins it or the item it is shown from goes.
public struct TimelineDiff: Sendable, Equatable {
    /// The store's rows, in timeline order.
    public var rows: [TimelineRow]
    /// Indexes into `rows` of rows the timeline hasn't shown before.
    public var inserted: [Int]
    /// Indexes into `rows` of rows whose content changed, such as a new boost.
    public var changed: [Int]
    /// Merge keys of rows the timeline showed that are gone (pruned, or their
    /// source removed).
    public var removed: [String]
    /// How many inserted rows come after every row the timeline already had:
    /// newer rows arriving at the bottom, which the "N newer" pill counts.
    public var appendedAtEnd: Int
    /// Whether rows both lists hold are in a different order.
    public var reordered: Bool

    public var isEmpty: Bool { inserted.isEmpty && changed.isEmpty && removed.isEmpty && !reordered }

    public init(from old: [TimelineRow], to new: [TimelineRow]) {
        var inserted: [Int] = []
        var changed: [Int] = []
        var removed: [String] = []
        var appendedAtEnd = 0
        var reordered = false
        // Nearly every change leaves the rows at both ends in place, so only
        // the part between is matched by key.
        let shared = min(old.count, new.count)
        var head = 0
        while head < shared, old[head].mergeKey == new[head].mergeKey {
            if old[head] != new[head] { changed.append(head) }
            head += 1
        }
        var tail = 0
        while tail < shared - head, old[old.count - 1 - tail].mergeKey == new[new.count - 1 - tail].mergeKey { tail += 1 }
        let oldEnd = old.count - tail, newEnd = new.count - tail
        if head < oldEnd || head < newEnd {
            var was: [String: Int] = [:]
            was.reserveCapacity(oldEnd - head)
            for index in head..<oldEnd { was[old[index].mergeKey] = index }
            var stays = [Bool](repeating: false, count: oldEnd - head)
            var lastOld = -1, lastKept = head - 1
            for index in head..<newEnd {
                if let before = was[new[index].mergeKey] {
                    stays[before - head] = true
                    lastKept = index
                    if before < lastOld { reordered = true }
                    lastOld = max(lastOld, before)
                    if old[before] != new[index] { changed.append(index) }
                } else {
                    inserted.append(index)
                }
            }
            for index in head..<oldEnd where !stays[index - head] { removed.append(old[index].mergeKey) }
            if !old.isEmpty, tail == 0 { appendedAtEnd = inserted.count(where: { $0 > lastKept }) }
        }
        for index in newEnd..<new.count where old[index - new.count + old.count] != new[index] { changed.append(index) }
        rows = new
        self.inserted = inserted
        self.changed = changed
        self.removed = removed
        self.appendedAtEnd = appendedAtEnd
        self.reordered = reordered
    }
}
