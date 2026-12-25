import Foundation
@testable import InfluxKit

/// How a cost grows with its input, for tests that hold code to time in
/// proportion to what it reads. Wall time on a shared machine is noisy, so
/// each size is run a few times and its fastest run counts: a busy moment
/// can slow a run down, and nothing speeds one up.
enum Scaling {
    /// How many times longer `work` takes on `large` than on `small`.
    static func ratio<Input>(_ small: Input, _ large: Input, runs: Int = 5, _ work: (Input) -> Void) -> Double {
        // Once unmeasured, so neither size pays for what a first call sets up.
        work(small)
        let clock = ContinuousClock()
        var fastest = (small: Duration.seconds(3600), large: Duration.seconds(3600))
        for _ in 0..<runs {
            fastest.small = min(fastest.small, clock.measure { work(small) })
            fastest.large = min(fastest.large, clock.measure { work(large) })
        }
        return fastest.large.seconds / fastest.small.seconds
    }

    /// The time `work` takes, for a test that holds it to a budget: the
    /// fastest of a few runs, for the same reason.
    static func fastest(of runs: Int = 3, _ work: () async throws -> Void) async rethrows -> Duration {
        var fastest = Duration.seconds(3600)
        for _ in 0..<runs { fastest = min(fastest, try await ContinuousClock().measure { try await work() }) }
        return fastest
    }
}
