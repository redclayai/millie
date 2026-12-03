import Foundation
import Security
import Combine

/// Shared Collections — curated lists of links the signed-in user owns and can
/// publish by a capability URL. Backed by the same authenticated Supabase REST
/// path the rest of the app syncs over (`MillieSync.supabaseRequest`), so RLS
/// auto-scopes every read and write to the current user via the row defaults
/// (`user_id default auth.uid()`). We never send `user_id` ourselves.
///
/// Tables (schema already applied server-side):
///   millie_shared_collections(id, name, symbol, share_token unique, is_public, …, deleted)
///   millie_shared_collection_items(id, collection_id, url, title, favicon_url, sort_order, …, deleted)
/// RPC `get_shared_collection(p_token)` returns a public, non-deleted collection
/// and its items for a valid token (anon- or auth-callable) — used for recipient
/// viewing.
///
/// Mutations are soft deletes (`deleted = true`); the sync layer's convention.
@MainActor
final class CollectionsStore: ObservableObject {
    static let shared = CollectionsStore()

    /// The user's own collections, newest-touched first.
    @Published private(set) var collections: [SharedCollection] = []
    /// Items grouped by collection id.
    @Published private(set) var itemsByCollection: [UUID: [SharedCollectionItem]] = [:]
    @Published private(set) var isLoading = false
    @Published var statusMessage: String?

    /// Canonical public share base on Millie's own domain. Recipient viewing is
    /// Millie-only for v1: in Millie the link is intercepted and opened natively
    /// (see `SharedCollectionLink`); a web viewer at this host can be added later
    /// with no schema change.
    static let shareBase = "https://millie.redclayai.com/c/"

    private var sync: MillieSync { MillieSync.shared }

    private init() {}

    var isAvailable: Bool { sync.hasActiveSession }

    func items(for id: UUID) -> [SharedCollectionItem] {
        itemsByCollection[id] ?? []
    }

    func collection(_ id: UUID) -> SharedCollection? {
        collections.first { $0.id == id }
    }

    // MARK: Load

    /// Pull the user's collections and their items. RLS returns only the signed-in
    /// user's rows, so no client-side user filter is needed.
    func load() async {
        guard sync.hasActiveSession else { collections = []; itemsByCollection = [:]; return }
        isLoading = true
        defer { isLoading = false }
        do {
            let cols: [SharedCollection] = try await get(
                "/rest/v1/millie_shared_collections?select=*&deleted=eq.false&order=updated_at.desc")
            let its: [SharedCollectionItem] = try await get(
                "/rest/v1/millie_shared_collection_items?select=*&deleted=eq.false&order=sort_order.asc")
            collections = cols
            itemsByCollection = Dictionary(grouping: its, by: { $0.collection_id })
        } catch {
            statusMessage = "Couldn't load your collections."
        }
    }

    // MARK: Collection CRUD

    /// Create a new, private collection. The share token is generated up front so
    /// a later Share is a single `is_public` flip; while private the RPC never
    /// returns the collection, so the token is inert until shared.
    @discardableResult
    func create(name: String, symbol: String = "glyph-circle") async -> UUID? {
        guard sync.hasActiveSession else { statusMessage = "Sign in to create a collection."; return nil }
        let id = UUID()
        let body = NewCollection(id: id.uuidString, name: name, symbol: symbol,
                                 share_token: Self.makeToken(), is_public: false)
        do {
            try await post("/rest/v1/millie_shared_collections", encode: body)
            await load()
            return id
        } catch {
            statusMessage = "Couldn't create the collection."
            return nil
        }
    }

    func rename(_ id: UUID, to name: String) async {
        await patchCollection(id, body: ["name": name])
    }

    /// Soft-delete the collection and its items (so a stale recipient fetch of a
    /// since-deleted collection returns nothing).
    func delete(_ id: UUID) async {
        await patchCollection(id, body: ["deleted": true])
        try? await patchItems(collectionID: id, body: ["deleted": true])
        await load()
    }

    /// Publish: set `is_public = true`. The share token already exists.
    func setShared(_ id: UUID, _ shared: Bool) async {
        await patchCollection(id, body: ["is_public": shared])
    }

    /// The capability URL for a (shared) collection. A token is unguessable but
    /// NOT a secret — it is meant to live in a URL. Returns nil when unshared.
    func shareURL(for id: UUID) -> URL? {
        guard let c = collection(id), c.is_public else { return nil }
        return URL(string: Self.shareBase + c.share_token)
    }

    // MARK: Item CRUD

    func addItem(to collectionID: UUID, url: String, title: String, faviconURL: String?) async {
        guard sync.hasActiveSession else { return }
        let order = (items(for: collectionID).map(\.sort_order).max() ?? 0) + 1
        let body = NewItem(id: UUID().uuidString, collection_id: collectionID.uuidString,
                           url: url, title: title, favicon_url: faviconURL, sort_order: order)
        do {
            try await post("/rest/v1/millie_shared_collection_items", encode: body)
            await load()
        } catch {
            statusMessage = "Couldn't add to the collection."
        }
    }

    func removeItem(_ item: SharedCollectionItem) async {
        do {
            try await patch("/rest/v1/millie_shared_collection_items?id=eq.\(item.id.uuidString)",
                            body: ["deleted": true, "updated_at": Self.iso(Date())])
            await load()
        } catch {
            statusMessage = "Couldn't remove the item."
        }
    }

    // MARK: Recipient viewing (public RPC)

    /// Fetch a shared collection by token via the SECURITY-DEFINER RPC. Works
    /// signed-in or anonymous. Everything returned is UNTRUSTED remote data and is
    /// clamped/validated before it is shown or imported. Returns nil when the
    /// token is unknown, private, or deleted.
    func fetchShared(token: String) async -> SharedCollectionPreview? {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 256 else { return nil }
        let payload = try? JSONSerialization.data(withJSONObject: ["p_token": clean])
        do {
            let data = try await sync.supabaseRequest(
                path: "/rest/v1/rpc/get_shared_collection",
                method: "POST",
                body: payload,
                prefer: nil,
                authed: sync.hasActiveSession)
            return SharedCollectionPreview(untrustedRPCData: data)
        } catch {
            return nil
        }
    }

    /// Import a fetched shared collection into the signed-in user's own
    /// collections. The copy is private; the user re-shares to get their own
    /// token (never the recipient's).
    @discardableResult
    func importShared(_ preview: SharedCollectionPreview) async -> UUID? {
        guard sync.hasActiveSession else { statusMessage = "Sign in to import."; return nil }
        guard let id = await create(name: preview.name.isEmpty ? "Shared collection" : preview.name,
                                    symbol: preview.symbol) else { return nil }
        for item in preview.items {
            await addItem(to: id, url: item.url, title: item.title, faviconURL: item.faviconURL)
        }
        return id
    }

    // MARK: REST helpers (through MillieSync's authenticated path)

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let data = try await sync.supabaseRequest(path: path, method: "GET")
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func post<T: Encodable>(_ path: String, encode body: T) async throws {
        let data = try JSONEncoder().encode(body)
        _ = try await sync.supabaseRequest(path: path, method: "POST", body: data)
    }

    private func patch(_ path: String, body: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: body)
        _ = try await sync.supabaseRequest(path: path, method: "PATCH", body: data)
    }

    private func patchCollection(_ id: UUID, body: [String: Any]) async {
        var b = body
        b["updated_at"] = Self.iso(Date())
        // Optimistic local update so the UI reflects the change immediately.
        if let idx = collections.firstIndex(where: { $0.id == id }) {
            if let name = body["name"] as? String { collections[idx].name = name }
            if let pub = body["is_public"] as? Bool { collections[idx].is_public = pub }
        }
        do {
            try await patch("/rest/v1/millie_shared_collections?id=eq.\(id.uuidString)", body: b)
        } catch {
            statusMessage = "Couldn't save the change."
            await load()
        }
    }

    private func patchItems(collectionID: UUID, body: [String: Any]) async throws {
        var b = body
        b["updated_at"] = Self.iso(Date())
        try await patch("/rest/v1/millie_shared_collection_items?collection_id=eq.\(collectionID.uuidString)",
                        body: b)
    }

    // MARK: Token + ISO

    /// 128 bits of randomness, base64url, unpadded (~22 chars). Capability token,
    /// not a secret: unguessable so it can safely ride in a share URL.
    private static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static func iso(_ d: Date) -> String { isoFormatter.string(from: d) }
}

// MARK: - Full-page overlay state

/// What the Shared Collections full-page surface is showing.
enum CollectionsOverlay: Equatable {
    /// One of the signed-in user's own collections (editable).
    case editor(UUID)
    /// A read-only preview of a collection opened from a share-link token.
    case sharedPreview(token: String)
}

// MARK: - Row models (snake_case columns)

struct SharedCollection: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var symbol: String
    var share_token: String
    var is_public: Bool
    var created_at: String?
    var updated_at: String?
    var deleted: Bool?
}

struct SharedCollectionItem: Codable, Identifiable, Equatable {
    var id: UUID
    var collection_id: UUID
    var url: String
    var title: String
    var favicon_url: String?
    var sort_order: Double
    var created_at: String?
    var updated_at: String?
    var deleted: Bool?
}

// MARK: - Insert payloads (only the columns the client owns; RLS/DB fill the rest)

private struct NewCollection: Encodable {
    let id: String
    let name: String
    let symbol: String
    let share_token: String
    let is_public: Bool
}

private struct NewItem: Encodable {
    let id: String
    let collection_id: String
    let url: String
    let title: String
    let favicon_url: String?
    let sort_order: Double
}

// MARK: - Recipient preview (decoded defensively from the RPC's jsonb)

/// A read-only snapshot of someone else's shared collection. Built from the
/// untrusted jsonb the RPC returns; tolerant of field-shape variation and
/// clamped to sane bounds so a hostile row can't blow up the viewer.
struct SharedCollectionPreview: Equatable {
    struct Item: Equatable {
        let url: String
        let title: String
        let faviconURL: String?
    }
    let name: String
    let symbol: String
    let items: [Item]

    /// Hard caps on untrusted content.
    private static let maxItems = 2000
    private static let maxText = 2048

    init?(untrustedRPCData data: Data) {
        // The RPC returns the collection object directly, or `null` for a bad token.
        guard let any = try? JSONSerialization.jsonObject(with: data),
              let obj = any as? [String: Any] else { return nil }
        let name = (obj["name"] as? String) ?? ""
        let symbol = (obj["symbol"] as? String) ?? "glyph-circle"
        let rawItems = (obj["items"] as? [[String: Any]]) ?? []
        var out: [Item] = []
        for row in rawItems.prefix(Self.maxItems) {
            guard let url = (row["url"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  Self.isOpenableURL(url) else { continue }
            let title = (row["title"] as? String) ?? ""
            let favicon = row["favicon_url"] as? String
            out.append(Item(url: String(url.prefix(Self.maxText)),
                            title: String(title.prefix(Self.maxText)),
                            faviconURL: favicon.map { String($0.prefix(Self.maxText)) }))
        }
        self.name = String(name.prefix(Self.maxText))
        self.symbol = String(symbol.prefix(64))
        self.items = out
    }

    /// Only ever open/import plain web links from an untrusted collection — never
    /// file:, millie:, javascript:, data:, etc.
    private static func isOpenableURL(_ raw: String) -> Bool {
        guard let scheme = URLComponents(string: raw)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

// MARK: - Share-link parsing (deep-link / paste interception)

/// Recognizes a Shared Collection capability link in text the user pastes into
/// the omnibox, and extracts its token. Both the canonical web URL
/// (`https://millie.redclayai.com/c/<token>`) and the in-app form
/// (`millie://collection?token=<token>`) are accepted so a recipient can open a
/// share link natively in Millie.
enum SharedCollectionLink {
    static func token(from input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: text), let scheme = comps.scheme?.lowercased()
        else { return nil }

        // millie://collection?token=…  (or legacy mori://)
        if scheme == "millie" || scheme == "mori",
           comps.host == "collection" || comps.path == "collection" {
            if let t = comps.queryItems?.first(where: { $0.name == "token" })?.value {
                return sanitize(t)
            }
        }

        // https://millie.redclayai.com/c/<token>
        if (scheme == "https" || scheme == "http"),
           (comps.host == "millie.redclayai.com" || comps.host == "www.millie.redclayai.com") {
            let parts = comps.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if parts.count == 2, parts[0] == "c" { return sanitize(parts[1]) }
        }
        return nil
    }

    private static func sanitize(_ token: String) -> String? {
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 256,
              t.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return t
    }
}
