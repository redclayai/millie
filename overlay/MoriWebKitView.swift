import AppKit
import WebKit

/// Engine-agnostic navigation/display callbacks delivered by a `MoriWebKitView`
/// to its owning `BrowserTab`.
///
/// ## Why this exists (the delegate-param-type problem)
/// `BrowserEngineView` requires `navDelegate: (any MoriBrowserViewDelegate)?`,
/// and every method of the ObjC `MoriBrowserViewDelegate` takes a concrete
/// `MoriBrowserView *` first parameter — a `MoriWebKitView` cannot satisfy that
/// parameter, and the ObjC protocol must stay byte-identical (see task
/// constraints). The resolution: the WebKit view still *holds* its delegate as
/// `(any MoriBrowserViewDelegate)?` (to conform to `BrowserEngineView`), but it
/// *drives* callbacks through this parallel **Swift** protocol, whose parameter
/// is the engine-agnostic `BrowserEngineView`. `BrowserTab` adopts both: the
/// ObjC one (Chromium, unchanged) and this one (WebKit). At call time the WebKit
/// view does `(navDelegate as? MoriEngineObserver)?.engine(...)`. No ObjC
/// signature change; Chromium's delegate path is untouched.
protocol MoriEngineObserver: AnyObject {
    func engine(_ view: BrowserEngineView, didChangeTitle title: String)
    func engine(_ view: BrowserEngineView, didChangeURL url: String)
    func engine(_ view: BrowserEngineView,
                didChangeLoading isLoading: Bool,
                canGoBack: Bool,
                canGoForward: Bool)
    func engine(_ view: BrowserEngineView, didCommitNavigationToURL url: String)
    func engine(_ view: BrowserEngineView,
                didFinishNavigationToURL url: String,
                httpStatusCode: Int)
    func engine(_ view: BrowserEngineView, didFailLoad errorText: String, failedURL: String)
    func engine(_ view: BrowserEngineView, requestsNewTabWithURL url: String)
    func engine(_ view: BrowserEngineView, didChangeFaviconURL url: String?)
}

/// A `BrowserEngineView` backed by a `WKWebView`, used for protected-media /
/// DRM sites (Netflix, Disney+, Max, Prime Video, Spotify) so they play via
/// Apple FairPlay instead of Chromium's L3-only Widevine. Mounted exactly like
/// `MoriBrowserView` — a plain `NSView` subview of `WebContainerView` — never a
/// child window.
///
/// Config matches the proven Phase-1 spike exactly: Safari user-agent (load-
/// bearing for FairPlay quality), no user gesture required for playback, and a
/// persistent per-profile `WKWebsiteDataStore`.
final class MoriWebKitView: NSView, BrowserEngineView {

    // MARK: Delegate

    /// Held as the protocol type `BrowserEngineView` demands. Delivered callbacks
    /// are routed through `MoriEngineObserver` (see that protocol's docs).
    weak var navDelegate: (any MoriBrowserViewDelegate)?

    private var observer: (any MoriEngineObserver)? {
        navDelegate as? MoriEngineObserver
    }

    // MARK: Engine identity

    /// Stable, unique, NEGATIVE engine id so media attribution broadcast from
    /// Chromium (always >= 0) can never match a WebKit tab.
    let browserIdentifier: Int32
    private static var nextIdentifier: Int32 = -1

    // MARK: Backing web view

    let webView: WKWebView
    private let profileKey: String
    /// Current page zoom tracked for `zoomIn`/`zoomOut`/`resetZoom`.
    private var zoomFactor: Double = 1.0
    /// Mirrors `kZoomStep` semantics loosely; WebKit zoom is linear so we use a
    /// simple multiplicative step like Safari's ⌘+/⌘-.
    private static let zoomStep = 0.1
    private var pageIsHidden = false
    private var observations: [NSKeyValueObservation] = []
    private var activeFind: String = ""

    /// The Safari UA string from the spike — load-bearing for FairPlay 1080p.
    static let safariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 " +
        "(KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    init(url urlString: String, profileKey: String) {
        self.profileKey = profileKey
        self.browserIdentifier = MoriWebKitView.nextIdentifier
        MoriWebKitView.nextIdentifier -= 1

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WebKitStores.shared.store(forProfileKey: profileKey)
        // FairPlay/EME still needs a real interaction to license; this only
        // removes the synthetic-gesture requirement for <video>.play().
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true

        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.customUserAgent = MoriWebKitView.safariUserAgent
        webView.allowsBackForwardNavigationGestures = true

        super.init(frame: .zero)

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.width, .height]
        webView.frame = bounds
        addSubview(webView)

        installObservations()

        if let url = Self.sanitizedURL(urlString) {
            webView.load(URLRequest(url: url))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    // MARK: KVO → MoriEngineObserver

    private func installObservations() {
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                guard let self else { return }
                self.observer?.engine(self, didChangeTitle: wv.title ?? "")
            },
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                guard let self else { return }
                let s = wv.url?.absoluteString ?? ""
                if !s.isEmpty { self.observer?.engine(self, didChangeURL: s) }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                guard let self else { return }
                self.observer?.engine(self,
                                      didChangeLoading: wv.isLoading,
                                      canGoBack: wv.canGoBack,
                                      canGoForward: wv.canGoForward)
            },
        ]
    }

    private static func sanitizedURL(_ string: String) -> URL? {
        if let u = URL(string: string), u.scheme != nil { return u }
        return URL(string: "https://\(string)")
    }

    // MARK: BrowserEngineView — Navigation

    func loadURL(_ url: String) {
        guard let u = Self.sanitizedURL(url) else { return }
        webView.load(URLRequest(url: u))
    }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func reloadIgnoringCache() { webView.reloadFromOrigin() }
    func stopLoading() { webView.stopLoading() }

    func liveURL() -> String { webView.url?.absoluteString ?? "" }
    var currentURL: String { webView.url?.absoluteString ?? "" }

    // MARK: BrowserEngineView — Lifecycle / visibility

    /// WebKit views have no renderer-discard discipline to protect; they are
    /// cheap to keep alive and never auto-slept, so always "safe".
    func canSafelySuspend() -> Bool { true }
    func wakeBrowser() { /* no-op: WebKit tabs are never slept/discarded */ }

    func setWebWindowVisible(_ visible: Bool) {
        webView.isHidden = !visible
    }

    /// WebKit has no public page-occlusion / `document.hidden` driver. We only
    /// record the state; deliberately we do NOT pause media when hidden, so a
    /// backgrounded Spotify/music tab keeps playing (pausing on hide would stop
    /// background audio on every tab switch). A hidden `WKWebView` out of the
    /// visible window is throttled by the OS anyway. (Flagged: not equivalent to
    /// Chromium's `setPageHidden`, which flips real `document.hidden` and drives
    /// auto-PiP-on-tab-switch.)
    func setPageHidden(_ hidden: Bool) {
        pageIsHidden = hidden
    }

    func closeBrowser() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        // Drop the page so media/audio stops immediately.
        webView.loadHTMLString("", baseURL: nil)
        webView.removeFromSuperview()
    }

    // MARK: BrowserEngineView — Tab / audio state

    /// Pinning is a Chromium TabStripModel concern; nothing to mirror in WebKit.
    func setTabPinned(_ pinned: Bool) { /* no-op */ }

    func setAudioMuted(_ muted: Bool) {
        // Preferred: the private `_muted` property WebKit exposes via KVC (the
        // trick Safari-embedders use). Guarded by `responds(to:)` so a future SDK
        // that drops it degrades to the JS path instead of throwing.
        if webView.responds(to: NSSelectorFromString("_setMuted:")) {
            webView.setValue(muted, forKey: "_muted")
            return
        }
        // Fallback: mute every media element directly.
        let js = "document.querySelectorAll('video,audio').forEach(m=>{m.muted=\(muted ? "true" : "false")});"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: BrowserEngineView — Focus

    /// Only grab first responder when this view is actually the visible,
    /// in-window tab — never while hidden/deselected, which would steal the
    /// keyboard from the selected tab (the Web-Panels focus-steal class of bug).
    func focusBrowser() {
        guard canTakeFocusNow() else { return }
        webView.window?.makeFirstResponder(webView)
    }

    /// WebKit has no "focus the chrome without blurring the page's focused
    /// element" distinction (that split exists only in Chromium's RenderWidget
    /// path), so this is the same guarded first-responder grab.
    func takeKeyboardFocusPreservingPage() {
        focusBrowser()
    }

    private func canTakeFocusNow() -> Bool {
        guard let window = webView.window, !webView.isHidden, !isHidden else { return false }
        // Don't fight a text field (omnibox/find/AI composer) for the keyboard.
        if let fr = window.firstResponder as? NSView,
           fr is NSTextView || fr is NSTextField { return false }
        return true
    }

    // MARK: BrowserEngineView — Zoom

    func zoomIn() {
        zoomFactor = min(zoomFactor + Self.zoomStep, 3.0)
        webView.pageZoom = CGFloat(zoomFactor)
    }
    func zoomOut() {
        zoomFactor = max(zoomFactor - Self.zoomStep, 0.5)
        webView.pageZoom = CGFloat(zoomFactor)
    }
    func resetZoom() {
        zoomFactor = 1.0
        webView.pageZoom = 1.0
    }
    /// Absolute zoom (used by `BrowserTab.setZoomFactor`); not on the protocol
    /// but called via a `MoriWebKitView` downcast.
    func setZoomFactor(_ factor: Double) {
        zoomFactor = min(max(factor, 0.25), 5.0)
        webView.pageZoom = CGFloat(zoomFactor)
    }

    // MARK: BrowserEngineView — Find-in-page

    func findText(_ text: String, forward: Bool) {
        activeFind = text
        let cfg = WKFindConfiguration()
        cfg.backwards = !forward
        cfg.caseSensitive = false
        cfg.wraps = true
        webView.find(text, configuration: cfg) { [weak self] result in
            guard let self else { return }
            // WebKit's WKFindResult exposes only matchFound (no ordinal/total),
            // so report 1-of-1 on a hit and 0-of-0 on a miss. (Flagged: match
            // ordinals are a Chromium-only capability.)
            let found = result.matchFound
            DispatchQueue.main.async {
                (self.navDelegate as? BrowserTab)?.engineDidUpdateFind(
                    ordinal: found ? 1 : 0, count: found ? 1 : 0)
            }
        }
    }

    func stopFinding(_ clearSelection: Bool) {
        activeFind = ""
        if clearSelection {
            webView.evaluateJavaScript("window.getSelection&&window.getSelection().removeAllRanges();",
                                       completionHandler: nil)
        }
    }

    // MARK: BrowserEngineView — DevTools / print

    func showDevTools() {
        // WKWebView has no DevTools window to open. In debug builds we at least
        // make the view inspectable via Safari's Develop menu.
        enableInspectionIfDebug()
    }
    func toggleDevTools() { enableInspectionIfDebug() }

    private func enableInspectionIfDebug() {
        #if DEBUG
        if #available(macOS 13.3, *) { webView.isInspectable = true }
        #endif
    }

    func printPage() {
        let op = webView.printOperation(with: NSPrintInfo.shared)
        op.view?.frame = webView.bounds
        op.run()
    }

    // MARK: BrowserEngineView — Media

    func sendMediaCommand(_ action: String, value: Double) {
        let js: String
        switch action {
        case "play":
            js = "var m=document.querySelector('video,audio'); if(m){m.play&&m.play();}"
        case "pause":
            js = "document.querySelectorAll('video,audio').forEach(m=>{try{m.pause()}catch(e){}});"
        case "seek":
            js = "var m=document.querySelector('video,audio'); if(m){m.currentTime=\(value);}"
        default:
            return
        }
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: BrowserEngineView — Engine identity / Peek plumbing

    /// Peek orphan adoption is a Chromium `window.open` engine detail; WebKit has
    /// no equivalent waiting-orphan pool, so it never adopts.
    func readoptPeekOrphan(forURL url: String) -> Bool { false }

    func peekURLDiagnostics() -> String {
        "WebKit engine; url=\(currentURL.isEmpty ? "(none)" : currentURL); loading=\(webView.isLoading)"
    }
}

// MARK: - WKNavigationDelegate

extension MoriWebKitView: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let url = webView.url?.absoluteString ?? ""
        observer?.engine(self, didCommitNavigationToURL: url)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        observer?.engine(self,
                         didChangeLoading: true,
                         canGoBack: webView.canGoBack,
                         canGoForward: webView.canGoForward)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let url = webView.url?.absoluteString ?? ""
        observer?.engine(self, didFinishNavigationToURL: url, httpStatusCode: 200)
        observer?.engine(self,
                         didChangeLoading: false,
                         canGoBack: webView.canGoBack,
                         canGoForward: webView.canGoForward)
        // Best-effort favicon: hand the standard well-known path to the tab's
        // existing remote-favicon loader (real <link rel=icon> discovery is a
        // Chromium capability we don't mirror).
        if let host = SiteBrand.host(from: url) {
            observer?.engine(self, didChangeFaviconURL: "https://\(host)/favicon.ico")
        }
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        reportFailure(error, webView: webView)
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        reportFailure(error, webView: webView)
    }

    private func reportFailure(_ error: Error, webView: WKWebView) {
        let ns = error as NSError
        // -999 (NSURLErrorCancelled) is a normal stop()/redirect, not a failure.
        if ns.code == NSURLErrorCancelled { return }
        observer?.engine(self,
                         didFailLoad: ns.localizedDescription,
                         failedURL: webView.url?.absoluteString ?? "")
        observer?.engine(self,
                         didChangeLoading: false,
                         canGoBack: webView.canGoBack,
                         canGoForward: webView.canGoForward)
    }
}

// MARK: - WKUIDelegate (target=_blank / window.open → new tab)

extension MoriWebKitView: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // A new-window gesture: open it as a normal Millie tab instead of a popup
        // WKWebView, mirroring Chromium's requestsNewTabWithURL.
        if let url = navigationAction.request.url, navigationAction.targetFrame == nil {
            observer?.engine(self, requestsNewTabWithURL: url.absoluteString)
        }
        return nil
    }
}
