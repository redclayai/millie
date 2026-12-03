import SwiftUI

/// A Vivaldi-style web panel: a pinned site shown in the right-edge dock,
/// hosting its own persistent web view alongside the main content.
struct WebPanel: Identifiable, Codable, Equatable {
    let id: UUID
    var url: String
    var title: String
    var faviconURL: String?

    init(id: UUID = UUID(), url: String, title: String = "", faviconURL: String? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.faviconURL = faviconURL
    }
}

/// User-facing browser preferences. Persisted to `UserDefaults` and observed by
/// the chrome so changes apply live. One shared instance backs the single
/// window; views that need live updates observe it directly.
final class BrowserSettings: ObservableObject {
    static let shared = BrowserSettings()

    /// Isolated development data never shares the installed browser's files.
    /// Production builds use the same Application Support location as before.
    static var dataDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["MILLIE_TEST_DATA_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let fm = FileManager.default
        return (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory).appendingPathComponent("MoriBrowser", isDirectory: true)
    }

    // MARK: General

    /// The page opened at launch and by "new tab → homepage".
    @Published var homepageURL: String {
        didSet { defaults.set(homepageURL, forKey: Key.homepage) }
    }

    /// What a freshly opened tab loads.
    @Published var newTabBehavior: NewTabBehavior {
        didSet { defaults.set(newTabBehavior.rawValue, forKey: Key.newTab) }
    }

    // MARK: Search

    @Published var searchEngine: SearchEngine {
        didSet { defaults.set(searchEngine.rawValue, forKey: Key.engine) }
    }

    /// Used only when `searchEngine == .custom`. `{query}` is substituted.
    @Published var customSearchTemplate: String {
        didSet { defaults.set(customSearchTemplate, forKey: Key.customEngine) }
    }

    /// Sends typed search queries to Google for completion, only with consent
    /// and never in private Spaces. Local history suggestions remain available.
    @Published var onlineSearchSuggestions: Bool {
        didSet { defaults.set(onlineSearchSuggestions, forKey: Key.onlineSuggestions) }
    }

    // MARK: Privacy

    /// Blocks ad-serving requests using Millie's bundled Block List Project list.
    @Published var blockAds: Bool {
        didSet {
            defaults.set(blockAds, forKey: Key.blockAds)
            MoriBrowserView.setAdBlockerEnabled(blockAds)
        }
    }

    /// Blocks known phishing/malware hosts using Millie's offline blocklist
    /// (built from the URLhaus + Phishing.Database open feeds). No telemetry.
    @Published var safeBrowsingEnabled: Bool {
        didSet { defaults.set(safeBrowsingEnabled, forKey: Key.safeBrowsing) }
    }

    /// HTTPS-Only mode (Chromium `https_only_mode_enabled`): upgrade navigations
    /// to HTTPS and warn before falling back to http. Applied across profiles
    /// via the bridge; the Chromium pref persists per profile once set.
    @Published var httpsOnly: Bool {
        didSet {
            defaults.set(httpsOnly, forKey: Key.httpsOnly)
            MoriBrowserView.setHttpsOnlyMode(httpsOnly)
        }
    }

    /// "Super Copy" (Arc parity): when copying a page/link, strip tracking query
    /// params (`utm_*`, click IDs, share tokens) so the copied URL is clean.
    @Published var superCopyStripsTracking: Bool {
        didSet { defaults.set(superCopyStripsTracking, forKey: Key.superCopyStripsTracking) }
    }

    /// Fingerprinting noise ("fingerprint shield"): lightly randomize canvas,
    /// WebGL and audio read-back so cross-site fingerprinting is degraded.
    /// OFF by default — it can break pixel-exact / WebGL / audio apps, so the
    /// per-site allowlist (`FingerprintNoiseStore.allowedHosts`) exempts sites.
    /// Delivered as a document-start MAIN-world content script (see
    /// `FingerprintNoiseStore`); the enable flag lives here so it persists and
    /// follows the cross-Mac sync like the other privacy toggles.
    @Published var fingerprintNoise: Bool {
        didSet {
            defaults.set(fingerprintNoise, forKey: Key.fingerprintNoise)
            let on = fingerprintNoise
            Task { @MainActor in FingerprintNoiseStore.shared.setEnabled(on) }
        }
    }

    /// Route protected-media / DRM sites (Netflix, Disney+, Max, Prime Video,
    /// Spotify) through the WebKit/FairPlay engine so they play where Chromium's
    /// VMP-less L3 Widevine is blocked. Default ON. Per-site overrides (force a
    /// site to stay in Chromium, or opt an unlisted site into WebKit) live in
    /// `ProtectedMediaStore`.
    @Published var protectedMediaWebKit: Bool {
        didSet { defaults.set(protectedMediaWebKit, forKey: Key.protectedMediaWebKit) }
    }

    /// Developer convenience (Arc parity): auto-open DevTools when a tab lands on
    /// a local development server (localhost / 127.0.0.1 / .localhost / .test).
    @Published var autoDevToolsOnLocalhost: Bool {
        didSet { defaults.set(autoDevToolsOnLocalhost, forKey: Key.autoDevToolsOnLocalhost) }
    }

    /// Arc "Previews": hovering a pinned site in the sidebar shows a live glance
    /// of the page in a popover.
    @Published var previewOnHover: Bool {
        didSet { defaults.set(previewOnHover, forKey: Key.previewOnHover) }
    }

    /// Set once the first-run welcome tour has been dismissed with "Don't show
    /// this again". Gates the tour on launch; reopenable from Settings.
    @Published var welcomeSeen: Bool {
        didSet { defaults.set(welcomeSeen, forKey: Key.welcomeSeen) }
    }

    /// Enables Millie's local Codex assistant and browser automation tools.
    @Published var aiIntegrationEnabled: Bool {
        didSet { defaults.set(aiIntegrationEnabled, forKey: Key.aiIntegrationEnabled) }
    }

    /// "Bring your own agent" (Ardia parity): expose a loopback MCP server so an
    /// external terminal agent (Claude Code / Codex) can drive Millie. Off by
    /// default; every tool call still asks for approval. Per-machine, never
    /// synced. See `MillieAgentServer`.
    @Published var agentServerEnabled: Bool {
        didSet {
            defaults.set(agentServerEnabled, forKey: Key.agentServerEnabled)
            Task { @MainActor in MillieAgentServer.shared.applySettings() }
        }
    }

    /// The loopback port the agent MCP server bound (persisted so the paste-in
    /// command stays stable across launches). Per-machine, never synced.
    @Published var agentServerPort: Int {
        didSet { defaults.set(agentServerPort, forKey: Key.agentServerPort) }
    }

    /// The bearer token the agent MCP server requires. A per-machine secret —
    /// never synced, like Keychain-backed API keys.
    @Published var agentServerToken: String {
        didSet { defaults.set(agentServerToken, forKey: Key.agentServerToken) }
    }

    /// Whether "Ask Milly" may attach the current page's text to a cloud
    /// provider request. When off — or on a private Space, an internal Millie
    /// page, or a local file — only the user's question is sent, never page
    /// content. Does not affect the local Codex provider.
    @Published var sharesPageWithAI: Bool {
        didSet { defaults.set(sharesPageWithAI, forKey: Key.sharesPageWithAI) }
    }

    /// Which backend Ask Milly talks to: the built-in local Codex, or a
    /// bring-your-own-key cloud provider (key in the Keychain per provider).
    @Published var assistantProvider: AIProvider {
        didSet { defaults.set(assistantProvider.rawValue, forKey: Key.assistantProvider) }
    }

    /// Explicit path to the `codex` CLI for the local Codex provider. Empty =
    /// auto-detect. Machine-specific (like the agent token), so it is never
    /// synced across Macs; a Finder-launched app can't see your shell PATH, so
    /// this lets users point Millie straight at their codex when it lives
    /// somewhere non-standard (nvm, Volta, a custom prefix).
    @Published var codexBinaryPath: String {
        didSet { defaults.set(codexBinaryPath, forKey: Key.codexBinaryPath) }
    }

    /// Editable model per BYO provider (defaults to the provider's default).
    func model(for p: AIProvider) -> String {
        let v = defaults.string(forKey: "mori.model.\(p.rawValue)") ?? ""
        return v.isEmpty ? p.defaultModel : v
    }
    func setModel(_ model: String, for p: AIProvider) {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(m.isEmpty ? p.defaultModel : m, forKey: "mori.model.\(p.rawValue)")
    }

    // MARK: Appearance

    @Published var theme: ThemePreference {
        didSet { defaults.set(theme.rawValue, forKey: Key.theme) }
    }

    /// Whether the tab sidebar is shown when the window opens.
    @Published var showSidebarOnLaunch: Bool {
        didSet { defaults.set(showSidebarOnLaunch, forKey: Key.sidebarOnLaunch) }
    }

    /// Which side of the window hosts the tab sidebar.
    @Published var sidebarPosition: SidebarPosition {
        didSet { defaults.set(sidebarPosition.rawValue, forKey: Key.sidebarPosition) }
    }

    /// The tab sidebar's width, set by dragging its inner-edge resize handle.
    /// Clamped to `[Self.minSidebarWidth, Self.maxSidebarWidth]` on every write.
    @Published var sidebarWidth: CGFloat {
        didSet {
            let clamped = sidebarWidth.clamped(to: Self.minSidebarWidth...Self.maxSidebarWidth)
            if clamped != sidebarWidth { sidebarWidth = clamped; return }
            defaults.set(Double(sidebarWidth), forKey: Key.sidebarWidth)
        }
    }

    static let minSidebarWidth: CGFloat = 200
    static let maxSidebarWidth: CGFloat = 420
    static let defaultSidebarWidth: CGFloat = 264

    /// The user's custom gradient theme (chrome wash + derived accent). Empty
    /// means "no custom theme" — the chrome uses the plain light/dark tint.
    /// Persisted as JSON. Single global theme for now; when multi-space lands,
    /// this becomes a per-space map keyed by the active space.
    @Published var gradientTheme: GradientTheme {
        didSet {
            if let data = try? JSONEncoder().encode(gradientTheme) {
                defaults.set(data, forKey: Key.gradientTheme)
            }
        }
    }

    // MARK: Media

    /// Automatically enter Picture-in-Picture when you switch away from a tab
    /// that's playing video (YouTube, etc.).
    @Published var autoPiP: Bool {
        didSet {
            defaults.set(autoPiP, forKey: Key.autoPiP)
            MoriBrowserView.setAutoPiPEnabled(autoPiP)
        }
    }

    // MARK: Tab maintenance

    /// Put background tabs to sleep (discard their renderer to reclaim memory)
    /// after this many minutes untouched. 0 disables auto-sleep.
    @Published var autoSleepMinutes: Int {
        didSet { defaults.set(autoSleepMinutes, forKey: Key.autoSleepMinutes) }
    }

    @Published var pinnedTabLabels: Bool {
        didSet { defaults.set(pinnedTabLabels, forKey: Key.pinnedTabLabels) }
    }

    /// Tinted folder/group cards in the sidebar (accent-colored backgrounds).
    /// Off = plain sidebar, no wash behind groups.
    @Published var tintedFolderCards: Bool {
        didSet { defaults.set(tintedFolderCards, forKey: Key.tintedFolderCards) }
    }

    /// Arc-style auto-Peek: links that would open a new tab, clicked in a
    /// PINNED tab, open in the floating Peek overlay instead.
    @Published var peekPinnedLinks: Bool {
        didSet { defaults.set(peekPinnedLinks, forKey: Key.peekPinnedLinks) }
    }

    /// Vivaldi-style web panels (pinned sites in the right-edge dock).
    @Published var webPanels: [WebPanel] {
        didSet {
            if let data = try? JSONEncoder().encode(webPanels) {
                defaults.set(data, forKey: Key.webPanels)
            }
        }
    }
    /// The web-panel dock width, adjusted by its resize handle.
    @Published var webPanelWidth: Double {
        didSet {
            let clamped = min(max(webPanelWidth, 260), 640)
            if clamped != webPanelWidth { webPanelWidth = clamped; return }
            defaults.set(webPanelWidth, forKey: Key.webPanelWidth)
        }
    }

    /// Split view: the left pane's fraction of the width (0.2…0.8). Persisted so
    /// the user's preferred split ratio survives restarts and new splits.
    @Published var splitRatio: Double {
        didSet {
            let clamped = min(max(splitRatio, 0.2), 0.8)
            if clamped != splitRatio { splitRatio = clamped; return }
            defaults.set(splitRatio, forKey: Key.splitRatio)
        }
    }

    /// Auto-archive background tabs (closed to the restorable Archive, Arc-style)
    /// after this many hours untouched. 0 disables auto-archive.
    @Published var autoArchiveHours: Int {
        didSet { defaults.set(autoArchiveHours, forKey: Key.autoArchiveHours) }
    }

    /// Order Ctrl+Tab / Ctrl+Shift+Tab walk through tabs: most-recently-used
    /// (Arc/Dia style) or sidebar position.
    @Published var tabCycleOrder: TabCycleOrder {
        didSet { defaults.set(tabCycleOrder.rawValue, forKey: Key.tabCycleOrder) }
    }

    // MARK: Resolution helpers

    /// The built-in start page, served from Millie's internal scheme so it
    /// reads as native chrome (empty address bar, no file:// path).
    static let defaultHomepageURL = "millie://newtab/"

    /// The legacy internal-page scheme (pre-Millie branding), still recognized so
    /// older sessions/prefs keep working.
    static let legacyHomepageURL = "mori://newtab/"

    /// Whether a URL is one of Millie's internal start-page schemes (current or
    /// legacy). Used to hide the URL / mark the tab as internal.
    static func isInternalPage(_ url: String) -> Bool {
        url.hasPrefix("millie://") || url.hasPrefix("mori://")
    }

    /// Build the destination for a query, honoring the active engine.
    func searchURL(for query: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?/#")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        let rawTemplate = searchEngine == .custom ? customSearchTemplate : searchEngine.queryTemplate
        let template = rawTemplate.isEmpty ? SearchEngine.google.queryTemplate : rawTemplate
        if template.contains("{query}") {
            return template.replacingOccurrences(of: "{query}", with: encoded)
        }
        // Tolerate a bare endpoint by appending the query.
        return template + encoded
    }

    /// The URL a new tab should load given the current behavior setting.
    var newTabURL: String {
        switch newTabBehavior {
        case .homepage: return homepageURL
        case .blank: return "about:blank"
        }
    }

    // MARK: Persistence

    private let defaults: UserDefaults

    private enum Key {
        static let homepage = "mori.homepageURL"
        static let newTab = "mori.newTabBehavior"
        static let onlineSuggestions = "millie.onlineSearchSuggestions"
        static let engine = "mori.searchEngine"
        static let customEngine = "mori.customSearchTemplate"
        static let blockAds = "mori.blockAds"
        static let safeBrowsing = "mori.safeBrowsing"
        static let httpsOnly = "mori.httpsOnly"
        static let superCopyStripsTracking = "mori.superCopyStripsTracking"
        static let fingerprintNoise = "mori.fingerprintNoise"
        static let protectedMediaWebKit = "mori.protectedMediaWebKit"
        static let autoDevToolsOnLocalhost = "mori.autoDevToolsOnLocalhost"
        static let previewOnHover = "mori.previewOnHover"
        static let welcomeSeen = "mori.welcomeSeen"
        static let aiIntegrationEnabled = "mori.aiIntegrationEnabled"
        static let agentServerEnabled = "mori.agentServerEnabled"
        static let agentServerPort = "mori.agentServerPort"
        static let agentServerToken = "mori.agentServerToken"
        static let sharesPageWithAI = "mori.sharesPageWithAI"
        static let assistantProvider = "mori.assistantProvider"
        static let codexBinaryPath = "mori.codexBinaryPath"
        static let theme = "mori.theme"
        static let sidebarOnLaunch = "mori.showSidebarOnLaunch"
        static let sidebarPosition = "mori.sidebarPosition"
        static let sidebarWidth = "mori.sidebarWidth"
        static let autoPiP = "mori.autoPiP"
        static let gradientTheme = "mori.gradientTheme"
        static let autoSleepMinutes = "mori.autoSleepMinutes"
        static let splitRatio = "mori.splitRatio"
        static let pinnedTabLabels = "millie.pinnedTabLabels"
        static let tintedFolderCards = "mori.tintedFolderCards"
        static let peekPinnedLinks = "mori.peekPinnedLinks"
        static let webPanels = "mori.webPanels"
        static let webPanelWidth = "mori.webPanelWidth"
        static let autoArchiveHours = "mori.autoArchiveHours"
        static let tabCycleOrder = "mori.tabCycleOrder"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Migrate older home pages: the bundled file:// page and the previous
        // mori:// internal scheme both move to the current millie:// start page.
        let storedHome = defaults.string(forKey: Key.homepage)
        let resolvedHome: String
        if let storedHome,
           storedHome.contains("home.html") || storedHome == BrowserSettings.legacyHomepageURL {
            resolvedHome = BrowserSettings.defaultHomepageURL
            defaults.set(resolvedHome, forKey: Key.homepage)
        } else {
            resolvedHome = storedHome ?? BrowserSettings.defaultHomepageURL
        }
        homepageURL = resolvedHome
        newTabBehavior = NewTabBehavior(rawValue: defaults.string(forKey: Key.newTab) ?? "")
            ?? .homepage
        searchEngine = SearchEngine(rawValue: defaults.string(forKey: Key.engine) ?? "")
            ?? .google
        customSearchTemplate = defaults.string(forKey: Key.customEngine)
            ?? "https://www.example.com/search?q={query}"
        onlineSearchSuggestions = defaults.object(forKey: Key.onlineSuggestions) as? Bool ?? false
        blockAds = defaults.object(forKey: Key.blockAds) as? Bool ?? true
        safeBrowsingEnabled = defaults.object(forKey: Key.safeBrowsing) as? Bool ?? true
        httpsOnly = defaults.object(forKey: Key.httpsOnly) as? Bool ?? false
        superCopyStripsTracking = defaults.object(forKey: Key.superCopyStripsTracking) as? Bool ?? true
        fingerprintNoise = defaults.object(forKey: Key.fingerprintNoise) as? Bool ?? false
        protectedMediaWebKit = defaults.object(forKey: Key.protectedMediaWebKit) as? Bool ?? true
        autoDevToolsOnLocalhost = defaults.object(forKey: Key.autoDevToolsOnLocalhost) as? Bool ?? false
        previewOnHover = defaults.object(forKey: Key.previewOnHover) as? Bool ?? true
        welcomeSeen = defaults.object(forKey: Key.welcomeSeen) as? Bool ?? false
        aiIntegrationEnabled = defaults.object(forKey: Key.aiIntegrationEnabled) as? Bool ?? true
        agentServerEnabled = defaults.object(forKey: Key.agentServerEnabled) as? Bool ?? false
        agentServerPort = defaults.object(forKey: Key.agentServerPort) as? Int ?? 0
        agentServerToken = defaults.string(forKey: Key.agentServerToken) ?? ""
        sharesPageWithAI = defaults.object(forKey: Key.sharesPageWithAI) as? Bool ?? true
        assistantProvider = AIProvider(rawValue: defaults.string(forKey: Key.assistantProvider) ?? "") ?? .codex
        codexBinaryPath = defaults.string(forKey: Key.codexBinaryPath) ?? ""
        theme = ThemePreference(rawValue: defaults.string(forKey: Key.theme) ?? "")
            ?? .system
        // Default the sidebar on (matches the Millie default chrome).
        showSidebarOnLaunch = defaults.object(forKey: Key.sidebarOnLaunch) as? Bool ?? true
        // Arc-style browser structure: the sidebar is the primary navigation
        // rail, so new profiles start with it on the left. Users can still move
        // it from Settings.
        sidebarPosition = SidebarPosition(rawValue: defaults.string(forKey: Key.sidebarPosition) ?? "")
            ?? .left
        let storedWidth = defaults.object(forKey: Key.sidebarWidth) as? Double
        sidebarWidth = (storedWidth.map { CGFloat($0) } ?? BrowserSettings.defaultSidebarWidth)
            .clamped(to: BrowserSettings.minSidebarWidth...BrowserSettings.maxSidebarWidth)
        gradientTheme = defaults.data(forKey: Key.gradientTheme)
            .flatMap { try? JSONDecoder().decode(GradientTheme.self, from: $0) }
            ?? .none
        autoPiP = defaults.object(forKey: Key.autoPiP) as? Bool ?? true
        autoSleepMinutes = defaults.object(forKey: Key.autoSleepMinutes) as? Int ?? 20
        splitRatio = defaults.object(forKey: Key.splitRatio) as? Double ?? 0.5
        pinnedTabLabels = defaults.object(forKey: Key.pinnedTabLabels) as? Bool ?? false
        tintedFolderCards = defaults.object(forKey: Key.tintedFolderCards) as? Bool ?? true
        peekPinnedLinks = defaults.object(forKey: Key.peekPinnedLinks) as? Bool ?? true
        webPanels = (defaults.data(forKey: Key.webPanels))
            .flatMap { try? JSONDecoder().decode([WebPanel].self, from: $0) } ?? []
        webPanelWidth = defaults.object(forKey: Key.webPanelWidth) as? Double ?? 380
        autoArchiveHours = defaults.object(forKey: Key.autoArchiveHours) as? Int ?? 24
        // Default to Arc/Dia behavior: Ctrl+Tab walks most-recently-used tabs.
        tabCycleOrder = TabCycleOrder(rawValue: defaults.string(forKey: Key.tabCycleOrder) ?? "")
            ?? .recentlyUsed

        // Apply the persisted auto-PiP default to the engine on startup.
        MoriBrowserView.setAutoPiPEnabled(autoPiP)
        MoriBrowserView.setAdBlockerEnabled(blockAds)
        // Apply the persisted fingerprint-shield state once the browser is up.
        // (didSet does not fire for the in-init assignment above, so apply here.
        //  The store self-retries until the extension system is ready.)
        let fpOn = fingerprintNoise
        Task { @MainActor in FingerprintNoiseStore.shared.setEnabled(fpOn) }
    }

    // MARK: Cross-Mac sync

    /// UserDefaults keys that follow the user across Macs. Deliberately excludes
    /// per-machine / secret state: the first-run welcome flag, the AI provider
    /// choice and per-provider model overrides (API keys live in the Keychain
    /// and are never synced).
    static var syncedDefaultsKeys: [String] {
        [Key.homepage, Key.newTab, Key.engine, Key.customEngine, Key.blockAds,
         Key.safeBrowsing, Key.httpsOnly, Key.superCopyStripsTracking, Key.fingerprintNoise,
         Key.protectedMediaWebKit, Key.autoDevToolsOnLocalhost,
         Key.previewOnHover, Key.aiIntegrationEnabled, Key.sharesPageWithAI,
         Key.theme, Key.sidebarOnLaunch, Key.sidebarPosition, Key.sidebarWidth,
         Key.gradientTheme, Key.autoPiP, Key.autoSleepMinutes, Key.splitRatio,
         Key.pinnedTabLabels, Key.tintedFolderCards, Key.peekPinnedLinks, Key.webPanels,
         Key.webPanelWidth, Key.autoArchiveHours, Key.tabCycleOrder]
    }

    /// Re-read the synced keys from UserDefaults after a remote sync wrote them,
    /// so the live (observed) properties and the engine pick up the new values.
    func reloadFromDefaults() {
        let d = defaults
        func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<BrowserSettings, T>, _ value: T) {
            if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
        }
        if let v = d.string(forKey: Key.homepage) { set(\.homepageURL, v) }
        set(\.newTabBehavior, NewTabBehavior(rawValue: d.string(forKey: Key.newTab) ?? "") ?? .homepage)
        set(\.searchEngine, SearchEngine(rawValue: d.string(forKey: Key.engine) ?? "") ?? .google)
        if let v = d.string(forKey: Key.customEngine) { set(\.customSearchTemplate, v) }
        if let v = d.object(forKey: Key.blockAds) as? Bool { set(\.blockAds, v) }
        if let v = d.object(forKey: Key.safeBrowsing) as? Bool { set(\.safeBrowsingEnabled, v) }
        if let v = d.object(forKey: Key.httpsOnly) as? Bool { set(\.httpsOnly, v) }
        if let v = d.object(forKey: Key.fingerprintNoise) as? Bool { set(\.fingerprintNoise, v) }
        if let v = d.object(forKey: Key.protectedMediaWebKit) as? Bool { set(\.protectedMediaWebKit, v) }
        if let v = d.object(forKey: Key.aiIntegrationEnabled) as? Bool { set(\.aiIntegrationEnabled, v) }
        if let v = d.object(forKey: Key.sharesPageWithAI) as? Bool { set(\.sharesPageWithAI, v) }
        set(\.theme, ThemePreference(rawValue: d.string(forKey: Key.theme) ?? "") ?? .system)
        if let v = d.object(forKey: Key.sidebarOnLaunch) as? Bool { set(\.showSidebarOnLaunch, v) }
        set(\.sidebarPosition, SidebarPosition(rawValue: d.string(forKey: Key.sidebarPosition) ?? "") ?? .left)
        if let w = d.object(forKey: Key.sidebarWidth) as? Double {
            set(\.sidebarWidth, CGFloat(w).clamped(to: BrowserSettings.minSidebarWidth...BrowserSettings.maxSidebarWidth))
        }
        if let data = d.data(forKey: Key.gradientTheme),
           let theme = try? JSONDecoder().decode(GradientTheme.self, from: data) {
            gradientTheme = theme
        }
        if let v = d.object(forKey: Key.autoPiP) as? Bool { set(\.autoPiP, v); MoriBrowserView.setAutoPiPEnabled(v) }
        if let v = d.object(forKey: Key.autoSleepMinutes) as? Int { set(\.autoSleepMinutes, v) }
        if let v = d.object(forKey: Key.splitRatio) as? Double { set(\.splitRatio, v) }
        if let v = d.object(forKey: Key.pinnedTabLabels) as? Bool { set(\.pinnedTabLabels, v) }
        if let v = d.object(forKey: Key.tintedFolderCards) as? Bool { set(\.tintedFolderCards, v) }
        if let v = d.object(forKey: Key.peekPinnedLinks) as? Bool { set(\.peekPinnedLinks, v) }
        if let data = d.data(forKey: Key.webPanels),
           let panels = try? JSONDecoder().decode([WebPanel].self, from: data) {
            webPanels = panels
        }
        if let v = d.object(forKey: Key.webPanelWidth) as? Double { set(\.webPanelWidth, v) }
        if let v = d.object(forKey: Key.autoArchiveHours) as? Int { set(\.autoArchiveHours, v) }
        set(\.tabCycleOrder, TabCycleOrder(rawValue: d.string(forKey: Key.tabCycleOrder) ?? "") ?? .recentlyUsed)
    }
}

extension Comparable {
    /// Constrains the value to the given closed range.
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}

// MARK: - Option enums

enum SidebarPosition: String, CaseIterable, Identifiable {
    case left, right
    var id: String { rawValue }

    var label: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        }
    }

    var symbol: String {
        switch self {
        case .left: return "sidebar.left"
        case .right: return "sidebar.right"
        }
    }

    var edge: Edge {
        switch self {
        case .left: return .leading
        case .right: return .trailing
        }
    }
}

enum ThemePreference: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    /// nil = follow the system appearance.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum TabCycleOrder: String, CaseIterable, Identifiable {
    /// Ctrl+Tab walks tabs by recency (Arc/Dia / ⌘-Tab style).
    case recentlyUsed
    /// Ctrl+Tab walks tabs in sidebar position order.
    case inOrder
    var id: String { rawValue }

    var label: String {
        switch self {
        case .recentlyUsed: return "Recently used"
        case .inOrder: return "Sidebar order"
        }
    }
}

enum NewTabBehavior: String, CaseIterable, Identifiable {
    case homepage, blank
    var id: String { rawValue }

    var label: String {
        switch self {
        case .homepage: return "Open homepage"
        case .blank: return "Open a blank page"
        }
    }
}

enum SearchEngine: String, CaseIterable, Identifiable {
    case google, duckduckgo, bing, brave, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .google: return "Google"
        case .duckduckgo: return "DuckDuckGo"
        case .bing: return "Bing"
        case .brave: return "Brave"
        case .custom: return "Custom…"
        }
    }

    /// `{query}` is replaced with the percent-encoded search terms.
    var queryTemplate: String {
        switch self {
        case .google: return "https://www.google.com/search?q={query}"
        case .duckduckgo: return "https://duckduckgo.com/?q={query}"
        case .bing: return "https://www.bing.com/search?q={query}"
        case .brave: return "https://search.brave.com/search?q={query}"
        case .custom: return ""
        }
    }
}
