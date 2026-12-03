import Foundation
import Combine

/// Swift-side state for Millie's built-in ad/tracker blocker. Blocking itself
/// is entirely in the network layer (mori_adblock.mm); this store mirrors two
/// pieces of it for the UI:
/// - the running blocked count (the C++ proxy posts a coalesced `MoriAdBlocked`
///   notification; republished for the Settings readout), and
/// - the per-site allowlist ("Don't block ads on this site"), persisted in the
///   same defaults key the C++ side reads at startup and pushed to the engine
///   on every change so toggling applies without a relaunch.
@MainActor
final class AdBlockStore: ObservableObject {
    static let shared = AdBlockStore()

    /// Requests blocked since launch.
    @Published private(set) var blockedThisSession: Int = 0

    /// Hosts excluded from ad blocking, normalized like SiteBrand.host
    /// (lowercase, no trailing dot, no leading "www.").
    @Published private(set) var allowedHosts: Set<String>

    static let allowlistKey = "mori.adblockAllowlist"

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.allowlistKey) ?? []
        allowedHosts = Set(saved.compactMap(Self.normalize))

        level = AdLevel(rawValue: UserDefaults.standard.string(forKey: Self.levelKey) ?? "") ?? .standard
        customListURLs = UserDefaults.standard.stringArray(forKey: Self.customListsKey) ?? []

        NotificationCenter.default.addObserver(
            forName: Notification.Name("MoriAdBlocked"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let count = note.userInfo?["count"] as? Int else { return }
            // The observer is registered on `.main`, so this always runs on the
            // main actor — assert it so the mutation is concurrency-clean.
            MainActor.assumeIsolated {
                self?.blockedThisSession = count
            }
        }
    }

    func isAllowed(host: String) -> Bool {
        guard let h = Self.normalize(host) else { return false }
        return allowedHosts.contains(h)
    }

    func setAllowed(_ allowed: Bool, host: String) {
        guard let h = Self.normalize(host) else { return }
        if allowed {
            allowedHosts.insert(h)
        } else {
            allowedHosts.remove(h)
        }
        UserDefaults.standard.set(allowedHosts.sorted(), forKey: Self.allowlistKey)
        MoriBrowserView.setAdBlockerAllowedHosts(Array(allowedHosts))
    }

    /// Replace the whole allowlist (used by cross-Mac settings sync).
    func replaceAllowedHosts(_ hosts: [String]) {
        allowedHosts = Set(hosts.compactMap(Self.normalize))
        UserDefaults.standard.set(allowedHosts.sorted(), forKey: Self.allowlistKey)
        MoriBrowserView.setAdBlockerAllowedHosts(Array(allowedHosts))
    }

    /// Must match NormalizeHost in mori_adblock.mm so the Swift toggle state
    /// and the engine's per-request check agree.
    private static func normalize(_ host: String) -> String? {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h.isEmpty ? nil : h
    }

    // MARK: - Ad-block level + custom filter lists (privacy pack)

    /// Blocking aggressiveness. Strict layers Millie's built-in extra lists on
    /// top of the bundled table (both resolved into the engine custom blocklist).
    enum AdLevel: String, CaseIterable, Identifiable {
        case standard, strict
        var id: String { rawValue }
        var label: String { self == .standard ? "Standard" : "Strict" }
        var detail: String {
            switch self {
            case .standard: return "Millie's bundled ad and tracker list."
            case .strict:   return "Adds extra tracker and privacy lists (more aggressive)."
            }
        }
    }

    static let levelKey = "mori.adLevel"
    static let customListsKey = "mori.adCustomLists"          // user-entered list URLs
    static let resolvedHostsKey = "mori.adblockCustomHosts"   // resolved hosts; C++ fallback reads this

    /// Well-known extra hosts-format lists enabled at the Strict level.
    private static let strictLists: [String] = [
        "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts",
    ]

    @Published var level: AdLevel {
        didSet {
            guard level != oldValue else { return }
            UserDefaults.standard.set(level.rawValue, forKey: Self.levelKey)
            refreshCustomBlocklist()
        }
    }

    /// User-supplied filter-list URLs (hosts-format or adblock-syntax network
    /// rules; only host rules are parsed). Unioned into the engine blocklist.
    @Published private(set) var customListURLs: [String]

    func addCustomList(_ url: String) {
        let t = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), u.scheme == "http" || u.scheme == "https",
              !customListURLs.contains(t) else { return }
        setCustomListURLs(customListURLs + [t])
    }

    func removeCustomList(_ url: String) {
        setCustomListURLs(customListURLs.filter { $0 != url })
    }

    func setCustomListURLs(_ urls: [String]) {
        customListURLs = Self.cleanURLs(urls)
        UserDefaults.standard.set(customListURLs, forKey: Self.customListsKey)
        refreshCustomBlocklist()
    }

    /// Resolve the effective list URLs (custom + Strict built-ins), fetch and
    /// parse their host rules off-main, union them, then push to the engine and
    /// cache for the next launch. No-op-safe when there is nothing to fetch.
    func refreshCustomBlocklist() {
        let urls = effectiveListURLs()
        guard !urls.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.resolvedHostsKey)
            MoriBrowserView.setAdBlockerCustomHosts([])
            return
        }
        Task { [urls] in
            let hosts = await Self.fetchAndParse(urls)
            let sorted = hosts.sorted()
            // Back on the main actor (AdBlockStore is @MainActor-isolated).
            UserDefaults.standard.set(sorted, forKey: Self.resolvedHostsKey)
            MoriBrowserView.setAdBlockerCustomHosts(sorted)
        }
    }

    private func effectiveListURLs() -> [String] {
        level == .strict ? customListURLs + Self.strictLists : customListURLs
    }

    private static func cleanURLs(_ urls: [String]) -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for u in urls {
            let t = u.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: t), url.scheme == "http" || url.scheme == "https" else { continue }
            if seen.insert(t).inserted { out.append(t) }
        }
        return out
    }

    /// Anonymous fetch (generic `User-Agent: Millie`, no credentials) + parse.
    /// Runs off the main actor; a failed list is skipped, not fatal.
    nonisolated private static func fetchAndParse(_ urls: [String]) async -> Set<String> {
        var out = Set<String>()
        for u in urls {
            guard let url = URL(string: u) else { continue }
            var req = URLRequest(url: url)
            req.setValue("Millie", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 25
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let text = String(data: data, encoding: .utf8) else { continue }
                parseHostRules(text, into: &out)
            } catch { continue }
            if out.count > 500_000 { break }  // safety cap
        }
        return out
    }

    /// Extract host rules from a hosts file or an adblock-syntax list. Handles
    /// `0.0.0.0 host` / `127.0.0.1 host`, bare domains, and `||host^` network
    /// rules; skips comments, element-hiding (`##`) and anything with a path.
    nonisolated private static func parseHostRules(_ text: String, into out: inout Set<String>) {
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("!") { continue }
            if line.contains("##") || line.contains("#@#") { continue }
            var host: String?
            if line.hasPrefix("||") {
                let body = line.dropFirst(2)
                let stop = body.firstIndex(where: { "^/$*|".contains($0) }) ?? body.endIndex
                host = String(body[body.startIndex..<stop])
            } else if line.hasPrefix("0.0.0.0") || line.hasPrefix("127.0.0.1") || line.hasPrefix("::1") {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 2 { host = String(parts[1]) }
            } else if !line.contains(" ") && !line.contains("/") && line.contains(".") {
                host = line
            }
            guard var h = host?.lowercased() else { continue }
            if let colon = h.firstIndex(of: ":") { h = String(h[h.startIndex..<colon]) }
            if h.hasSuffix(".") { h.removeLast() }
            if h.hasPrefix("www.") { h.removeFirst(4) }
            guard h.contains("."),
                  h.range(of: "^[a-z0-9._-]+$", options: .regularExpression) != nil else { continue }
            out.insert(h)
            if out.count > 500_000 { break }
        }
    }
}
