// Reports and checkpoints from one CloudKit engine, in delivery order.
import Foundation

struct SyncDelivery<Report> {
    private var waiting: [Report] = []
    private var checkpoint: Data?

    // An account or zone reset supersedes earlier undelivered changes.
    private(set) var generation: UInt64 = 0

    mutating func reset() {
        generation += 1
        waiting.removeAll()
        checkpoint = nil
    }

    /// A failed engine report stays ahead of later reports. A direct fetch
    /// has its own server token and refetches its report when this returns false.
    mutating func receive(_ report: Report?, fromEngine: Bool, apply: (Report) -> Bool,
                          save: (Data) -> Bool) -> Bool {
        var kept = 0
        for earlier in waiting {
            guard apply(earlier) else { break }
            kept += 1
        }
        waiting.removeFirst(kept)
        guard waiting.isEmpty else {
            if fromEngine, let report { waiting.append(report) }
            return false
        }
        if let checkpoint, save(checkpoint) { self.checkpoint = nil }
        guard let report else { return true }
        guard apply(report) else {
            if fromEngine { waiting.append(report) }
            return false
        }
        return true
    }

    mutating func saveCheckpoint(_ data: Data, save: (Data) -> Bool) {
        checkpoint = waiting.isEmpty && save(data) ? nil : data
    }
}
