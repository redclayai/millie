import Foundation

/// Which engine backs a given tab. Chromium is the default for everything;
/// WebKit is used only for DRM/streaming sites that need Apple FairPlay (see
/// `docs/research-drm-sidepanel.md`, ADR 1).
enum BrowserEngineKind {
    case chromium
    case webkit
}

/// Static list of protected-media ("DRM / streaming") sites that should play
/// through the WKWebView/FairPlay engine instead of Chromium's (L3-only,
/// VMP-less) Widevine. Mirrors Cra's `ProtectedMediaSites`.
///
/// Matching is by registrable-ish host: a listed host matches itself and any
/// subdomain of it (so `www.netflix.com` and `beta.music.apple.com` both hit).
/// Prime Video is special-cased: Amazon's video lives under both
/// `primevideo.com` (all subdomains) and `amazon.<tld>/gp/video` — so for an
/// `amazon.*` host only the `/gp/video` path is treated as protected, to avoid
/// routing all of Amazon shopping to WebKit.
enum ProtectedMediaSites {
    /// Hosts whose entire site (and subdomains) is protected media.
    static let hosts: [String] = [
        "netflix.com",
        "disneyplus.com",
        "max.com",
        "primevideo.com",
        "peacocktv.com",
        "open.spotify.com",
    ]

    /// Amazon storefront TLD roots whose `/gp/video` section is Prime Video.
    /// (Host suffixes; subdomains of these also match.)
    private static let amazonVideoHosts: [String] = [
        "amazon.com",
        "amazon.co.uk",
        "amazon.de",
        "amazon.co.jp",
        "amazon.ca",
        "amazon.fr",
        "amazon.it",
        "amazon.es",
        "amazon.com.au",
        "amazon.in",
    ]

    /// True when `host` equals `suffix` or is a subdomain of it.
    private static func hostMatches(_ host: String, suffix: String) -> Bool {
        host == suffix || host.hasSuffix("." + suffix)
    }

    /// Normalized host for a URL (lowercased, no leading `www.`); nil when the
    /// URL has no host. Matches `SiteBrand.host(from:)`.
    private static func host(for urlString: String) -> String? {
        SiteBrand.host(from: urlString)
    }

    /// Whether a URL points at a protected-media site, independent of the user's
    /// opt-out preference. Pure; safe to call from any thread/actor.
    static func isProtected(urlString: String) -> Bool {
        guard let host = host(for: urlString) else { return false }
        if hosts.contains(where: { hostMatches(host, suffix: $0) }) { return true }
        // Prime Video on an Amazon storefront: only the /gp/video path.
        if amazonVideoHosts.contains(where: { hostMatches(host, suffix: $0) }) {
            let path = URLComponents(string: urlString)?.path ?? ""
            if path.hasPrefix("/gp/video") || path.hasPrefix("/Amazon-Video") { return true }
        }
        return false
    }

    /// The engine a URL should load in, honoring the global opt-out toggle and
    /// the per-site allow/deny list. This is the single decision point used by
    /// `BrowserTab`'s engine mint and `BrowserStore`'s reopen-on-navigate.
    ///
    /// Reads preferences straight from `UserDefaults` (not the `@MainActor`
    /// store) so it is synchronous and callable from the non-isolated
    /// `engineView` getter.
    static func engine(forURL urlString: String) -> BrowserEngineKind {
        guard let host = host(for: urlString) else { return .chromium }
        if isProtected(urlString: urlString) {
            // Statically-listed protected host: WebKit unless the master switch
            // is off or the user denylisted this host.
            return ProtectedMediaStore.routingDecision(forHost: host)
        }
        // Unlisted host: Chromium unless the user manually allow-listed it (the
        // "use the streaming engine for this site too" mixed-site opt-in).
        return ProtectedMediaStore.manualAllowlistEngine(forHost: host)
    }
}
