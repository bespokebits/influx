import Testing
@testable import Influx

/// The maintainer's diagnostics (ADR 0044) stay out of the release app,
/// which App Review runs as a test install.
@Test func onlyInfluxPreviewSharesDiagnostics() {
    #expect(DiagnosticsSharing.isOffered(bundleID: "dev.bespokebits.influx.preview"))
    for other in ["dev.bespokebits.influx", "dev.bespokebits.influx.dev", nil] {
        #expect(!DiagnosticsSharing.isOffered(bundleID: other))
    }
}
