import Foundation
import SwiftUI

// MARK: - Model

/// Where a live folder pulls its links from. Codable so it rides along in
/// `TabFolder` through session save/restore (Arc "Live folders" parity).
struct LiveFolderSource: Codable, Equatable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case rss            // RSS or Atom feed
        case githubPRs      // a repo's open pull requests
        case githubIssues   // a repo's open issues
        case gitlabMRs      // a GitLab project's open merge requests (needs token)
        case jiraIssues     // Jira issues matching a JQL query (needs email + API token)
        var id: String { rawValue }
        var label: String {
            switch self {
            case .rss: return "RSS / Atom feed"
            case .githubPRs: return "GitHub pull requests"
            case .githubIssues: return "GitHub issues"
            case .gitlabMRs: return "GitLab merge requests"
            case .jiraIssues: return "Jira issues"
            }
        }
        var placeholder: String {
            switch self {
            case .rss: return "https://example.com/feed.xml"
            case .githubPRs, .githubIssues: return "owner/repo"
            case .gitlabMRs: return "group/project  or  host/group/project"
            case .jiraIssues: return "yoursite.atlassian.net | assignee=currentUser()"
            }
        }
        var symbol: String {
            switch self {
            case .rss: return "dot.radiowaves.up.forward"
            case .githubPRs: return "arrow.triangle.pull"
            case .githubIssues: return "smallcircle.filled.circle"
            case .gitlabMRs: return "arrow.trianglehead.merge"
            case .jiraIssues: return "checklist"
            }
        }
        /// GitLab and Jira need credentials; RSS and GitHub stay anonymous.
        var needsToken: Bool { self == .gitlabMRs || self == .jiraIssues }
        var needsAccount: Bool { self == .jiraIssues }
    }

    var kind: Kind
    /// Feed URL (`rss`), `owner/repo` (GitHub kinds), `[host/]group/project`
    /// (`gitlabMRs`), or `host | JQL` (`jiraIssues`).
    var target: String
    /// Max items shown. Clamped 1…50.
    var limit: Int
    /// API token (GitLab personal access token / Jira API token). Only ever sent
    /// to the host named in `target`. nil for RSS / GitHub.
    ///
    /// Transient: deliberately excluded from Codable so it never lands in the
    /// session JSON on disk. The durable copy lives in the Keychain keyed by the
    /// owning folder's id (see `LiveFolderStore.refresh` / `BrowserStore.addLiveFolder`).
    /// It stays populated in memory for the current session so a refresh works
    /// immediately after the folder is added, before any Keychain round-trip.
    var token: String? = nil
    /// Jira account email (Basic-auth username). nil for other kinds. Not a
    /// secret, so it is persisted normally.
    var account: String?

    init(kind: Kind, target: String, limit: Int = 20, token: String? = nil, account: String? = nil) {
        self.kind = kind
        self.target = target
        self.limit = min(max(limit, 1), 50)
        self.token = token
        self.account = account
    }

    // `token` is intentionally absent from CodingKeys so it is neither written
    // nor read from disk; it is handled out-of-band via the Keychain.
    private enum CodingKeys: String, CodingKey { case kind, target, limit, account }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        target = try c.decode(String.self, forKey: .target)
        limit = (try c.decodeIfPresent(Int.self, forKey: .limit)) ?? 20
        account = try c.decodeIfPresent(String.self, forKey: .account)
        // token stays nil here; refresh() injects it from the Keychain.
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(target, forKey: .target)
        try c.encode(limit, forKey: .limit)
        try c.encodeIfPresent(account, forKey: .account)
        // token deliberately not encoded — see the property's doc comment.
    }
}

/// One fetched link in a live folder. Ephemeral — never persisted; refreshed
/// from the source.
struct LiveFolderItem: Identifiable, Equatable {
    var id: String { url }
    let title: String
    let url: String
    let subtitle: String?   // date / author / #number, shown dimmed under the title
}

struct LiveFolderError: Error { let message: String }

// MARK: - Store

/// Polls each live folder's source on an interval and publishes its current
/// items for the sidebar. Independent of the tab model: live items are links,
/// not open tabs, so they don't touch `TabFolder.tabIDs`.
final class LiveFolderStore: ObservableObject {
    static let shared = LiveFolderStore()

    @Published private(set) var items: [UUID: [LiveFolderItem]] = [:]
    @Published private(set) var refreshing: Set<UUID> = []
    @Published private(set) var lastUpdated: [UUID: Date] = [:]
    @Published private(set) var errors: [UUID: String] = [:]

    private var timer: Timer?
    private var foldersProvider: (() -> [TabFolder])?
    private static let pollInterval: TimeInterval = 900  // 15 min

    /// Begin periodic refresh (plus one immediate pass). `provider` returns the
    /// current set of folders across all Spaces so background Spaces stay fresh.
    /// Idempotent; updates the provider each call.
    func start(provider: @escaping () -> [TabFolder]) {
        foldersProvider = provider
        if timer == nil {
            // Reference the singleton rather than capturing self so the (Sendable)
            // timer block holds nothing non-Sendable.
            let t = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { _ in
                LiveFolderStore.shared.refreshAll()
            }
            t.tolerance = 60
            timer = t
        }
        refreshAll()
    }

    func refreshAll() {
        for folder in (foldersProvider?() ?? []) where folder.liveSource != nil {
            refresh(folder)
        }
    }

    /// Fetch one folder's source. No-op if it isn't live or a refresh is already
    /// in flight for it.
    /// Keychain account under which a folder's API token is stored.
    static func tokenAccount(for id: UUID) -> String { "livefolder.token.\(id.uuidString)" }

    func refresh(_ folder: TabFolder) {
        guard var source = folder.liveSource, !refreshing.contains(folder.id) else { return }
        let id = folder.id
        // Pull the secret from the Keychain if the in-memory copy is empty
        // (e.g. after an app restart, when the persisted source has no token).
        if source.kind.needsToken, (source.token?.isEmpty ?? true) {
            source.token = Keychain.get(Self.tokenAccount(for: id))
        }
        refreshing.insert(id)
        // Capture only Sendable values (source, id); deliver results back on the
        // main actor via the singleton — no non-Sendable self in the Task.
        Task {
            do {
                let fetched = try await Self.fetch(source)
                await MainActor.run { LiveFolderStore.shared.apply(id: id, items: fetched, error: nil) }
            } catch {
                let msg = (error as? LiveFolderError)?.message ?? "Couldn't refresh"
                await MainActor.run { LiveFolderStore.shared.apply(id: id, items: nil, error: msg) }
            }
        }
    }

    @MainActor private func apply(id: UUID, items newItems: [LiveFolderItem]?, error: String?) {
        if let newItems { items[id] = newItems; lastUpdated[id] = Date() }
        errors[id] = error
        refreshing.remove(id)
    }

    /// Drop cached state for a removed folder.
    func forget(_ id: UUID) {
        items[id] = nil; lastUpdated[id] = nil; errors[id] = nil; refreshing.remove(id)
        Keychain.delete(Self.tokenAccount(for: id))
    }

    // MARK: Fetch (off-main; nonisolated)

    private static func fetch(_ source: LiveFolderSource) async throws -> [LiveFolderItem] {
        switch source.kind {
        case .rss:          return try await fetchRSS(source.target)
        case .githubPRs:    return try await fetchGitHub(repo: source.target, pulls: true)
        case .githubIssues: return try await fetchGitHub(repo: source.target, pulls: false)
        case .gitlabMRs:
            return try await fetchGitLab(target: source.target, token: source.token, limit: source.limit)
        case .jiraIssues:
            return try await fetchJira(target: source.target, account: source.account,
                                       token: source.token, limit: source.limit)
        }
    }

    private static func request(_ url: URL, accept: String? = nil,
                                headers: [String: String] = [:]) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 20)
        // Generic client identifier — never the user's email (GitHub requires a UA).
        r.setValue("Millie", forHTTPHeaderField: "User-Agent")
        if let accept { r.setValue(accept, forHTTPHeaderField: "Accept") }
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    private static func load(_ url: URL, accept: String? = nil,
                             headers: [String: String] = [:]) async throws -> Data {
        do {
            let (data, response) = try await URLSession.shared.data(
                for: request(url, accept: accept, headers: headers))
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if !headers.isEmpty, http.statusCode == 401 || http.statusCode == 403 {
                    throw LiveFolderError(message: "Not authorized — check your token")
                }
                throw LiveFolderError(message: "Source returned HTTP \(http.statusCode)")
            }
            return data
        } catch let e as LiveFolderError {
            throw e
        } catch {
            throw LiveFolderError(message: "Network error")
        }
    }

    // MARK: RSS / Atom

    private static func fetchRSS(_ target: String) async throws -> [LiveFolderItem] {
        guard let url = URL(string: target.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.hasPrefix("http") == true else {
            throw LiveFolderError(message: "Enter a full feed URL")
        }
        let data = try await load(url, accept: "application/rss+xml, application/atom+xml, application/xml, text/xml")
        let parser = RSSFeedParser()
        guard parser.parse(data) else { throw LiveFolderError(message: "Couldn't read this feed") }
        if parser.items.isEmpty { throw LiveFolderError(message: "No entries in this feed") }
        return parser.items
    }

    // MARK: GitHub

    private static func fetchGitHub(repo: String, pulls: Bool) async throws -> [LiveFolderItem] {
        let slug = repo.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://github.com/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = slug.split(separator: "/")
        guard parts.count == 2 else { throw LiveFolderError(message: "Use owner/repo") }
        let endpoint = pulls ? "pulls" : "issues"
        guard let url = URL(string: "https://api.github.com/repos/\(slug)/\(endpoint)?state=open&per_page=50&sort=updated") else {
            throw LiveFolderError(message: "Use owner/repo")
        }
        let data = try await load(url, accept: "application/vnd.github+json")
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw LiveFolderError(message: "Couldn't read GitHub response")
        }
        let fmtIn = ISO8601DateFormatter()
        var out: [LiveFolderItem] = []
        for obj in arr {
            // The issues endpoint also returns PRs; skip them for a pure issue list.
            if !pulls, obj["pull_request"] != nil { continue }
            guard let title = obj["title"] as? String,
                  let link = obj["html_url"] as? String else { continue }
            let number = (obj["number"] as? Int).map { "#\($0)" } ?? ""
            let user = ((obj["user"] as? [String: Any])?["login"] as? String).map { "@\($0)" } ?? ""
            var when = ""
            if let updated = obj["updated_at"] as? String, let d = fmtIn.date(from: updated) {
                when = relativeDate(d)
            }
            let subtitle = [number, user, when].filter { !$0.isEmpty }.joined(separator: " · ")
            out.append(LiveFolderItem(title: title, url: link, subtitle: subtitle.isEmpty ? nil : subtitle))
        }
        if out.isEmpty { throw LiveFolderError(message: pulls ? "No open pull requests" : "No open issues") }
        return out
    }

    // MARK: GitLab

    /// `target` is `group/project`, `host/group/project` (self-hosted), or a full
    /// URL. The token goes only to the resolved host.
    private static func fetchGitLab(target: String, token: String?, limit: Int) async throws -> [LiveFolderItem] {
        var t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where t.lowercased().hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
        }
        if let r = t.range(of: "/-/") { t = String(t[..<r.lowerBound]) }
        if t.hasSuffix(".git") { t = String(t.dropLast(4)) }
        var parts = t.split(separator: "/").map(String.init)
        var host = "gitlab.com"
        // A leading dotted component followed by group/project is a host.
        if parts.count >= 3, parts[0].contains(".") { host = parts.removeFirst() }
        guard parts.count >= 2 else { throw LiveFolderError(message: "Use group/project") }
        let project = parts.joined(separator: "/")
        // The project path is one URL segment: its slashes must be %2F.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        guard let encoded = project.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw LiveFolderError(message: "Use group/project")
        }
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        c.percentEncodedPath = "/api/v4/projects/\(encoded)/merge_requests"
        c.queryItems = [URLQueryItem(name: "state", value: "opened"),
                        URLQueryItem(name: "per_page", value: String(limit)),
                        URLQueryItem(name: "order_by", value: "updated_at")]
        guard let url = c.url else { throw LiveFolderError(message: "Use group/project") }

        // Auth: an explicit personal access token (self-hosted, or a user who
        // pasted one) goes in the PRIVATE-TOKEN header on any host. Otherwise use
        // the GitLab OAuth login — gitlab.com only, since the app's client_id is
        // registered there.
        let data: Data
        if let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            data = try await load(url, accept: "application/json", headers: ["PRIVATE-TOKEN": token])
        } else {
            guard host == "gitlab.com" else {
                throw LiveFolderError(message: "Self-hosted GitLab needs an access token.")
            }
            data = try await gitlabOAuthFetch(url)
        }
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw LiveFolderError(message: "Couldn't read GitLab response")
        }
        let fmtFrac = ISO8601DateFormatter()
        fmtFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fmtPlain = ISO8601DateFormatter()
        var out: [LiveFolderItem] = []
        for obj in arr {
            guard let title = obj["title"] as? String,
                  let link = obj["web_url"] as? String else { continue }
            let number = (obj["iid"] as? Int).map { "!\($0)" } ?? ""
            let user = ((obj["author"] as? [String: Any])?["username"] as? String).map { "@\($0)" } ?? ""
            var when = ""
            if let updated = obj["updated_at"] as? String,
               let d = fmtFrac.date(from: updated) ?? fmtPlain.date(from: updated) {
                when = relativeDate(d)
            }
            let subtitle = [number, user, when].filter { !$0.isEmpty }.joined(separator: " · ")
            out.append(LiveFolderItem(title: title, url: link, subtitle: subtitle.isEmpty ? nil : subtitle))
        }
        if out.isEmpty { throw LiveFolderError(message: "No open merge requests") }
        return out
    }

    /// Fetch a gitlab.com API URL with the signed-in OAuth access token (Bearer),
    /// refreshing once on a 401 before giving up. Translates `GitLabAuthError`
    /// (e.g. "not signed in") into a `LiveFolderError` so it surfaces inline.
    private static func gitlabOAuthFetch(_ url: URL) async throws -> Data {
        func attempt(_ bearer: String) async throws -> (Data, Int) {
            var req = URLRequest(url: url)
            req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: req)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        do {
            let token = try await GitLabAuth.accessToken()
            var (data, status) = try await attempt(token)
            if status == 401 {
                let fresh = try await GitLabAuth.accessToken(forceRefresh: true)
                (data, status) = try await attempt(fresh)
            }
            guard (200...299).contains(status) else {
                if status == 401 || status == 403 {
                    throw LiveFolderError(message: "GitLab authorization failed — log in again.")
                }
                throw LiveFolderError(message: "GitLab returned HTTP \(status)")
            }
            return data
        } catch let e as GitLabAuthError {
            throw LiveFolderError(message: e.message)
        }
    }

    // MARK: Jira

    /// `target` is `site.atlassian.net | JQL`. Basic auth (email:API token) is
    /// sent only to that site.
    private static func fetchJira(target: String, account: String?, token: String?,
                                  limit: Int) async throws -> [LiveFolderItem] {
        guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty,
              let account = account?.trimmingCharacters(in: .whitespacesAndNewlines), !account.isEmpty else {
            throw LiveFolderError(message: "Add your Jira email and API token")
        }
        let pieces = target.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        var host = (pieces.first.map { String($0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where host.lowercased().hasPrefix(prefix) {
            host = String(host.dropFirst(prefix.count))
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !host.isEmpty, !host.contains("/"), host.contains(".") else {
            throw LiveFolderError(message: "Use yoursite.atlassian.net | JQL")
        }
        var jql = pieces.count > 1
            ? String(pieces[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if jql.isEmpty { jql = "assignee = currentUser() AND resolution = Unresolved ORDER BY updated DESC" }
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        // /search/jql replaces the removed /rest/api/3/search endpoint.
        c.path = "/rest/api/3/search/jql"
        c.queryItems = [URLQueryItem(name: "jql", value: jql),
                        URLQueryItem(name: "maxResults", value: String(limit)),
                        URLQueryItem(name: "fields", value: "summary,status,updated")]
        guard let url = c.url else { throw LiveFolderError(message: "Use yoursite.atlassian.net | JQL") }
        let basic = Data("\(account):\(token)".utf8).base64EncodedString()
        let data = try await load(url, accept: "application/json",
                                  headers: ["Authorization": "Basic \(basic)"])
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let issues = root["issues"] as? [[String: Any]] else {
            throw LiveFolderError(message: "Couldn't read Jira response")
        }
        let fmtIn = DateFormatter()
        fmtIn.locale = Locale(identifier: "en_US_POSIX")
        fmtIn.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        var out: [LiveFolderItem] = []
        for obj in issues {
            guard let key = obj["key"] as? String,
                  let fields = obj["fields"] as? [String: Any],
                  let summary = fields["summary"] as? String else { continue }
            let status = (fields["status"] as? [String: Any])?["name"] as? String ?? ""
            var when = ""
            if let updated = fields["updated"] as? String, let d = fmtIn.date(from: updated) {
                when = relativeDate(d)
            }
            let subtitle = [status, when].filter { !$0.isEmpty }.joined(separator: " · ")
            out.append(LiveFolderItem(title: "\(key) \(summary)", url: "https://\(host)/browse/\(key)",
                                      subtitle: subtitle.isEmpty ? nil : subtitle))
        }
        if out.isEmpty { throw LiveFolderError(message: "No matching issues") }
        return out
    }

    private static func relativeDate(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - RSS / Atom parser

/// Minimal RSS 2.0 + Atom parser: pulls <item>/<entry> title + link (+ date).
private final class RSSFeedParser: NSObject, XMLParserDelegate {
    private(set) var items: [LiveFolderItem] = []

    private var inItem = false
    private var current = ""          // text accumulator
    private var title = ""
    private var link = ""
    private var date = ""
    private var element = ""

    func parse(_ data: Data) -> Bool {
        let parser = XMLParser(data: data)
        parser.delegate = self
        return parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attrs: [String: String]) {
        element = name.lowercased()
        current = ""
        switch element {
        case "item", "entry":
            inItem = true; title = ""; link = ""; date = ""
        case "link" where inItem:
            // Atom carries the URL in an href attribute; prefer the alternate.
            if let href = attrs["href"], !href.isEmpty {
                if link.isEmpty || attrs["rel"] == "alternate" || attrs["rel"] == nil { link = href }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        current += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let s = String(data: CDATABlock, encoding: .utf8) { current += s }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let el = name.lowercased()
        let text = current.trimmingCharacters(in: .whitespacesAndNewlines)
        switch el {
        case "title" where inItem:
            if title.isEmpty { title = text }
        case "link" where inItem:
            if link.isEmpty, !text.isEmpty { link = text }   // RSS text-node link
        case "pubdate", "published", "updated", "dc:date":
            if inItem, date.isEmpty { date = text }
        case "item", "entry":
            if !title.isEmpty, !link.isEmpty {
                items.append(LiveFolderItem(title: title, url: link,
                                            subtitle: date.isEmpty ? nil : date))
            }
            inItem = false
        default:
            break
        }
        current = ""
    }
}
