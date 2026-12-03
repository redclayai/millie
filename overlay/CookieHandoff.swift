import Foundation
import WebKit

/// One-time cookie copy from a live Chromium tab into a profile's WebKit store,
/// run when a Chromium tab is reopened in the WebKit/FairPlay engine for a
/// protected-media host. Mirrors Cra's `ProtectedVideoHandoff`: there is NO live
/// shared session — this is a single best-effort seed so the user is more likely
/// to arrive already signed in; on failure or timeout the page loads anyway and
/// the user signs in again (the ADR explicitly accepts this).
///
/// ## Capability & the HttpOnly gap (flagged for the integrator)
/// The ADR calls for CDP `Network.getAllCookies`. The overlay's Swift surface
/// does NOT currently expose any cookie export — `mori_chrome_bridge.mm` keeps
/// cookies inside the browser-process `CookieManager`
/// (`GetCookieManagerForBrowserProcess()`), used only by `clearCookies` /
/// `flushCookies`, and `evaluateJavaScript` runs `ExecuteJavaScriptForTests`,
/// not a general CDP dispatcher. Adding a real cookie-export method is a
/// Chromium-side (`.mm`) change, which is out of scope for this Swift-only
/// branch, so this ships a pure-Swift path:
///   1. If `MoriBrowserView` ever gains a `exportCookiesForHost:completion:`
///      bridge method (recommended: wrap `GetCookieManagerForBrowserProcess()
///      ->GetCookieList`, or a CDP `Network.getAllCookies`), it is used
///      automatically via `responds(to:)`.
///   2. Otherwise it falls back to `document.cookie`, which captures only
///      NON-HttpOnly cookies. Most streaming session/auth cookies ARE HttpOnly,
///      so expect "first visit re-signs-in" until the bridge method exists.
/// Either way the handoff is capped at 2 s and the page loads regardless.
enum CookieHandoff {

    /// Seed `host`'s cookies from the live Chromium `source` into `store`, then
    /// call `completion` on the main queue. Always calls `completion` exactly
    /// once — on success, failure, or `timeout` (default 2 s).
    @MainActor
    static func seed(fromChromium source: MoriBrowserView,
                     host: String,
                     into store: WKWebsiteDataStore,
                     timeout: TimeInterval = 2.0,
                     completion: @escaping () -> Void) {
        var finished = false
        func finishOnce() {
            guard !finished else { return }
            finished = true
            completion()
        }

        // Hard timeout: load regardless after `timeout`.
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finishOnce() }

        fetchCookies(fromChromium: source, host: host) { cookies in
            guard !finished else { return }   // timeout already fired
            seedCookies(cookies, into: store) { finishOnce() }
        }
    }

    // MARK: - Cookie fetch (bridge method if present, else document.cookie)

    @MainActor
    private static func fetchCookies(fromChromium source: MoriBrowserView,
                                     host: String,
                                     completion: @escaping ([HTTPCookie]) -> Void) {
        // (1) Future bridge method: exportCookiesForHost:completion: returning an
        //     NSArray of HTTPCookie. Used automatically once the integrator adds
        //     it. Invoked dynamically so this file compiles without it.
        let sel = NSSelectorFromString("exportCookiesForHost:completion:")
        if source.responds(to: sel) {
            typealias Handler = @convention(block) ([HTTPCookie]?) -> Void
            let handler: Handler = { cookies in
                let filtered = filterForHost(cookies ?? [], host: host)
                DispatchQueue.main.async { completion(filtered) }
            }
            let block = unsafeBitCast(handler as Handler, to: AnyObject.self)
            _ = source.perform(sel, with: host, with: block)
            return
        }

        // (2) Pure-Swift fallback: document.cookie (non-HttpOnly only).
        source.evaluateJavaScript("document.cookie") { result, _ in
            let raw = (result as? String) ?? ""
            let cookies = cookiesFromDocumentCookie(raw, host: host)
            DispatchQueue.main.async { completion(cookies) }
        }
    }

    /// Keep only cookies for `host` (or a parent domain of it), and drop
    /// `google.com` cookies (Cra does this — auth redirects pull in unrelated
    /// Google SSO cookies).
    private static func filterForHost(_ cookies: [HTTPCookie], host: String) -> [HTTPCookie] {
        cookies.filter { cookie in
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            if domain.hasSuffix("google.com") { return false }
            return host == domain || host.hasSuffix("." + domain) || domain.hasSuffix("." + host) || domain == host
        }
    }

    /// Build `HTTPCookie`s from a `document.cookie` string (`a=1; b=2`). These
    /// carry no domain/path/flags, so we synthesize host-scoped, secure,
    /// session cookies.
    private static func cookiesFromDocumentCookie(_ raw: String, host: String) -> [HTTPCookie] {
        guard !raw.isEmpty, host.lowercased() != "google.com",
              !host.lowercased().hasSuffix(".google.com") else { return [] }
        var out: [HTTPCookie] = []
        for pair in raw.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[trimmed.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...])
            guard !name.isEmpty else { continue }
            if let cookie = HTTPCookie(properties: [
                .name: name,
                .value: value,
                .domain: host,
                .path: "/",
                .secure: "TRUE",
            ]) {
                out.append(cookie)
            }
        }
        return out
    }

    // MARK: - Cookie seed into WKWebsiteDataStore

    @MainActor
    private static func seedCookies(_ cookies: [HTTPCookie],
                                    into store: WKWebsiteDataStore,
                                    completion: @escaping () -> Void) {
        guard !cookies.isEmpty else { completion(); return }
        let jar = store.httpCookieStore
        let group = DispatchGroup()
        for cookie in cookies {
            group.enter()
            jar.setCookie(cookie) { group.leave() }
        }
        group.notify(queue: .main) { completion() }
    }
}
