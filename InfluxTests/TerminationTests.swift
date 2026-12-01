#if os(macOS)
import AppKit
import Testing
@testable import Influx

@MainActor
@Suite struct TerminationTests {
    @Test func aQuitBeforeOpeningTheReaderCanProceedImmediately() {
        let delegate = TerminationDelegate()
        #expect(delegate.prepareToQuit(within: .seconds(1)) { Issue.record("Unexpected delayed reply") } == .terminateNow)
    }

    @Test(arguments: [true, false])
    func repeatedQuitRequestsFlushOnceAndReplyOnceEvenAfterTheDeadline(finishes: Bool) async throws {
        let delegate = TerminationDelegate()
        var resume: CheckedContinuation<Void, Never>?
        var flushes = 0, replies = 0
        delegate.putAway = {
            flushes += 1
            await withCheckedContinuation { resume = $0 }
        }
        let limit: Duration = finishes ? .seconds(5) : .milliseconds(30)
        #expect(delegate.prepareToQuit(within: limit) { replies += 1 } == .terminateLater)
        #expect(delegate.prepareToQuit(within: limit) { replies += 1 } == .terminateLater)
        for _ in 0..<100 where resume == nil { try await Task.sleep(for: .milliseconds(1)) }
        let complete = try #require(resume)
        #expect(flushes == 1)
        if finishes { complete.resume() }
        for _ in 0..<100 where replies == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(replies == 1)
        if !finishes { complete.resume() }
        await Task.yield()
        #expect(replies == 1)
    }
}
#endif
