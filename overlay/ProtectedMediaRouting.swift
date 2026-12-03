import SwiftUI

/// Protected-media engine routing: when a Chromium tab navigates into a DRM /
/// streaming host (Netflix, Disney+, Max, Prime Video, Spotify) it is reopened
/// on the WebKit/FairPlay engine at the same URL, same tab, after a one-time
/// cookie handoff. Mirrors Cra's `BrowserManager.switchToSafariEngine`.
///
/// ## Reopen hook (flagged)
/// Cra stops a protected navigation *before the request leaves* and reopens in
/// WebKit. Millie's overlay exposes NO before-navigation / decide-policy hook —
/// the earliest callback carrying the real destination URL is `didCommit`
/// (`didStart` reports the engine's stale previous URL; see the Safe-Browsing
/// comment in `BrowserTab.browserView(_:didCommitNavigationToURL:)`). So this is
/// the best-effort **didCommit swap**: the Chromium page has already begun
/// committing, we `stop()` it (exactly as Safe Browsing does) and reopen in
/// WebKit. A clean pre-navigation reopen would require a Chromium
/// navigation-throttle (a `.mm`/tree change), deliberately out of scope here —
/// this is the seam where that throttle would call `reopenInWebKit`.
extension BrowserStore {

    /// If `url` (freshly committed in Chromium) is a protected-media host and the
    /// opt-out allows it, stop the Chromium load, hand off cookies, and reopen
    /// this tab on WebKit. Returns `true` when it diverted (the caller then skips
    /// its normal post-navigation work). No-op (returns `false`) for non-
    /// protected hosts, so the Chromium path stays byte-identical for them.
    @discardableResult
    func maybeReopenInWebKit(for tab: BrowserTab, url: String) -> Bool {
        guard tab.engineKind == .chromium,
              ProtectedMediaSites.engine(forURL: url) == .webkit,
              let source = tab.engineView as? MoriBrowserView,
              let host = SiteBrand.host(from: url) else { return false }

        // Stop the Chromium load so the protected site doesn't render its
        // "unsupported browser" / low-quality fallback while engines swap.
        tab.stop()
        ToastCenter.shared.show("Opening in the streaming engine…",
                                icon: "play.rectangle.on.rectangle", style: .info)

        // WebKit store access + cookie handoff are MainActor-isolated; hop like
        // the other store calls in BrowserStore. The seed is capped at 2 s and
        // reopens regardless (first visit may re-sign-in).
        Task { @MainActor in
            let store = WebKitStores.shared.store(forProfileKey: tab.profileKey)
            CookieHandoff.seed(fromChromium: source, host: host, into: store) {
                tab.reopenInWebKit(url: url)
            }
        }
        return true
    }
}
