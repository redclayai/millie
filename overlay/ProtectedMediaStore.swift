import Foundation
import Combine

/// Swift-side state for the DRM/WebKit routing opt-out, mirroring the shape of
/// `AdBlockStore` / `FingerprintNoiseStore`:
/// - a global enable flag (default ON — protected sites use WebKit/FairPlay), and
/// - two per-site lists layered on top of the static `ProtectedMediaSites` table:
///   a **denylist** (force a protected host to stay in Chromium) and an
///   **allowlist** (force a host into WebKit even if not on the static list — the
///   manual "Use Safari's engine for this site" escape hatch for mixed sites).
///
/// The fast routing decision (`routingDecision(forHost:)`) reads `UserDefaults`
/// directly so it stays synchronous and is callable from the non-`@MainActor`
/// `BrowserTab.engineView` getter. The `@MainActor` instance drives Settings UI
/// and persists mutations to the same keys.
@MainActor
final class ProtectedMediaStore: ObservableObject {
    static let shared = ProtectedMediaStore()

    /// Hosts the user forced back to Chromium ("Don't use the streaming engine
    /// for this site"). Normalized like `SiteBrand.host` / `AdBlockStore`.
    @Published private(set) var deniedHosts: Set<String>

    /// Hosts the user forced into WebKit even though they're not on the static
    /// list (mixed sites, manual opt-in).
    @Published private(set) var allowedHosts: Set<String>

    /// The global master switch is owned by `BrowserSettings.protectedMediaWebKit`
    /// (so it syncs across Macs and the Settings UI binds to it, exactly like
    /// `fingerprintNoise`). This store owns only the per-site overrides; the key
    /// below is the SAME defaults key `BrowserSettings` writes, so the
    /// nonisolated routing decision can read it without the store.
    static let enabledKey = "mori.protectedMediaWebKit"       // Bool, default true
    static let denylistKey = "mori.protectedMediaDenylist"    // [String] hosts → Chromium
    static let allowlistKey = "mori.protectedMediaAllowlist"  // [String] hosts → WebKit

    private init() {
        deniedHosts = Set((UserDefaults.standard.stringArray(forKey: Self.denylistKey) ?? [])
            .compactMap(Self.normalize))
        allowedHosts = Set((UserDefaults.standard.stringArray(forKey: Self.allowlistKey) ?? [])
            .compactMap(Self.normalize))
    }

    // MARK: - Mutations (mirror AdBlockStore's shape)

    func setDenied(_ denied: Bool, host: String) {
        guard let h = Self.normalize(host) else { return }
        if denied { deniedHosts.insert(h) } else { deniedHosts.remove(h) }
        UserDefaults.standard.set(deniedHosts.sorted(), forKey: Self.denylistKey)
    }

    func setAllowed(_ allowed: Bool, host: String) {
        guard let h = Self.normalize(host) else { return }
        if allowed { allowedHosts.insert(h) } else { allowedHosts.remove(h) }
        UserDefaults.standard.set(allowedHosts.sorted(), forKey: Self.allowlistKey)
    }

    /// Replace the whole denylist (used by cross-Mac settings sync).
    func replaceDeniedHosts(_ hosts: [String]) {
        deniedHosts = Set(hosts.compactMap(Self.normalize))
        UserDefaults.standard.set(deniedHosts.sorted(), forKey: Self.denylistKey)
    }

    /// Replace the whole allowlist (used by cross-Mac settings sync).
    func replaceAllowedHosts(_ hosts: [String]) {
        allowedHosts = Set(hosts.compactMap(Self.normalize))
        UserDefaults.standard.set(allowedHosts.sorted(), forKey: Self.allowlistKey)
    }

    /// Must match `AdBlockStore.normalize` so the UI and the routing decision
    /// agree on what a "host" is.
    nonisolated static func normalize(_ host: String) -> String? {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h.isEmpty ? nil : h
    }

    // MARK: - Fast routing decision (nonisolated: reads UserDefaults directly)

    /// The engine a (already-normalized) protected-or-maybe-protected host should
    /// route to. Called by `ProtectedMediaSites.engine(forURL:)`. `host` is the
    /// `SiteBrand.host`-normalized host of a URL already known to be a candidate.
    ///
    /// Precedence: master-off → Chromium; explicit denylist → Chromium; explicit
    /// allowlist → WebKit; otherwise WebKit (the host reached here only because
    /// it is on the static `ProtectedMediaSites` table).
    nonisolated static func routingDecision(forHost host: String) -> BrowserEngineKind {
        let d = UserDefaults.standard
        let masterOn = d.object(forKey: enabledKey) as? Bool ?? true
        guard masterOn else { return .chromium }
        let normalized = normalize(host) ?? host
        func listed(_ key: String) -> Bool {
            (d.stringArray(forKey: key) ?? []).contains { entry in
                guard let e = normalize(entry) else { return false }
                return e == normalized || normalized.hasSuffix("." + e)
            }
        }
        if listed(denylistKey) { return .chromium }
        if listed(allowlistKey) { return .webkit }
        return .webkit
    }

    /// Decision for an UNLISTED host (not on the static `ProtectedMediaSites`
    /// table): WebKit only if the master switch is on AND the user manually
    /// allow-listed it (mixed-site opt-in). Otherwise Chromium.
    nonisolated static func manualAllowlistEngine(forHost host: String) -> BrowserEngineKind {
        let d = UserDefaults.standard
        let masterOn = d.object(forKey: enabledKey) as? Bool ?? true
        guard masterOn else { return .chromium }
        let normalized = normalize(host) ?? host
        let listed = (d.stringArray(forKey: allowlistKey) ?? []).contains { entry in
            guard let e = normalize(entry) else { return false }
            return e == normalized || normalized.hasSuffix("." + e)
        }
        return listed ? .webkit : .chromium
    }
}
