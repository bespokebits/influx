import Foundation
import InfluxKit

/// Sign in with Apple through the system's sheet, for Influx Sync.
///
/// The sheet lives in the embedded InfluxWebSignIn framework, beside the
/// web sign-in sheet, loaded on first use: linking AuthenticationServices
/// into the app loads about a thousand system libraries at every launch
/// (`WebSignIn`). It asks for no name and no email.
struct SystemAppleSignIn: AppleIDSignIn {
    func signIn(nonce: String) async throws(AppleSignInFailure) -> AppleIDResult {
        do {
            return try await AppleSignInSheet.open(nonce: nonce)
        } catch let failure as AppleSignInFailure {
            throw failure
        } catch {
            throw .failed
        }
    }
}

@MainActor
enum AppleSignInSheet {
    /// Throws `AppleSignInFailure.cancelled` when the reader closes the
    /// sheet or the calling task is cancelled, and `.failed` otherwise.
    static func open(nonce: String) async throws -> AppleIDResult {
        guard let start = loadStart() else { throw AppleSignInFailure.failed }
        let running = Running()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard running.begin(continuation) else { return }
                let handle = start(nonce as NSString) { token, code, outcome in
                    switch outcome {
                    case 0 where token != nil && code != nil:
                        running.finish(.success(AppleIDResult(identityToken: token! as String, authorizationCode: code! as String)))
                    case 1:
                        running.finish(.failure(AppleSignInFailure.cancelled))
                    default:
                        running.finish(.failure(AppleSignInFailure.failed))
                    }
                }
                if let handle { running.hold(handle) }
            }
        } onCancel: {
            running.cancel()
        }
    }

    /// `influx_apple_sign_in_start` in Influx/WebSignIn/AppleSignIn.swift.
    private typealias Start = @convention(c) (
        NSString, @escaping @Sendable @convention(block) (NSString?, NSString?, Int) -> Void
    ) -> NSObject?

    private static var loaded: Start?

    private static func loadStart() -> Start? {
        if let loaded { return loaded }
        guard let symbol = EmbeddedFramework.symbol("influx_apple_sign_in_start", in: "InfluxWebSignIn") else { return nil }
        loaded = unsafeBitCast(symbol, to: Start.self)
        return loaded
    }

    /// One request's continuation and handle. The sheet's completion and
    /// task cancellation can race, so whichever comes first resumes the
    /// continuation and the other does nothing.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<AppleIDResult, any Error>?
        private var handle: NSObject?
        private var isCancelled = false

        func begin(_ continuation: CheckedContinuation<AppleIDResult, any Error>) -> Bool {
            let cancelled = lock.withLock {
                if !isCancelled { self.continuation = continuation }
                return isCancelled
            }
            if cancelled { continuation.resume(throwing: AppleSignInFailure.cancelled) }
            return !cancelled
        }

        func hold(_ handle: NSObject) {
            let cancelled = lock.withLock {
                if !isCancelled, continuation != nil { self.handle = handle }
                return isCancelled
            }
            if cancelled { dismiss(handle) }
        }

        func finish(_ result: Result<AppleIDResult, any Error>) {
            let continuation = lock.withLock {
                defer { self.continuation = nil; handle = nil }
                return self.continuation
            }
            continuation?.resume(with: result)
        }

        func cancel() {
            let handle = lock.withLock {
                isCancelled = true
                return self.handle
            }
            if let handle { dismiss(handle) }
            finish(.failure(AppleSignInFailure.cancelled))
        }

        private func dismiss(_ handle: NSObject) {
            // InfluxAppleSignInHandle.cancel().
            _ = handle.perform(NSSelectorFromString("cancel"))
        }
    }
}
