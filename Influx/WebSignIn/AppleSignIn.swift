// Sign in with Apple, for Influx Sync, in the same framework as the web
// sign-in sheet so AuthenticationServices stays out of launch. The app
// calls `influx_apple_sign_in_start` through dlsym (the app's AppleSignIn).
import AuthenticationServices
import os
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

private let appleLog = Logger(subsystem: "dev.bespokebits.influx", category: "AppleSignIn")

/// One running Sign in with Apple request, for the app to cancel. It holds
/// itself, as the controller's delegate, until the request ends.
@objc(InfluxAppleSignInHandle)
public final class AppleSignInHandle: NSObject, ASAuthorizationControllerDelegate,
    ASAuthorizationControllerPresentationContextProviding, @unchecked Sendable {
    private let controller: ASAuthorizationController
    private let done: @Sendable (NSString?, NSString?, Int) -> Void
    /// Set while the request runs, so the handle outlives the app's copy.
    private var holdsItself: AppleSignInHandle?
    #if canImport(UIKit)
    private let scene: UIWindowScene
    #endif

    #if canImport(UIKit)
    init(controller: ASAuthorizationController, scene: UIWindowScene, done: @escaping @Sendable (NSString?, NSString?, Int) -> Void) {
        self.controller = controller
        self.scene = scene
        self.done = done
    }
    #else
    init(controller: ASAuthorizationController, done: @escaping @Sendable (NSString?, NSString?, Int) -> Void) {
        self.controller = controller
        self.done = done
    }
    #endif

    func start() {
        holdsItself = self
        controller.delegate = self
        controller.presentationContextProvider = self
        controller.performRequests()
    }

    /// Ends the request if it is still showing; it then ends as cancelled.
    @objc public func cancel() {
        Task { @MainActor in self.controller.cancel() }
    }

    private func finish(token: String?, code: String?, outcome: Outcome) {
        holdsItself = nil
        done(token as NSString?, code as NSString?, outcome.rawValue)
    }

    public func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let token = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) }), !token.isEmpty,
              let code = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) })
        else {
            appleLog.error("Sign in with Apple came back without a token")
            finish(token: nil, code: nil, outcome: .failed)
            return
        }
        // Never the token or the code: only that one came.
        appleLog.info("Sign in with Apple came back")
        finish(token: token, code: code, outcome: .signedIn)
    }

    public func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        let cancelled = (error as? ASAuthorizationError)?.code == .canceled
        appleLog.info("Sign in with Apple ended: \(cancelled ? "cancelled" : String(describing: (error as NSError).code), privacy: .public)")
        finish(token: nil, code: nil, outcome: cancelled ? .cancelled : .failed)
    }

    public func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if canImport(UIKit)
            presentationWindow(in: scene)
            #else
            presentationWindow()
            #endif
        }
    }
}

/// Starts a Sign in with Apple request on the main thread, with `nonce` as
/// its nonce and no scopes: no name and no email. `done` gets the identity
/// token and authorization code, or an `Outcome` without them. Returns nil
/// when the request couldn't start, having called `done`.
@_cdecl("influx_apple_sign_in_start")
public func influx_apple_sign_in_start(
    _ nonce: NSString,
    _ done: @escaping @Sendable @convention(block) (NSString?, NSString?, Int) -> Void
) -> AppleSignInHandle? {
    let nonce = nonce as String
    return MainActor.assumeIsolated {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = []
        request.nonce = nonce
        let controller = ASAuthorizationController(authorizationRequests: [request])
        #if canImport(UIKit)
        guard let scene = signInScene() else {
            appleLog.error("Sign in with Apple had no scene to show in")
            done(nil, nil, Outcome.couldNotStart.rawValue)
            return nil
        }
        let handle = AppleSignInHandle(controller: controller, scene: scene, done: done)
        #else
        let handle = AppleSignInHandle(controller: controller, done: done)
        #endif
        handle.start()
        appleLog.info("Sign in with Apple started")
        return handle
    }
}

/// Check the current Apple Account without opening a sign-in sheet.
@_cdecl("influx_apple_authorized")
public func influx_apple_authorized(
    _ user: NSString, _ done: @escaping @Sendable @convention(block) (Bool) -> Void
) {
    ASAuthorizationAppleIDProvider().getCredentialState(forUserID: user as String) { state, error in
        done(error == nil && state == .authorized)
    }
}

// MARK: The button

/// Makes the system's Sign in with Apple button (`ASAuthorizationAppleIDButton`):
/// white on a dark screen, black on a light one, with `cornerRadius`. The
/// app shows it as a platform view; `tapped` runs on the main thread each
/// time it is pressed. The button holds what it calls.
@_cdecl("influx_apple_sign_in_button")
public func influx_apple_sign_in_button(
    _ dark: Bool, _ cornerRadius: Double, _ tapped: @escaping @Sendable @convention(block) () -> Void
) -> NSObject {
    // A view is the main actor's, so it may leave the closure; NSObject may not.
    let made: ASAuthorizationAppleIDButton = MainActor.assumeIsolated {
        let button = ASAuthorizationAppleIDButton(authorizationButtonType: .signIn,
                                                  authorizationButtonStyle: dark ? .white : .black)
        button.cornerRadius = cornerRadius
        #if canImport(UIKit)
        // The control keeps its actions.
        button.addAction(UIAction { _ in tapped() }, for: .touchUpInside)
        #else
        // A control doesn't keep its target, so the button holds it.
        let target = ButtonTarget(tapped)
        button.target = target
        button.action = #selector(ButtonTarget.fire)
        objc_setAssociatedObject(button, buttonTargetKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        #endif
        return button
    }
    return made
}

#if !canImport(UIKit)
/// Where a Mac button keeps its target.
nonisolated(unsafe) private let buttonTargetKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

private final class ButtonTarget: NSObject {
    let tapped: @Sendable () -> Void

    init(_ tapped: @escaping @Sendable () -> Void) {
        self.tapped = tapped
    }

    @objc func fire() {
        tapped()
    }
}
#endif
