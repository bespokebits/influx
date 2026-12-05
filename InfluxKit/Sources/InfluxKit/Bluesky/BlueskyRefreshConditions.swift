import Foundation

/// What the app lets a Bluesky token refresh do, and where its account of
/// one goes (influx-dev #372).
///
/// A refresh token works once, and the server ends the whole session when a
/// spent one is used again. So a refresh whose request reaches the server
/// and whose answer never reaches the app costs the sign-in: the app still
/// holds the spent token, and its next refresh is taken for a replay. An
/// iPhone suspends an app that is off screen within seconds, in the middle
/// of whatever request it has out, so there a refresh is only started on
/// screen, and holds the system's time to finish if the reader then leaves.
/// Off screen, a request that needs a refresh is put off (`FetchPutOff`).
/// InfluxKit has no UI, so the app says which is which.
public struct BlueskyRefreshConditions: Sendable {
    /// Whether a refresh token may be spent now. False while the system
    /// may stop the app before the answer is stored.
    public var allowed: @Sendable () async -> Bool
    /// Asks the system for time to finish a refresh that is starting, and
    /// returns what gives that time back once the new session is stored.
    public var hold: @Sendable () async -> @Sendable () -> Void
    /// Takes one line about a refresh for the diagnostics: started, stored,
    /// refused and why. A line never holds a token or names an account.
    public var note: @Sendable (String) -> Void

    public init(
        allowed: @escaping @Sendable () async -> Bool = { true },
        hold: @escaping @Sendable () async -> @Sendable () -> Void = { {} },
        note: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.allowed = allowed
        self.hold = hold
        self.note = note
    }

    /// How a failed refresh reads in a line: the case, without what a
    /// system error would say of the request.
    static func describe(_ error: any Error) -> String {
        switch error {
        case let error as ConnectorError: "\(error)"
        case is FetchPutOff: "put off"
        case BlueskyError.oauth(let code): "oauth \(code)"
        case BlueskyError.http(let status, let code): "HTTP \(status) \(code ?? "none")"
        case BlueskyError.rateLimited: "rate limited"
        case BlueskyError.appNotAccepted: "the signing service doesn't accept this build"
        case BlueskyError.badMetadata(let detail): "bad metadata: \(detail)"
        case BlueskyError.callbackMismatch(let detail): "mismatch: \(detail)"
        case is BlueskyError: "another Bluesky error"
        default: "\(type(of: error))"
        }
    }
}
