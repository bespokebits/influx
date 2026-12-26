import Foundation
import Testing
import InfluxKit
@testable import Influx

// The alert for accounts that need signing in again.
private let since = Date(timeIntervalSince1970: 1_793_070_660) // 27 Oct 2026 03:11 UTC

private func account(signedIn: Bool = true, sources: [Source]) -> Accounts.Account {
    Accounts.Account(id: "did:plc:ana", service: .bluesky, name: "@ana.bsky.social", sources: sources, isSignedIn: signedIn)
}

private let following = Source(id: "bluesky:did:plc:ana:following", kind: .blueskyFollowing, accountID: "did:plc:ana", title: "Following", colorIndex: 0)
private let feed = Source(id: "bluesky:did:plc:ana:feed", kind: .blueskyFeed, accountID: "did:plc:ana", title: "Feed", colorIndex: 0)

private func state(_ source: Source, _ problem: SourceProblem?, since date: Date? = nil) -> SourceFetchState {
    var state = SourceFetchState(sourceID: source.id)
    state.problem = problem
    state.problemSince = date
    return state
}

@MainActor
@Test func aSammyAccountWithoutFeedsCanBeNotifiedAgainAfterSigningIn() {
    var inbox = Accounts.Account(id: "reader@example.com", service: .sammy, name: "Inbox", sources: [], isSignedIn: true)
    inbox.isRefused = true
    let first = SignInNotices.stillNotified([inbox.id], accounts: [inbox], states: [:])
    #expect(first.contains(inbox.id))
    inbox.isRefused = false
    let recovered = SignInNotices.stillNotified(first, accounts: [inbox], states: [:])
    #expect(!recovered.contains(inbox.id))
    // An account with feeds may still be waiting for the initial state read.
    let other = account(sources: [following])
    #expect(SignInNotices.stillNotified([other.id], accounts: [other], states: [:]).contains(other.id))
    #expect(SignInNotices.stillNotified([other.id], accounts: [other], states: [following.id: state(following, nil)]).isEmpty)
}

@Test func anAccountNeedsSigningInWhenASourceIsSignedOutOrItHasNoSignInHere() {
    let fine = [following.id: state(following, nil), feed.id: state(feed, .offline)]
    #expect(!account(sources: [following, feed]).needsSignIn(fine))
    #expect(account(signedIn: false, sources: [following]).needsSignIn([:]))
    let refused = [following.id: state(following, nil), feed.id: state(feed, .signedOut, since: since)]
    #expect(account(sources: [following, feed]).needsSignIn(refused))
    #expect(account(sources: [following, feed]).signedOutSince(refused) == since)
}

@Test func anAccountWithNoSignInHereMissedPostsSinceItLastFetched() {
    var fetched = state(following, nil)
    fetched.lastSuccessAt = since
    #expect(account(signedIn: false, sources: [following]).signedOutSince([following.id: fetched]) == since)
    // A refusal says it better when there is one.
    let refusedLater = since.addingTimeInterval(600)
    var refused = state(following, .signedOut, since: refusedLater)
    refused.lastSuccessAt = since
    #expect(account(signedIn: false, sources: [following]).signedOutSince([following.id: refused]) == refusedLater)
    #expect(account(sources: [following]).signedOutSince([following.id: fetched]) == nil)
}

@Test func accountNamesAreRememberedForAccountsWithNoSignInHere() throws {
    let defaults = try #require(UserDefaults(suiteName: "AccountNamesTests-\(UUID().uuidString)"))
    let names = AccountNames(defaults: defaults)
    #expect(names.all().isEmpty)
    names.remember(["did:plc:ana": "@ana.bsky.social"])
    names.remember(["42@sammy.example": "ana on sammy.example"])
    names.remember(["did:plc:ana": "@ana.example"])
    #expect(names.all() == ["did:plc:ana": "@ana.example", "42@sammy.example": "ana on sammy.example"])
}

@Test func signingInAsAnotherAccountSaysWhichToUse() {
    let message = signInAgainMessage(for: SignInAgainError.differentAccount("@bob.bsky.social"), account: account(sources: [following]))
    #expect(message == "That's @bob.bsky.social. Sign in as @ana.bsky.social to fix this account.")
}

@Test func onlySammySignInsSync() {
    #expect(Accounts.isMastodonID("@ana@mastodon.social"))
    #expect(!Accounts.isMastodonID("did:plc:ana"))
    #expect(!Accounts.isMastodonID("42@sammy.example"))
    #expect(!Accounts.syncsCredentials("@ana@mastodon.social"))
    #expect(Accounts.syncsCredentials("AbCdEf@sammy.example"))
    #expect(!Accounts.syncsCredentials("did:plc:ana"))
    #expect(!Accounts.syncsCredentials("did:web:ana.example"))
}

#if os(macOS)
import AppKit

/// The Mac's refused-action notice draws inside the timeline, in front of
/// the rows.
@MainActor
@Test func theMacActionNoticeShowsInFrontOfTheTimeline() throws {
    let controller = TimelineViewController(app: .sample(count: 20), viewID: "all", jumps: TimelineJumps(), items: TimelineItems())
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.makeKeyAndOrderFront(nil)
    defer {
        controller.tearDown()
        window.close()
    }
    controller.showNotice("Couldn't remove the bookmark: this account is signed out. Use Sign in again at the top.")
    controller.view.layoutSubtreeIfNeeded()
    let notice = controller.notice
    #expect(!notice.isHidden)
    #expect(notice.alphaValue == 1)
    #expect(notice.frame.height >= 20)
    #expect(controller.view.bounds.contains(notice.frame))
    // In front of the scroll view, so no row covers it.
    let siblings = try #require(notice.superview?.subviews)
    let scroll = try #require(siblings.firstIndex { $0 is NSScrollView })
    #expect(try #require(siblings.firstIndex { $0 === notice }) > scroll)
}
#endif

@Test func socialRequestsCannotStartOffScreen() async throws {
    let http = ActiveSocialHTTP()
    let request = URLRequest(url: URL(string: "https://example.com/")!)
    await #expect(throws: FetchPutOff.self) { try await http.send(request) }
    http.setActive(true)
    http.setActive(false)
    await #expect(throws: FetchPutOff.self) { try await http.sendRefusingRedirects(request) }
}
