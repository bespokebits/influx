import Foundation
@testable import InfluxKit

/// How a cost grows with its input, for tests that hold code to time in
/// proportion to what it reads. A shared machine is noisy, so each size is
/// run a few times and its fastest run counts: a busy moment can slow a run
/// down, and nothing speeds one up.
enum Scaling {
    /// How many times longer `work` takes on `large` than on `small`, four
    /// times its size. Two runs settle it when the time is clearly in
    /// proportion; one that looks like more gets every run. The time is this
    /// thread's own on the processor, which leaves out the waits while other
    /// programs have it: the longer run would meet more of them.
    static func ratio<Input>(_ small: Input, _ large: Input, runs: Int = 10, _ work: (Input) -> Void) -> Double {
        // Once unmeasured, so neither size pays for what a first call sets up.
        work(small)
        var fastest = (small: Double.infinity, large: Double.infinity)
        for run in 1...runs {
            fastest.small = min(fastest.small, processorSeconds { work(small) })
            fastest.large = min(fastest.large, processorSeconds { work(large) })
            if run >= 2, fastest.large < fastest.small * 6 { break }
        }
        return fastest.large / fastest.small
    }

    private static func processorSeconds(_ work: () -> Void) -> Double {
        func now() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
        }
        let began = now()
        work()
        return now() - began
    }

    /// The time `work` takes, for a test that holds it to `budget`: the
    /// fastest of three runs, for the same reason, and of up to twenty while
    /// none has kept to it. Work that is too slow never does.
    static func fastest(within budget: Duration, _ work: () async throws -> Void) async rethrows -> Duration {
        var fastest = Duration.seconds(3600)
        for run in 1...20 {
            fastest = min(fastest, try await ContinuousClock().measure { try await work() })
            if run >= 3, fastest < budget { break }
        }
        return fastest
    }
}
