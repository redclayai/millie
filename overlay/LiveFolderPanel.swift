import SwiftUI

/// "New live folder" overlay (Arc parity): a centered card to name a folder and
/// point it at a source (RSS / Atom feed, or a GitHub repo's PRs / issues). On
/// create, `BrowserStore.addLiveFolder` makes the folder and kicks off a fetch.
struct LiveFolderPanelOverlay: View {
    @ObservedObject var store: BrowserStore

    var body: some View {
        ZStack {
            if store.liveFolderPanelVisible {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .onTapGesture { store.dismissLiveFolderPanel() }
                    .transition(.opacity)

                LiveFolderCard(store: store)
                    .transition(.scale(scale: 0.97).combined(with: .opacity))
            }
        }
        .animation(Motion.reveal, value: store.liveFolderPanelVisible)
    }
}

private struct LiveFolderCard: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.palette) private var p
    @Environment(\.colorScheme) private var scheme

    @State private var name = ""
    @State private var kind: LiveFolderSource.Kind = .rss
    @State private var target = ""
    @State private var token = ""
    @State private var account = ""
    @State private var showSelfHostedToken = false
    @ObservedObject private var gitlab = GitLabAuth.shared
    @FocusState private var targetFocused: Bool

    private var trimmedTarget: String {
        target.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedAccount: String { account.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool {
        guard !trimmedTarget.isEmpty else { return false }
        switch kind {
        case .gitlabMRs:
            // Either signed in with GitLab (gitlab.com) or a self-hosted token.
            return gitlab.isConnected || !trimmedToken.isEmpty
        case .jiraIssues:
            return !trimmedToken.isEmpty && !trimmedAccount.isEmpty
        default:
            return true
        }
    }
    private var targetLabel: String {
        switch kind {
        case .rss: return "Feed URL"
        case .githubPRs, .githubIssues: return "Repository"
        case .gitlabMRs: return "Project"
        case .jiraIssues: return "Site | JQL"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Hairline().opacity(0.5)
            content
        }
        .frame(width: 520)
        .background(
            RoundedRectangle(cornerRadius: Radius.popover, style: .continuous)
                .fill(p.popover.color))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.popover, style: .continuous)
                .strokeBorder(p.border.color.opacity(Stroke.border), lineWidth: 1))
        .elevation(.overlay, scheme)
        .onAppear { targetFocused = true }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Icon(name: "dot.radiowaves.up.forward", size: 18)
                .foregroundStyle(p.primary.color)
            Text("New live folder")
                .font(Typography.ui(Typography.title, weight: .semibold))
                .foregroundStyle(p.popoverForeground.color)
            Spacer()
            Button { store.dismissLiveFolderPanel() } label: {
                Icon(name: "xmark", size: 12, weight: .semibold)
                    .foregroundStyle(p.mutedForeground.color)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, 18)
        .frame(height: 56)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("A live folder keeps its links in sync with an outside source — an RSS feed, a GitHub repo's open pull requests or issues, GitLab merge requests (log in with GitLab), or Jira issues (needs an API token).")
                .font(Typography.ui(Typography.label))
                .foregroundStyle(p.mutedForeground.color)
                .fixedSize(horizontal: false, vertical: true)

            field("Source") {
                Menu {
                    ForEach(LiveFolderSource.Kind.allCases) { k in
                        Button { kind = k } label: {
                            Label(k.label, systemImage: k.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Icon(name: kind.symbol, size: 13)
                        Text(kind.label).font(Typography.ui(Typography.base))
                        Icon(name: "chevron.up.chevron.down", size: 10)
                            .foregroundStyle(p.mutedForeground.color)
                    }
                    .foregroundStyle(p.foreground.color)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            field(targetLabel) {
                textField(kind.placeholder, text: $target)
                    .focused($targetFocused)
                    .onSubmit(add)
            }

            if kind.needsAccount {
                field("Email") {
                    textField("you@example.com", text: $account)
                        .onSubmit(add)
                }
            }

            if kind == .gitlabMRs {
                field("GitLab") { gitlabAuthControl }
                if showSelfHostedToken {
                    field("Access token") {
                        secureField("Self-hosted access token", text: $token)
                            .onSubmit(add)
                    }
                }
            } else if kind == .jiraIssues {
                field("API token") {
                    secureField("Jira API token", text: $token)
                        .onSubmit(add)
                }
            }

            field("Name") {
                textField("Optional — defaults to the source", text: $name)
                    .onSubmit(add)
            }

            HStack {
                Spacer()
                Button("Cancel") { store.dismissLiveFolderPanel() }
                    .buttonStyle(.plain)
                    .font(Typography.ui(Typography.base))
                    .foregroundStyle(p.mutedForeground.color)
                Button(action: add) {
                    Text("Add folder")
                        .font(Typography.ui(Typography.base, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: Radius.md)
                            .fill(p.primary.color.opacity(canAdd ? 1 : 0.4)))
                }
                .buttonStyle(.plain)
                .disabled(!canAdd)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(18)
    }

    private func add() {
        guard canAdd else { return }
        // Credentials are kept only for kinds that need them; RSS/GitHub stay anonymous.
        let source = LiveFolderSource(kind: kind, target: trimmedTarget,
                                      token: trimmedToken.isEmpty ? nil : trimmedToken,
                                      account: kind.needsAccount ? trimmedAccount : nil)
        let folderName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = folderName.isEmpty ? defaultName(for: source) : folderName
        store.addLiveFolder(name: finalName, source: source)
        store.dismissLiveFolderPanel()
    }

    private func defaultName(for source: LiveFolderSource) -> String {
        switch source.kind {
        case .rss:
            return URLComponents(string: trimmedTarget)?.host?
                .replacingOccurrences(of: "www.", with: "") ?? "Feed"
        case .githubPRs:
            return "\(repoName(trimmedTarget)) · PRs"
        case .githubIssues:
            return "\(repoName(trimmedTarget)) · Issues"
        case .gitlabMRs:
            return "\(repoName(trimmedTarget)) · MRs"
        case .jiraIssues:
            let site = trimmedTarget.split(separator: "|").first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            return site.isEmpty ? "Jira" : "\(site.replacingOccurrences(of: "https://", with: "")) · Jira"
        }
    }

    private func repoName(_ slug: String) -> String {
        slug.replacingOccurrences(of: "https://github.com/", with: "")
            .split(separator: "/").last.map(String.init) ?? slug
    }

    // MARK: GitLab login control

    @ViewBuilder private var gitlabAuthControl: some View {
        if gitlab.isConnected {
            HStack(spacing: 8) {
                Icon(name: "checkmark.circle.fill", size: 13)
                    .foregroundStyle(.green)
                Text("Connected as @\(gitlab.connectedUsername ?? "")")
                    .font(Typography.ui(Typography.base))
                    .foregroundStyle(p.foreground.color)
                Button("Log out") { gitlab.logOut() }
                    .buttonStyle(.plain)
                    .font(Typography.ui(Typography.label))
                    .foregroundStyle(p.mutedForeground.color)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button(action: { gitlab.logIn() }) {
                    HStack(spacing: 6) {
                        if gitlab.isAuthorizing {
                            ProgressView().controlSize(.small)
                        } else {
                            Icon(name: "arrow.trianglehead.merge", size: 12)
                        }
                        Text(gitlab.isAuthorizing ? "Waiting for GitLab…" : "Log in with GitLab")
                            .font(Typography.ui(Typography.base, weight: .medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: Radius.md)
                        .fill(Color(red: 0.89, green: 0.33, blue: 0.13)))
                }
                .buttonStyle(.plain)
                .disabled(gitlab.isAuthorizing || !gitlab.isConfigured)

                if let err = gitlab.lastError {
                    Text(err)
                        .font(Typography.ui(Typography.label))
                        .foregroundStyle(.red)
                } else if !gitlab.isConfigured {
                    Text("GitLab login isn't set up in this build.")
                        .font(Typography.ui(Typography.label))
                        .foregroundStyle(p.mutedForeground.color)
                }

                Button(showSelfHostedToken ? "Hide access token" : "Self-hosted GitLab? Use a token") {
                    showSelfHostedToken.toggle()
                }
                .buttonStyle(.plain)
                .font(Typography.ui(Typography.label))
                .foregroundStyle(p.mutedForeground.color)
            }
        }
    }

    // MARK: Small styled primitives (SettingsView's are file-private)

    @ViewBuilder private func field<C: View>(_ label: String,
                                             @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(Typography.ui(Typography.base))
                .foregroundStyle(p.mutedForeground.color)
                .frame(width: 96, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    private func secureField(_ placeholder: String, text: Binding<String>) -> some View {
        SecureField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(Typography.ui(Typography.base))
            .foregroundStyle(p.foreground.color)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: Radius.md).fill(p.input.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.md)
                .strokeBorder(p.border.color.opacity(Stroke.border), lineWidth: 1))
            .frame(maxWidth: 320)
    }

    private func textField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(Typography.ui(Typography.base))
            .foregroundStyle(p.foreground.color)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: Radius.md).fill(p.input.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.md)
                .strokeBorder(p.border.color.opacity(Stroke.border), lineWidth: 1))
            .frame(maxWidth: 320)
    }
}
