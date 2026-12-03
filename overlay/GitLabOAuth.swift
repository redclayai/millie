import Foundation
import AppKit
import Network
import CryptoKit
import Combine

/// GitLab OAuth 2.0 for Live folders — a public-client **PKCE** flow (no client
/// secret), per RFC 8252. The user clicks "Log in with GitLab" once; every
/// `gitlabMRs` live folder on gitlab.com then reuses the stored tokens, so the
/// end user never has to mint or paste a personal access token.
///
/// Design notes:
/// - **Public client / PKCE**: the GitLab app is registered with *Confidential*
///   unchecked, so the token exchange sends only `client_id` + `code_verifier`.
///   There is no secret in the app bundle.
/// - **Loopback redirect**: we listen on `127.0.0.1` on an OS-assigned ephemeral
///   port. GitLab ignores the port for a loopback **IP literal** (RFC 8252 §7.3),
///   so the single registered redirect `http://127.0.0.1/oauth/gitlab/callback`
///   matches any runtime port — no fixed-port collisions, no custom URL scheme,
///   no Info.plist change.
/// - **Scope `read_api`**: read-only; enough to list merge requests and read the
///   signed-in user.
/// - Self-hosted GitLab is out of scope here (a baked `client_id` only works for
///   the instance it was registered on); those folders keep the PAT field.
///
/// Tokens live in the Keychain (reusing `Keychain`, service `app.millie.byok`);
/// the display username lives in `UserDefaults`. Access tokens are refreshed
/// proactively by expiry and reactively on a 401, and GitLab rotates the refresh
/// token on every refresh, so the new one is always persisted.
@MainActor
final class GitLabAuth: ObservableObject {
    static let shared = GitLabAuth()

    /// GitLab OAuth **Application ID** (client_id) for the "Millie" app registered
    /// at https://gitlab.com/-/user_settings/applications with redirect
    /// `http://127.0.0.1/oauth/gitlab/callback`, *Confidential* unchecked, scope
    /// `read_api`. There is no client secret (public PKCE client).
    static let clientID = "REPLACE_WITH_GITLAB_APPLICATION_ID"

    static let authorizeURL = URL(string: "https://gitlab.com/oauth/authorize")!
    static let tokenURL = URL(string: "https://gitlab.com/oauth/token")!
    static let userURL = URL(string: "https://gitlab.com/api/v4/user")!
    static let scope = "read_api"
    static let redirectPath = "/oauth/gitlab/callback"

    // Keychain accounts (service app.millie.byok) + a UserDefaults display key.
    private static let kRefresh = "oauth.gitlab.refresh"
    private static let kAccess = "oauth.gitlab.access"
    private static let kExpiry = "oauth.gitlab.expiry"     // epoch seconds (String)
    private static let kUsername = "oauth.gitlab.username"  // UserDefaults, not secret

    /// @username of the connected account, or nil when signed out. Drives the
    /// Live-folder dialog's "Log in / Connected as …" state.
    @Published private(set) var connectedUsername: String?
    /// True while a login round-trip is in flight (button shows a spinner).
    @Published private(set) var isAuthorizing = false
    /// Last login error, surfaced inline in the dialog.
    @Published private(set) var lastError: String?

    var isConfigured: Bool { Self.clientID != "REPLACE_WITH_GITLAB_APPLICATION_ID" && !Self.clientID.isEmpty }
    var isConnected: Bool { connectedUsername != nil }

    private init() {
        connectedUsername = UserDefaults.standard.string(forKey: Self.kUsername)
        // If the username survived but the refresh token didn't (e.g. Keychain
        // reset), treat as signed out.
        if connectedUsername != nil, Keychain.get(Self.kRefresh) == nil {
            connectedUsername = nil
            UserDefaults.standard.removeObject(forKey: Self.kUsername)
        }
    }

    // MARK: - Public API

    func logIn() {
        guard isConfigured else {
            lastError = "GitLab login isn't configured in this build."
            return
        }
        guard !isAuthorizing else { return }
        isAuthorizing = true
        lastError = nil
        Task {
            do {
                let tokens = try await Self.runAuthorizationFlow()
                try Self.persist(tokens)
                let username = try await Self.fetchUsername(accessToken: tokens.accessToken)
                UserDefaults.standard.set(username, forKey: Self.kUsername)
                self.connectedUsername = username
                self.isAuthorizing = false
            } catch is CancellationError {
                self.isAuthorizing = false
            } catch {
                self.lastError = (error as? GitLabAuthError)?.message ?? "GitLab login failed."
                self.isAuthorizing = false
            }
        }
    }

    func logOut() {
        Keychain.delete(Self.kRefresh)
        Keychain.delete(Self.kAccess)
        Keychain.delete(Self.kExpiry)
        UserDefaults.standard.removeObject(forKey: Self.kUsername)
        connectedUsername = nil
        lastError = nil
    }

    /// A currently-valid access token for API calls, refreshing if the cached one
    /// is expired (or `forceRefresh` after a 401). Callable off the main actor;
    /// it only touches the Keychain + network. Throws `GitLabAuthError` with a
    /// user-facing message when the user isn't signed in or the refresh fails.
    nonisolated static func accessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh,
           let token = Keychain.get(kAccess),
           let expiryStr = Keychain.get(kExpiry),
           let expiry = Double(expiryStr),
           // 60s skew so we don't hand out a token about to expire mid-request.
           Date().timeIntervalSince1970 < expiry - 60 {
            return token
        }
        guard let refresh = Keychain.get(kRefresh) else {
            throw GitLabAuthError("Log in with GitLab to load this folder.")
        }
        let tokens = try await refreshTokens(refresh: refresh)
        try persist(tokens)
        return tokens.accessToken
    }

    /// Clears tokens from a background context after an unrecoverable auth error
    /// (e.g. the refresh token was revoked). Hops to the main actor to update the
    /// published state so the dialog reflects the signed-out state.
    nonisolated static func invalidate() {
        Keychain.delete(kRefresh)
        Keychain.delete(kAccess)
        Keychain.delete(kExpiry)
        UserDefaults.standard.removeObject(forKey: kUsername)
        Task { @MainActor in
            GitLabAuth.shared.connectedUsername = nil
        }
    }

    // MARK: - Token model + persistence

    struct Tokens {
        let accessToken: String
        let refreshToken: String
        let expiresAt: Double  // epoch seconds
    }

    nonisolated private static func persist(_ t: Tokens) throws {
        Keychain.set(t.accessToken, for: kAccess)
        Keychain.set(t.refreshToken, for: kRefresh)
        Keychain.set(String(t.expiresAt), for: kExpiry)
    }

    nonisolated private static func parseTokens(_ data: Data) throws -> Tokens {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access_token"] as? String,
              let refresh = obj["refresh_token"] as? String else {
            throw GitLabAuthError("GitLab returned an unexpected token response.")
        }
        let expiresIn = (obj["expires_in"] as? Double) ?? 7200
        return Tokens(accessToken: access, refreshToken: refresh,
                      expiresAt: Date().timeIntervalSince1970 + expiresIn)
    }

    // MARK: - Network steps

    nonisolated private static func fetchUsername(accessToken: String) async throws -> String {
        var req = URLRequest(url: userURL)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let username = obj["username"] as? String else {
            throw GitLabAuthError("Couldn't read your GitLab account.")
        }
        return username
    }

    nonisolated private static func refreshTokens(refresh: String) async throws -> Tokens {
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody([
            "client_id": clientID,
            "refresh_token": refresh,
            "grant_type": "refresh_token",
            // redirect_uri is required by GitLab on refresh; any registered value
            // matches the loopback IP literal regardless of port.
            "redirect_uri": "http://127.0.0.1\(redirectPath)",
        ])
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw GitLabAuthError("No response from GitLab.")
        }
        if http.statusCode == 400 || http.statusCode == 401 {
            // Refresh token revoked/expired → force a fresh login next time.
            invalidate()
            throw GitLabAuthError("Your GitLab session expired — log in again.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw GitLabAuthError("GitLab refresh failed (HTTP \(http.statusCode)).")
        }
        return try parseTokens(data)
    }

    /// Runs the full interactive authorization: PKCE + loopback listener + open
    /// the system browser + exchange the returned code for tokens.
    nonisolated private static func runAuthorizationFlow() async throws -> Tokens {
        let verifier = pkceVerifier()
        let challenge = pkceChallenge(verifier)
        let state = randomToken(32)

        let listener = try LoopbackListener()
        let port = try await listener.start()
        let redirectURI = "http://127.0.0.1:\(port)\(redirectPath)"

        var comps = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let authURL = comps.url else {
            listener.cancel()
            throw GitLabAuthError("Couldn't build the GitLab sign-in URL.")
        }

        await MainActor.run { NSWorkspace.shared.open(authURL) }

        // Wait for the browser redirect (5-minute cap so a cancelled login can't
        // leak a listener forever).
        let result: LoopbackListener.Result
        do {
            result = try await listener.awaitCallback(timeout: 300)
        } catch {
            listener.cancel()
            throw error
        }
        listener.cancel()

        guard result.state == state else {
            throw GitLabAuthError("GitLab sign-in failed a security check (state mismatch).")
        }
        guard let code = result.code else {
            throw GitLabAuthError(result.error ?? "GitLab sign-in was cancelled.")
        }
        return try await exchangeCode(code, verifier: verifier, redirectURI: redirectURI)
    }

    nonisolated private static func exchangeCode(_ code: String, verifier: String,
                                                 redirectURI: String) async throws -> Tokens {
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody([
            "client_id": clientID,
            "code": code,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
        ])
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw GitLabAuthError("GitLab token exchange failed (HTTP \(code)).")
        }
        return try parseTokens(data)
    }

    // MARK: - PKCE + helpers

    nonisolated private static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        let pairs = fields.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }
        return pairs.joined(separator: "&").data(using: .utf8) ?? Data()
    }

    nonisolated private static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return data
    }

    /// base64url without padding.
    nonisolated private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated private static func pkceVerifier() -> String { base64url(randomBytes(64)) }
    nonisolated private static func pkceChallenge(_ verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64url(Data(digest))
    }
    nonisolated private static func randomToken(_ bytes: Int) -> String { base64url(randomBytes(bytes)) }
}

struct GitLabAuthError: Error { let message: String; init(_ m: String) { message = m } }

// MARK: - Minimal single-shot loopback HTTP listener

/// A throwaway `127.0.0.1` listener that accepts exactly one GET to the OAuth
/// redirect path, parses `code`/`state`/`error` from the query, replies with a
/// tiny "you can close this tab" page, and resolves. Bound to an OS-assigned
/// ephemeral port (GitLab ignores the port for a loopback IP literal).
private final class LoopbackListener: @unchecked Sendable {
    struct Result { let code: String?; let state: String?; let error: String? }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.millie.gitlab.oauth")
    private var callbackCont: CheckedContinuation<Result, Error>?
    private var finished = false

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    /// Starts listening; resolves with the chosen port once ready.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { cont in
            var resumed = false
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = self.listener.port?.rawValue, !resumed {
                        resumed = true; cont.resume(returning: port)
                    }
                case .failed(let err):
                    if !resumed { resumed = true; cont.resume(throwing: err) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
        }
    }

    func awaitCallback(timeout: TimeInterval) async throws -> Result {
        try await withThrowingTaskGroup(of: Result.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    self.queue.async {
                        if self.finished { cont.resume(throwing: CancellationError()) }
                        else { self.callbackCont = cont }
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw GitLabAuthError("GitLab sign-in timed out.")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    func cancel() {
        queue.async {
            if !self.finished {
                self.finished = true
                self.callbackCont?.resume(throwing: CancellationError())
                self.callbackCont = nil
            }
            self.listener.cancel()
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            guard let self else { return }
            let requestLine = data.flatMap { String(data: $0, encoding: .utf8) }?
                .split(separator: "\r\n").first.map(String.init) ?? ""
            let result = self.parse(requestLine)
            let body = """
            <!doctype html><html><head><meta charset="utf-8"><title>Millie</title></head>\
            <body style="font:15px -apple-system,sans-serif;text-align:center;padding:60px;color:#333">\
            <h2>You're signed in to GitLab.</h2><p>You can close this tab and return to Millie.</p>\
            </body></html>
            """
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" +
                "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
            conn.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                conn.cancel()
            })
            self.resolve(result)
        }
    }

    private func parse(_ requestLine: String) -> Result {
        // "GET /oauth/gitlab/callback?code=...&state=... HTTP/1.1"
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return Result(code: nil, state: nil, error: "Bad request") }
        let path = String(parts[1])
        guard let comps = URLComponents(string: "http://127.0.0.1\(path)") else {
            return Result(code: nil, state: nil, error: "Bad request")
        }
        let items = comps.queryItems ?? []
        func v(_ n: String) -> String? { items.first { $0.name == n }?.value }
        return Result(code: v("code"), state: v("state"), error: v("error_description") ?? v("error"))
    }

    private func resolve(_ result: Result) {
        queue.async {
            guard !self.finished else { return }
            self.finished = true
            self.callbackCont?.resume(returning: result)
            self.callbackCont = nil
        }
    }
}
