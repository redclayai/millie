import Foundation
import WebKit

/// Per-profile `WKWebsiteDataStore` registry for the WebKit/FairPlay engine,
/// mirroring Chromium's `profileKey` cookie/storage isolation (`MoriBrowserView
/// .profileKey`). One persistent store per non-incognito profile so a Netflix
/// login made in a Space survives relaunch and stays isolated from other
/// Profiles; incognito/private Spaces get a throwaway non-persistent store.
///
/// Persistence mechanics:
/// - `"default"` maps to `WKWebsiteDataStore.default()` — the common single-
///   profile case, which is exactly what the Phase-1 spike proved works for
///   FairPlay login persistence.
/// - `"incognito"` (Millie's private-Space engine key) maps to
///   `.nonPersistent()`.
/// - Any other profile key maps to a dedicated persistent store keyed by a
///   deterministic UUID derived from the profile key, via
///   `WKWebsiteDataStore(forIdentifier:)` (macOS 14+). On macOS 13 that API is
///   unavailable, so non-default profiles fall back to `.default()` — see the
///   flag in the integrator notes (cross-profile cookie bleed for multi-Profile
///   users on 13.x only).
///
/// Not actor-isolated: it is created and read only from the main thread (engine
/// view minting), exactly like `MoriBrowserView`, so the WebKit engine view's
/// non-isolated `init` can resolve its store without an actor hop.
final class WebKitStores {
    static let shared = WebKitStores()

    private var stores: [String: WKWebsiteDataStore] = [:]

    private init() {}

    /// The persistent (or, for incognito, ephemeral) data store for a profile
    /// key. Created on first use and cached for the app's lifetime so every
    /// WebKit tab in a profile shares one cookie jar.
    func store(forProfileKey profileKey: String) -> WKWebsiteDataStore {
        if let existing = stores[profileKey] { return existing }
        let created = Self.makeStore(forProfileKey: profileKey)
        stores[profileKey] = created
        return created
    }

    private static func makeStore(forProfileKey profileKey: String) -> WKWebsiteDataStore {
        if profileKey == "incognito" {
            return .nonPersistent()
        }
        if profileKey == "default" || profileKey.isEmpty {
            return .default()
        }
        if #available(macOS 14.0, *) {
            return WKWebsiteDataStore(forIdentifier: deterministicUUID(for: profileKey))
        }
        // macOS 13 fallback: no multi-persistent-store API. Share the default
        // store rather than silently losing logins. Flagged for the integrator.
        return .default()
    }

    /// Stable UUID (v5-style: namespaced SHA-256 of the profile key) so the same
    /// profile key always resolves to the same on-disk WebKit store across
    /// launches. Deterministic and collision-resistant for our key space.
    private static func deterministicUUID(for profileKey: String) -> UUID {
        // Fixed namespace so Millie's keys never collide with another app's.
        let namespace = "app.millie.webkitstore."
        let digest = SHA256Lite.hash(namespace + profileKey)
        var bytes = digest
        // Set version (5) and variant bits so it is a well-formed UUID.
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3],
                           bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// Tiny dependency-free SHA-256 used only to derive a stable 16-byte seed for a
/// profile's WebKit store identifier. Not used for anything security-sensitive.
private enum SHA256Lite {
    static func hash(_ string: String) -> [UInt8] {
        var message = Array(string.utf8)
        let bitLength = UInt64(message.count) * 8

        // Pre-processing (padding).
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in (0..<8).reversed() {
            message.append(UInt8((bitLength >> (UInt64(i) * 8)) & 0xFF))
        }

        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
            0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
            0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
            0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
            0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
            0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
            0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
            0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
            0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]

        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(message[j]) << 24) | (UInt32(message[j + 1]) << 16)
                     | (UInt32(message[j + 2]) << 8) | UInt32(message[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]

            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1
                d = c; c = b; b = a; a = t1 &+ t2
            }

            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }

        var out = [UInt8]()
        for value in h {
            out.append(UInt8((value >> 24) & 0xFF))
            out.append(UInt8((value >> 16) & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
            out.append(UInt8(value & 0xFF))
        }
        return out  // 32 bytes; first 16 used for the UUID.
    }
}
