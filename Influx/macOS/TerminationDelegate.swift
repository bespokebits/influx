import AppKit

/// Gives an ordinary quit a short opportunity to persist and send the
/// reader's final scroll. A stalled database or network cannot hold quit.
@MainActor
final class TerminationDelegate: NSObject, NSApplicationDelegate {
    var putAway: (() async -> Void)?
    private var pending = false
    private var deadline: Task<Void, Never>?
    private var flush: Task<Void, Never>?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToQuit(within: .seconds(2)) { sender.reply(toApplicationShouldTerminate: true) }
    }

    /// An ordinary quit, so the next launch doesn't take this run for one
    /// that crashed or was force quit (ADR 0056).
    func applicationWillTerminate(_ notification: Notification) {
        CleanQuit.end()
    }

    func prepareToQuit(within limit: Duration, reply: @escaping () -> Void) -> NSApplication.TerminateReply {
        guard let putAway else { return .terminateNow }
        guard !pending else { return .terminateLater }
        pending = true
        let finish = { [self] in
            guard pending else { return }
            pending = false
            deadline?.cancel()
            deadline = nil
            flush?.cancel()
            flush = nil
            reply()
        }
        deadline = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            finish()
        }
        flush = Task {
            await putAway()
            guard !Task.isCancelled else { return }
            finish()
        }
        return .terminateLater
    }
}
