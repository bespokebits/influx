import Foundation
import InfluxKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Sign in with Apple through the system's sheet, for Influx Sync.
///
/// The sheet lives in the embedded InfluxWebSignIn framework, beside the
/// web sign-in sheet, loaded on first use: linking AuthenticationServices
/// into the app loads about a thousand system libraries at every launch
/// (`WebSignIn`). It asks for no name and no email.
struct SystemAppleSignIn: AppleIDSignIn {
    /// The same check before publishing an existing session's invitation
    /// and before accepting one. A different Apple Account stays separate.
    static func authorized(_ user: String) async -> Bool {
        typealias Check = @convention(c) (NSString, @escaping @Sendable @convention(block) (Bool) -> Void) -> Void
        guard let symbol = EmbeddedFramework.symbol("influx_apple_authorized", in: "InfluxWebSignIn") else { return false }
        let check = unsafeBitCast(symbol, to: Check.self)
        return await withCheckedContinuation { continuation in
            check(user as NSString) { continuation.resume(returning: $0) }
        }
    }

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

// MARK: The system's button

/// The system's Sign in with Apple button, made by the InfluxWebSignIn
/// framework so AuthenticationServices stays out of launch. The framework
/// loads a thousand system libraries with it (1.45 s of a simulator launch
/// when it was linked), which would stall the Settings screen, so it is
/// loaded off the main thread the first time the button is shown; until
/// then a plain shape of the button's size holds its place. Black on a light
/// screen, white on a dark one, 188 by 36 points, as round as the app's
/// other buttons.
struct SignInWithAppleButton: View {
    let isEnabled: Bool
    let action: @MainActor () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var make: AppleButtonFramework.Make?

    static let size = CGSize(width: 188, height: 36)

    init(isEnabled: Bool, action: @escaping @MainActor () -> Void) {
        self.isEnabled = isEnabled
        self.action = action
    }

    var body: some View {
        Group {
            if let make {
                SystemButton(make: make, dark: scheme == .dark, isEnabled: isEnabled, action: action)
                    // The style is fixed when the button is made.
                    .id(scheme)
            } else {
                Capsule()
                    .strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .opacity(isEnabled ? 1 : 0.5)
        .task { make = await AppleButtonFramework.load() }
    }
}

/// `influx_apple_sign_in_button` in Influx/WebSignIn/AppleSignIn.swift.
enum AppleButtonFramework {
    typealias Tapped = @Sendable @convention(block) () -> Void
    typealias Make = @convention(c) (Bool, Double, @escaping Tapped) -> NSObject

    /// Loads the framework off the main thread, the first time.
    static func load() async -> Make? {
        let address = await Task.detached(priority: .userInitiated) { () -> UInt? in
            EmbeddedFramework.symbol("influx_apple_sign_in_button", in: "InfluxWebSignIn").map { UInt(bitPattern: $0) }
        }.value
        guard let address, let pointer = UnsafeRawPointer(bitPattern: address) else { return nil }
        return unsafeBitCast(pointer, to: Make.self)
    }
}

#if canImport(UIKit)
private struct SystemButton: UIViewRepresentable {
    let make: AppleButtonFramework.Make
    let dark: Bool
    let isEnabled: Bool
    let action: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(action) }

    func makeUIView(context: Context) -> UIView {
        let coordinator = context.coordinator
        let view = make(dark, Double(SignInWithAppleButton.size.height / 2)) { Task { @MainActor in coordinator.action() } }
        guard let control = view as? UIControl else { return UIView() }
        control.accessibilityIdentifier = "sync-service-sign-in"
        return control
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.action = action
        (view as? UIControl)?.isEnabled = isEnabled
    }

    @MainActor
    final class Coordinator {
        var action: @MainActor () -> Void
        init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    }
}
#else
private struct SystemButton: NSViewRepresentable {
    let make: AppleButtonFramework.Make
    let dark: Bool
    let isEnabled: Bool
    let action: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(action) }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        let view = make(dark, Double(SignInWithAppleButton.size.height / 2)) { Task { @MainActor in coordinator.action() } }
        guard let control = view as? NSControl else { return NSView() }
        control.setAccessibilityIdentifier("sync-service-sign-in")
        return control
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.action = action
        (view as? NSControl)?.isEnabled = isEnabled
    }

    @MainActor
    final class Coordinator {
        var action: @MainActor () -> Void
        init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    }
}
#endif
