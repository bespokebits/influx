import Foundation

/// Only signed-in connectors that can publish replies implement this.
public protocol ReplyConnector: Connector {
    func replyOptions(for item: ItemReference) async throws -> ReplyOptions
    func reply(to item: ItemReference, text: String, options: ReplyOptions, visibility: ReplyVisibility?, draft: ReplyDraftID) async throws
}

public enum ReplyVisibility: String, CaseIterable, Sendable {
    case everyone = "public", unlisted, followers = "private", mentioned = "direct"

    public var title: String {
        switch self {
        case .everyone: "Public"
        case .unlisted: "Unlisted"
        case .followers: "Followers"
        case .mentioned: "Mentioned people"
        }
    }
}

public struct ReplyOptions: Sendable {
    public let account: String
    public let limit: Int
    public let visibilities: [ReplyVisibility]
    public let initialVisibility: ReplyVisibility?
    var reservedURLLength: Int?
    var parent: [String: String]?
    var root: [String: String]?
    var mention: (handle: String, did: String)?

    public func remaining(_ text: String) -> Int {
        guard let reservedURLLength else { return limit - text.count }
        let shortLinks = text.replacing(/https?:\/\/[^\s]+/) { _ in String(repeating: "x", count: reservedURLLength) }
        let localMentions = shortLinks.replacing(/(@[\w.-]+)@[\w.-]+/) { String($0.1) }
        return limit - localMentions.count
    }
}

/// Reuse these keys when a reply's response is lost.
public struct ReplyDraftID: Sendable {
    let key = UUID().uuidString
    let recordKey: String

    public init() {
        let micros = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        var value = (micros << 10) | UInt64.random(in: 0..<1024)
        let alphabet = Array("234567abcdefghijklmnopqrstuvwxyz")
        var digits = [Character]()
        for _ in 0..<13 {
            digits.append(alphabet[Int(value & 31)])
            value >>= 5
        }
        recordKey = String(digits.reversed())
    }
}
