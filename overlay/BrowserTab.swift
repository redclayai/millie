import SwiftUI
import AppKit

/// One browser tab. Owns a native `MoriBrowserView` (a live CEF browser) and
/// republishes its navigation state for SwiftUI. The native view is created
/// lazily so background/unopened tabs stay cheap.
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id: UUID

    @Published var title: String
    /// User-assigned sidebar name. When set (non-empty) it overrides the live
    /// page title for display; nil means "follow the page title". Persisted.
    @Published var customTitle: String?
    @Published var urlString: String
    /// For a tab that lives in a folder: the canonical/original URL it had when
    /// it was added. Clicking the folder icon resets the tab here. Nil for tabs
    /// never placed in a folder (reset then falls back to the site origin).
    var folderHomeURL: String?
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var faviconURL: String?
    /// The real site favicon, downloaded and decoded by Chromium (any format).
    /// Preferred over `faviconURL` for display; `faviconURL` remains the
    /// fallback (and the value reported to extensions / persisted).
    @Published var faviconImage: NSImage?
    @Published var didFail: Bool = false
    /// Human-readable failure reason from the last failed navigation, surfaced
    /// in the error overlay. Cleared whenever a new load begins.
    @Published var failError: String = ""

    /// Find-in-page results for the active query (1-based active match, total).
    @Published var findOrdinal: Int = 0
    @Published var findCount: Int = 0

    /// Page zoom as a percentage (100 = default). Tracked on the Swift side so
    /// the chrome can show it: CEF zoom is logarithmic (factor = 1.2^level) and
    /// every zoom command routes through the methods below, so mirroring the
    /// level here stays in sync without a native readback.
    @Published private(set) var zoomPercent: Int = 100
    /// Mirrors `kZoomStep` in MoriBrowserView.mm.
    private static let zoomStep = 0.5
    private var zoomLevel: Double = 0 {
        didSet { zoomPercent = Int((pow(1.2, zoomLevel) * 100).rounded()) }
    }

    /// The name shown for this tab in the sidebar: the user's custom title if
    /// set, otherwise the live page title.
    var displayTitle: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        return title.isEmpty ? "New Tab" : title
    }

    /// The address shown in the omnibox while the user is *not* editing it.
    var displayURL: String {
        if urlString == "about:blank" { return "" }
        if BrowserSettings.isInternalPage(urlString) { return "" }
        return urlString
    }

    /// Callback set by the store so a tab can request opening a sibling tab
    /// (popups / target=_blank).
    var onRequestNewTab: ((String) -> Void)?
    /// Fired when persisted metadata (URL, title, favicon) changes so the
    /// store can schedule a session save.
    var onMetadataChanged: ((BrowserTab) -> Void)?
    /// Fired on each main-frame navigation commit so the store can apply Air
    /// Traffic Control routing rules.
    var onDidNavigate: ((BrowserTab, String) -> Void)?

    /// Tracks whether DevTools was auto-opened for the current run of localhost
    /// navigation, so the store opens it once on entry (not on every in-site
    /// navigation). Reset when the tab leaves localhost. See
    /// `BrowserStore.maybeAutoOpenDevTools`.
    var devToolsAutoOpenedForLocalhost = false

    /// True when `urlString` points at a local development server — exactly
    /// localhost / 127.0.0.1 / ::1, or a host ending in `.localhost` / `.test`.
    static func isLocalDevHost(_ urlString: String) -> Bool {
        guard var host = URLComponents(string: urlString)?.host?.lowercased() else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" { return true }
        return host.hasSuffix(".localhost") || host.hasSuffix(".test")
    }

    /// Fired when a navigation is stopped because the destination is on the
    /// phishing/malware blocklist, so the store can raise the interstitial.
    var onThreatBlocked: ((BrowserTab, String) -> Void)?
    /// Fired when the ENGINE tears down this tab's WebContents (page called
    /// `window.close()`, or the renderer crashed) — as opposed to Millie closing
    /// it. The store wires this to dismiss a peek / close a normal tab so the UI
    /// doesn't linger over a dead web view.
    var onEngineClose: (() -> Void)?
    /// Hosts the user chose to visit despite a Safe Browsing block (per tab).
    var bypassedThreatHosts: Set<String> = []

    /// Set while a Peek promote (⌘↩ / Split View) is retrying for a URL that
    /// hasn't committed yet. Guards `promoteWhenReady` so mashing the control
    /// during the retry window starts one retry chain, not one per press —
    /// each extra press used to spawn its own chain that independently timed
    /// out and toasted, stacking duplicate "still loading" pills.
    var isPromotingPeek: Bool = false

    /// The native CEF-backed view, exposed to callers as `BrowserEngineView` so
    /// the tab layer stays engine-agnostic (Chromium is the only engine today).
    /// Created lazily on first `realize()` and recreated transparently after
    /// `sleep()` discards it to reclaim memory. Only ever touched for realized
    /// tabs, so reading it never forces an unwanted CEF browser into existence
    /// behind the caller's back.
    var engineView: BrowserEngineView {
        if let existing = _engineView { return existing }
        let view: BrowserEngineView
        // Protected-media hosts (Netflix, Disney+, Max, Prime Video, Spotify)
        // load through the WebKit/FairPlay engine; everything else stays on
        // Chromium (byte-identical to before). A tab typed/restored/opened
        // directly at a protected host mints WebKit from the start — no cookie
        // handoff needed (fresh tab). A Chromium tab that *navigates into* a
        // protected host is reopened via `BrowserStore.maybeReopenInWebKit`.
        if ProtectedMediaSites.engine(forURL: urlString) == .webkit {
            let wk = MoriWebKitView(url: urlString, profileKey: profileKey)
            wk.navDelegate = self
            view = wk
        } else {
            let chromium = MoriBrowserView(url: urlString)
            // Must be set before the view enters a window: the engine tab (and
            // thus its profile/cookie jar) is created lazily in
            // viewDidMoveToWindow.
            chromium.profileKey = profileKey
            chromium.navDelegate = self
            view = chromium
        }
        _engineView = view
        return view
    }
    private var _engineView: BrowserEngineView?

    /// Which engine currently backs this tab (nil engine → Chromium default).
    var engineKind: BrowserEngineKind {
        _engineView is MoriWebKitView ? .webkit : .chromium
    }

    /// Engine profile key isolating this tab's cookies/cache/storage (see
    /// MoriBrowserView.profileKey). Set from the owning Space's Profile at
    /// creation; "default" = primary profile. Persisted across restarts.
    var profileKey: String = "default"

    private var isRealized = false
    private var desiredChromePinnedState = false

    /// True while the tab is "asleep": its CEF browser has been discarded to
    /// free memory. It keeps its URL/title/favicon and reloads the last URL when
    /// next selected (`realize()` recreates the native view).
    @Published private(set) var isAsleep: Bool = false

    /// True while the tab has been torn off into its own chrome-less window. Its
    /// `engineView` is reparented into that window, so the main window's
    /// WebContainerView must not also mount it.
    @Published var isDetached: Bool = false

    /// When the user last viewed/interacted with this tab. Drives the
    /// auto-sleep and auto-archive maintenance passes.
    @Published var lastAccessedAt: Date = Date()

    /// User opted this tab out of sleeping/archiving ("Keep Awake"). Exempts it
    /// from auto-sleep, "Sleep Background Tabs", manual sleep, and auto-archive.
    @Published var keepAwake: Bool = false

    /// True while this tab is showing the distraction-free Reader view.
    @Published private(set) var readerActive: Bool = false

    /// True while the page is producing audible sound.
    @Published private(set) var isAudible: Bool = false
    /// True while this tab's audio is muted.
    @Published private(set) var isMuted: Bool = false

    /// Mute or unmute this tab's audio.
    func toggleMute() {
        guard isRealized else { return }
        let muted = !isMuted
        engineView.setAudioMuted(muted)
        isMuted = muted
    }

    /// Toggle Reader Mode: extract + restyle the article, or reload to restore.
    func toggleReader() {
        guard isRealized else { return }
        if readerActive {
            readerActive = false
            reload()
            return
        }
        Task { @MainActor in
            let ok = (try? await evaluateJavaScript(ReaderScripts.enable)) as? Bool ?? false
            if ok {
                readerActive = true
            } else {
                ToastCenter.shared.show("No article found to read",
                                        icon: "doc.plaintext", style: .warning)
            }
        }
    }

    init(id: UUID = UUID(), url: String, title: String = "New Tab",
         profileKey: String = "default") {
        self.id = id
        self.urlString = url
        self.title = title
        self.profileKey = profileKey
        super.init()
    }

    /// Force the native engine view into existence, waking a sleeping tab in the
    /// process. Returns the engine as the `BrowserEngineView` protocol: it may be
    /// Chromium (`MoriBrowserView`) or WebKit (`MoriWebKitView`). BrowserTab's
    /// own Chromium-only internals (JavaScript eval, absolute zoom, image
    /// copy/save/inspect) downcast at their call site and degrade for WebKit.
    @discardableResult
    func realize() -> BrowserEngineView {
        isRealized = true
        if isAsleep {
            isAsleep = false
            _engineView?.wakeBrowser()
        }
        let view = engineView
        view.setTabPinned(desiredChromePinnedState)
        return view
    }

    /// Reopen this tab on the WebKit/FairPlay engine at `url` (protected-media
    /// reopen, Cra-style). Tears down the live Chromium engine and re-mints via
    /// the `engineView` getter, which picks WebKit because `url` is a protected
    /// host. The cookie handoff must already have run (see
    /// `BrowserStore.maybeReopenInWebKit`).
    func reopenInWebKit(url: String) {
        _engineView?.sendMediaCommand("pause", value: 0)
        _engineView?.closeBrowser()
        _engineView = nil
        isRealized = false
        isAsleep = false
        load(url)   // mints the WebKit engine (url is protected) and loads it
    }

    var hasRealized: Bool { isRealized }

    /// Diagnostic: whether a live native view exists WITHOUT creating one (reading
    /// `engineView` lazily mints a fresh empty instance, which would mask the
    /// "the displayed view isn't the one promote inspects" bug).
    var hasLiveBrowserView: Bool { _engineView != nil }

    /// Record that the user just viewed / interacted with this tab.
    func markAccessed() {
        lastAccessedAt = Date()
    }

    /// Discard an eligible renderer while retaining its Chromium tab and history.
    /// Wake the existing navigation controller on next `realize()`.
    /// No-op for an unrealized or already-sleeping tab.
    @discardableResult
    func sleep() -> Bool {
        guard isRealized, !isAsleep, let view = _engineView as? MoriBrowserView,
              view.sleepBrowser() else { return false }
        // Keep the logical Chromium tab and its navigation controller. Discard
        // releases the renderer while preserving back/forward and page state.
        isAsleep = true
        isLoading = false
        findOrdinal = 0
        findCount = 0
        return true
    }

    var canSafelyAutoArchive: Bool {
        !isRealized || isAsleep || (_engineView?.canSafelySuspend() ?? false)
    }

    /// A deliberate profile reassignment requires a fresh storage partition.
    func resetBrowserForProfileChange() {
        _engineView?.closeBrowser()
        _engineView = nil
        isRealized = false
        isAsleep = true
        isLoading = false
        canGoBack = false
        canGoForward = false
        isAudible = false
        isMuted = false
    }

    func setChromePinned(_ pinned: Bool) {
        desiredChromePinnedState = pinned
        if isRealized {
            engineView.setTabPinned(pinned)
        }
    }

    // MARK: Navigation passthrough

    func load(_ url: String) {
        let target = MoriURLRewriter.rewrite(url)
        urlString = target
        didFail = false
        failError = ""
        markAccessed()
        onMetadataChanged?(self)
        realize().loadURL(target)
    }

    func goBack() { engineView.goBack() }
    func goForward() { engineView.goForward() }
    func reload() {
        didFail = false
        engineView.reload()
    }
    func reloadIgnoringCache() {
        didFail = false
        engineView.reloadIgnoringCache()
    }
    func stop() { engineView.stopLoading() }
    func focus() { engineView.focusBrowser() }

    // MARK: Site Boosts (per-site CSS/JS + zaps)

    /// Apply this page's site Boost (custom CSS/JS + zapped elements), if any.
    /// Idempotent: safe to call on every commit/finish callback.
    func applyBoosts() {
        guard isRealized,
              let script = BoostStore.shared.injectionScript(forURL: urlString)
        else { return }
        Task { @MainActor in _ = try? await evaluateJavaScript(script) }
    }

    /// Inject the click-to-zap element picker overlay into the live page.
    func injectZapPicker() {
        guard isRealized else { return }
        Task { @MainActor in _ = try? await evaluateJavaScript(BoostScripts.zapPicker) }
    }

    /// Tear down the zap picker and return the selectors the user clicked.
    func collectZaps() async -> [String] {
        guard isRealized,
              let result = try? await evaluateJavaScript(BoostScripts.collectZaps)
        else { return [] }
        return (result as? [Any])?.compactMap { $0 as? String } ?? []
    }

    // MARK: Link/image context menu

    /// Install the page-side contextmenu listener that captures the link/image
    /// under the cursor and suppresses Chrome's native menu when we'll show ours.
    func installContextMenuHook() {
        guard isRealized else { return }
        Task { @MainActor in _ = try? await evaluateJavaScript(WebContextScripts.listener) }
    }

    /// Install the media agent that powers the sidebar player and PiP. Idempotent
    /// per document in Millie's isolated media world; `BrowserStore` polls
    /// `window.__moriMediaState()` from that same world afterwards.
    func installMediaAgent() {
        guard isRealized else { return }
        Task { @MainActor in _ = try? await evaluateMediaJavaScript(MediaAgentScripts.agent) }
    }

    /// On Chrome Web Store extension pages, make the store's own "Add to Chrome"
    /// button install into Millie (see WebStoreScripts). Idempotent per document.
    func installWebStoreHook() {
        guard isRealized else { return }
        Task { @MainActor in _ = try? await evaluateJavaScript(WebStoreScripts.enhance) }
    }

    /// Read (and clear) an extension id the user asked to install via the
    /// enhanced store button; nil when nothing is pending.
    func readWebStoreInstallRequest() async -> String? {
        guard isRealized,
              let result = try? await evaluateJavaScript(WebStoreScripts.read),
              let id = result as? String, !id.isEmpty else { return nil }
        return id
    }

    /// Read (and clear) the most recent right-click target. A non-nil result
    /// means the click landed on web content — link, image, text selection, or
    /// bare page — and the caller picks which menu to show. Returns nil only
    /// when no page-side contextmenu was captured (e.g. a right-click outside
    /// the web view), so selection/empty-page clicks still get a menu.
    func readContextMenuTarget() async -> LinkImageContextTarget? {
        guard isRealized,
              let result = try? await evaluateJavaScript(WebContextScripts.read),
              let dict = result as? [String: Any]
        else { return nil }
        let link = (dict["link"] as? String) ?? ""
        let image = (dict["image"] as? String) ?? ""
        return LinkImageContextTarget(
            linkURL: link.isEmpty ? nil : link,
            linkText: (dict["linkText"] as? String) ?? "",
            imageURL: image.isEmpty ? nil : image,
            selection: (dict["selection"] as? String) ?? "")
    }

    /// Copy the image under `windowPoint` (window coordinates) to the pasteboard
    /// via Chromium's native pipeline. Operates on the already-decoded bitmap,
    /// so it's immune to page CORS. Returns false when there's no live browser.
    func copyImage(at windowPoint: CGPoint) -> Bool {
        guard isRealized, let view = realize() as? MoriBrowserView else { return false }
        return view.copyImage(atWindowPoint: windowPoint)
    }

    /// Save the image under `windowPoint`. http(s) images download by URL
    /// through Chromium's download UI; canvas / data-URL images route through
    /// the renderer at the point. Returns false when the browser is unavailable.
    @discardableResult
    func saveImage(url: String, at windowPoint: CGPoint) -> Bool {
        guard isRealized, let view = realize() as? MoriBrowserView else { return false }
        return view.saveImageURL(url, atWindowPoint: windowPoint)
    }

    /// Open DevTools and inspect the element under `windowPoint`.
    @discardableResult
    func inspectElement(at windowPoint: CGPoint) -> Bool {
        guard isRealized, let view = realize() as? MoriBrowserView else { return false }
        return view.inspectElement(atWindowPoint: windowPoint)
    }

    @MainActor
    func evaluateJavaScript(_ source: String) async throws -> Any {
        try await evaluateJavaScript(source, inMediaWorld: false)
    }

    @MainActor
    func evaluateMediaJavaScript(_ source: String) async throws -> Any {
        try await evaluateJavaScript(source, inMediaWorld: true)
    }

    @MainActor
    private func evaluateJavaScript(_ source: String, inMediaWorld: Bool) async throws -> Any {
        // JavaScript evaluation routes through Chromium's CDP path; on the WebKit
        // engine (DRM tabs) it is unavailable, so Boosts / media agent / reader /
        // automation degrade to a thrown `browserUnavailable` rather than running.
        guard let view = realize() as? MoriBrowserView else {
            throw BrowserAutomationError.browserUnavailable
        }
        return try await withCheckedThrowingContinuation { continuation in
            var didResume = false
            func resumeOnce(_ result: Result<Any, Error>) {
                guard !didResume else { return }
                didResume = true
                switch result {
                case .success(let value):
                    continuation.resume(returning: value)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }

            let completion: (Any?, String?) -> Void = { result, errorMessage in
                if let errorMessage, !errorMessage.isEmpty {
                    resumeOnce(.failure(BrowserAutomationError.pageScriptFailed(errorMessage)))
                    return
                }
                resumeOnce(.success(result ?? NSNull()))
            }
            let started: Bool
            if inMediaWorld {
                started = view.evaluateMediaJavaScript(source, completion: completion)
            } else {
                started = view.evaluateJavaScript(source, completion: completion)
            }
            if !started {
                resumeOnce(.failure(BrowserAutomationError.browserUnavailable))
            }
        }
    }

    func zoomIn() { zoomLevel += Self.zoomStep; engineView.zoomIn() }
    func zoomOut() { zoomLevel -= Self.zoomStep; engineView.zoomOut() }
    func resetZoom() { zoomLevel = 0; engineView.resetZoom() }
    func setZoomFactor(_ factor: Double) {
        let safeFactor = min(max(factor, 0.25), 5.0)
        zoomLevel = log(safeFactor) / log(1.2)
        let view = realize()
        if let chromium = view as? MoriBrowserView {
            chromium.setZoomFactor(safeFactor)
        } else if let webkit = view as? MoriWebKitView {
            webkit.setZoomFactor(safeFactor)
        }
    }

    // MARK: Find-in-page / devtools / print

    func find(_ text: String, forward: Bool = true) {
        engineView.findText(text, forward: forward)
    }

    func stopFind() {
        engineView.stopFinding(true)
        findOrdinal = 0
        findCount = 0
    }

    func showDevTools() { engineView.showDevTools() }
    func toggleDevTools() { engineView.toggleDevTools() }
    func printPage() { engineView.printPage() }

    func close() {
        // Pause media first so audio stops immediately, even if the engine
        // defers WebContents teardown or a Picture-in-Picture window is active.
        _engineView?.sendMediaCommand("pause", value: 0)
        _engineView?.closeBrowser()
    }
}

// MARK: - MoriBrowserViewDelegate

extension BrowserTab: MoriBrowserViewDelegate {
    private func updateURL(_ url: String) {
        guard !url.isEmpty, url != urlString else { return }
        urlString = url
        // Incognito tabs leave no history.
        if profileKey != "incognito" {
            HistoryStore.shared.record(url: url, title: title, profileKey: profileKey)
        }
        onMetadataChanged?(self)
    }

    func browserView(_ view: MoriBrowserView, didChangeTitle title: String) {
        self.title = title.isEmpty ? "Untitled" : title
        if profileKey != "incognito" {
            HistoryStore.shared.updateTitle(self.title, for: urlString, profileKey: profileKey)
        }
        onMetadataChanged?(self)
    }

    func browserView(_ view: MoriBrowserView, didChangeURL url: String) {
        updateURL(url)
    }

    func browserView(_ view: MoriBrowserView,
                     didChangeLoading isLoading: Bool,
                     canGoBack: Bool,
                     canGoForward: Bool) {
        if isLoading {
            didFail = false
            failError = ""
        }
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
    }

    func browserView(_ view: MoriBrowserView, didChangeFaviconURLs urls: [String]) {
        self.faviconURL = urls.first
        if faviconURL != nil {
            onMetadataChanged?(self)
        }
    }

    func browserView(_ view: MoriBrowserView, didLoadFaviconImage image: NSImage?) {
        self.faviconImage = image
        // Persist by host so restored/asleep tabs can show this icon without a
        // live page (see FaviconCache).
        if let image {
            FaviconCache.shared.store(image, host: SiteBrand.host(from: urlString))
        }
    }

    func browserView(_ view: MoriBrowserView,
                     didStartNavigationToURL url: String,
                     isRedirect: Bool,
                     userGesture: Bool) {
        // Only drop the icon when actually moving to a different site. Same-host
        // (SPA / history.pushState) navigations and redirects keep the current
        // favicon: Chromium doesn't re-deliver a favicon for an unchanged site,
        // so clearing on every navigation left in-app route changes stuck on the
        // generic globe (and flickering). Cross-site, Chromium re-delivers a new
        // favicon shortly after, so a brief carry-over of the old one is fine.
        if !isRedirect {
            let newHost = SiteBrand.host(from: url)
            let oldHost = SiteBrand.host(from: urlString)
            if newHost != oldHost {
                self.faviconImage = nil
                self.faviconURL = nil
            }
        }
        // A real navigation leaves the Reader view behind.
        if readerActive, !isRedirect { readerActive = false }
    }

    func browserView(_ view: MoriBrowserView, didCommitNavigationToURL url: String) {
        // Safe Browsing: block known phishing / malware hosts. Runs on commit —
        // the earliest callback carrying the real destination URL (didStart gets
        // the engine's stale previous URL). Stop the load and raise the block.
        if BrowserSettings.shared.safeBrowsingEnabled,
           !bypassedThreatHosts.contains(URLComponents(string: url)?.host?.lowercased() ?? ""),
           ThreatStore.shared.isBlocked(urlString: url) {
            stop()
            onThreatBlocked?(self, url)
            return
        }
        updateURL(url)
        // Inject CSS early to minimize flash; JS waits for the finish callback.
        applyBoosts()
        onDidNavigate?(self, url)
    }

    func browserView(_ view: MoriBrowserView,
                     didFinishNavigationToURL url: String,
                     httpStatusCode: Int) {
        updateURL(url)
        applyBoosts()
        installContextMenuHook()
        installMediaAgent()
        if ExtensionStore.webStoreExtensionID(from: url) != nil {
            installWebStoreHook()
        }
    }

    func browserView(_ view: MoriBrowserView,
                     didFailLoad errorText: String,
                     failedURL: String) {
        self.failError = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.didFail = true
    }

    func browserView(_ view: MoriBrowserView, requestsNewTabWithURL url: String) {
        onRequestNewTab?(url)
    }

    func browserView(_ view: MoriBrowserView, didChangeAudioState audible: Bool) {
        self.isAudible = audible
    }

    /// The engine tore down this tab's WebContents on its own — the page called
    /// `window.close()` (e.g. an OAuth "you can close this tab" popup) or the
    /// renderer crashed. Millie must drop its reference: a peek dismisses, a
    /// normal tab closes. (Not called for Millie-initiated closes.)
    func browserViewDidClose(fromEngine view: MoriBrowserView) {
        onEngineClose?()
    }

    func browserView(_ view: MoriBrowserView,
                     didUpdateFindMatchOrdinal ordinal: Int32,
                     ofMatches count: Int32) {
        self.findOrdinal = Int(ordinal)
        self.findCount = Int(count)
    }

    /// Find-in-page result from the WebKit engine (which reports only a boolean
    /// match, not an ordinal/total). Called by `MoriWebKitView.findText`.
    func engineDidUpdateFind(ordinal: Int, count: Int) {
        self.findOrdinal = ordinal
        self.findCount = count
    }
}

// MARK: - MoriEngineObserver (WebKit engine callbacks)

/// The WebKit engine (`MoriWebKitView`) drives navigation state through this
/// engine-agnostic Swift protocol instead of the ObjC `MoriBrowserViewDelegate`
/// (whose methods require a concrete `MoriBrowserView` parameter a WebKit view
/// cannot supply). These methods funnel into exactly the same `@Published`
/// state, `HistoryStore`, routing and Safe-Browsing paths as the Chromium
/// delegate above; `view` is ignored (BrowserTab identifies itself as `self`),
/// mirroring how the ObjC callbacks never read their `view` parameter either.
/// Chromium-only side effects (Boost CSS/JS injection, media agent, context-menu
/// hook, favicon image decode) are deliberately NOT run here — they depend on
/// the CDP `evaluateJavaScript` path the WebKit engine does not have.
extension BrowserTab: MoriEngineObserver {
    func engine(_ view: BrowserEngineView, didChangeTitle title: String) {
        self.title = title.isEmpty ? "Untitled" : title
        if profileKey != "incognito" {
            HistoryStore.shared.updateTitle(self.title, for: urlString, profileKey: profileKey)
        }
        onMetadataChanged?(self)
    }

    func engine(_ view: BrowserEngineView, didChangeURL url: String) {
        updateURL(url)
    }

    func engine(_ view: BrowserEngineView,
                didChangeLoading isLoading: Bool,
                canGoBack: Bool,
                canGoForward: Bool) {
        if isLoading {
            didFail = false
            failError = ""
        }
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
    }

    func engine(_ view: BrowserEngineView, didCommitNavigationToURL url: String) {
        // Safe Browsing parity: block known phishing/malware hosts on commit.
        if BrowserSettings.shared.safeBrowsingEnabled,
           !bypassedThreatHosts.contains(URLComponents(string: url)?.host?.lowercased() ?? ""),
           ThreatStore.shared.isBlocked(urlString: url) {
            stop()
            onThreatBlocked?(self, url)
            return
        }
        updateURL(url)
        onDidNavigate?(self, url)
    }

    func engine(_ view: BrowserEngineView,
                didFinishNavigationToURL url: String,
                httpStatusCode: Int) {
        updateURL(url)
    }

    func engine(_ view: BrowserEngineView, didFailLoad errorText: String, failedURL: String) {
        self.failError = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.didFail = true
    }

    func engine(_ view: BrowserEngineView, requestsNewTabWithURL url: String) {
        onRequestNewTab?(url)
    }

    func engine(_ view: BrowserEngineView, didChangeFaviconURL url: String?) {
        self.faviconURL = url
        if url != nil { onMetadataChanged?(self) }
    }
}
