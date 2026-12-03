import SwiftUI
import AppKit

/// Full-page Shared Collections surface, hosted inside the web card by RootView
/// while `store.collectionsOverlay` is set. Routes to the editor (the user's own
/// collection) or the read-only recipient preview (opened from a share link).
struct CollectionsCanvas: View {
    @ObservedObject var store: BrowserStore
    let overlay: CollectionsOverlay

    var body: some View {
        switch overlay {
        case .editor(let id):
            CollectionEditorView(store: store, collectionID: id)
        case .sharedPreview(let token):
            SharedCollectionPreviewView(store: store, token: token)
        }
    }
}

// MARK: - Editor (own collection)

struct CollectionEditorView: View {
    @ObservedObject var store: BrowserStore
    let collectionID: UUID

    @ObservedObject private var collections = CollectionsStore.shared
    @Environment(\.palette) private var p
    /// Local edit buffer so the title PATCHes on commit (submit/blur), not on
    /// every keystroke.
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool

    private var collection: SharedCollection? { collections.collection(collectionID) }
    private var items: [SharedCollectionItem] { collections.items(for: collectionID) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline().opacity(0.6)
            if let c = collection, c.is_public { shareBar(c) }
            content
        }
        .background(p.card.color)
        .task {
            await collections.load()
            titleDraft = collection?.name ?? ""
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { store.closeCollectionsOverlay() } label: {
                HStack(spacing: 5) {
                    Icon(name: "chevron.left", size: 13, weight: .semibold)
                    Text("Back")
                        .font(Typography.ui(Typography.base, weight: .medium))
                }
                .foregroundStyle(p.foreground.color.opacity(0.8))
            }
            .buttonStyle(.plain)

            TextField("Untitled Collection", text: $titleDraft)
                .textFieldStyle(.plain)
                .font(Typography.ui(Typography.base, weight: .semibold))
                .foregroundStyle(p.foreground.color)
                .frame(maxWidth: 260)
                .focused($titleFocused)
                .onSubmit { commitTitle() }
                .onChange(of: titleFocused) { _, focused in if !focused { commitTitle() } }

            Spacer()

            IconButton(systemName: "plus", kind: .ghost, size: 28,
                       help: "Add the current tab") { addCurrentTab() }

            if let c = collection {
                Button { Task { await collections.setShared(collectionID, !c.is_public) } } label: {
                    HStack(spacing: 5) {
                        Icon(name: c.is_public ? "person.2.fill" : "person.2", size: 13, weight: .semibold)
                        Text(c.is_public ? "Shared" : "Share")
                            .font(Typography.ui(Typography.base, weight: .medium))
                    }
                    .foregroundStyle(c.is_public ? p.primaryForeground.color : p.foreground.color)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                            .fill(c.is_public ? p.primary.color : Color.clear)
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                                    .strokeBorder(p.border.color.opacity(c.is_public ? 0 : 0.7), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(c.is_public ? "Stop sharing this collection" : "Make this collection public and get a link")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
    }

    private func shareBar(_ c: SharedCollection) -> some View {
        let url = collections.shareURL(for: collectionID)
        return HStack(spacing: 10) {
            Icon(name: "link", size: 13)
                .foregroundStyle(p.mutedForeground.color)
            Text(url?.absoluteString ?? "")
                .font(Typography.ui(Typography.small))
                .foregroundStyle(p.foreground.color)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Button {
                if let url {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    ToastCenter.shared.show("Share link copied", icon: "link", style: .info)
                }
            } label: {
                Text("Copy link")
                    .font(Typography.ui(Typography.label, weight: .medium))
                    .foregroundStyle(p.primary.color)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(p.primary.color.opacity(0.06))
    }

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            emptyState("square.stack.3d.up", "No links yet. Add the current tab to start building this collection.")
        } else {
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(items) { item in
                        CollectionLinkRow(title: item.title, url: item.url, faviconURL: item.favicon_url) {
                            open(item.url)
                        }
                        .contextMenu {
                            Button("Open") { open(item.url) }
                            Button("Remove", role: .destructive) {
                                Task { await collections.removeItem(item) }
                            }
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    private func commitTitle() {
        let name = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != collection?.name else {
            titleDraft = collection?.name ?? ""
            return
        }
        Task { await collections.rename(collectionID, to: name) }
    }

    private func addCurrentTab() {
        guard let tab = store.selectedTab else { return }
        let url = tab.urlString
        guard let scheme = URLComponents(string: url)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            ToastCenter.shared.show("Only web pages can be added", icon: "exclamationmark.triangle", style: .info)
            return
        }
        Task { await collections.addItem(to: collectionID, url: url, title: tab.title, faviconURL: tab.faviconURL) }
    }

    private func open(_ url: String) {
        store.newTab(url: url, select: true)
        store.closeCollectionsOverlay()
    }

    private func emptyState(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Icon(name: symbol, size: 28, weight: .light)
                .foregroundStyle(p.mutedForeground.color)
            Text(text)
                .font(Typography.ui(Typography.base))
                .foregroundStyle(p.mutedForeground.color)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(44)
    }
}

// MARK: - Recipient preview (read-only, Millie-only for v1)

struct SharedCollectionPreviewView: View {
    @ObservedObject var store: BrowserStore
    let token: String

    @ObservedObject private var collections = CollectionsStore.shared
    @Environment(\.palette) private var p

    private enum LoadState: Equatable {
        case loading
        case loaded(SharedCollectionPreview)
        case notFound
    }
    @State private var state: LoadState = .loading
    @State private var importing = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline().opacity(0.6)
            content
        }
        .background(p.card.color)
        .task(id: token) { await fetch() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { store.closeCollectionsOverlay() } label: {
                HStack(spacing: 5) {
                    Icon(name: "chevron.left", size: 13, weight: .semibold)
                    Text("Back")
                        .font(Typography.ui(Typography.base, weight: .medium))
                }
                .foregroundStyle(p.foreground.color.opacity(0.8))
            }
            .buttonStyle(.plain)

            if case .loaded(let preview) = state {
                VStack(alignment: .leading, spacing: 0) {
                    Text(preview.name.isEmpty ? "Shared collection" : preview.name)
                        .font(Typography.ui(Typography.base, weight: .semibold))
                        .foregroundStyle(p.foreground.color)
                        .lineLimit(1)
                    Text("Shared with you · read-only")
                        .font(Typography.ui(Typography.small))
                        .foregroundStyle(p.mutedForeground.color)
                }
            }

            Spacer()

            if case .loaded(let preview) = state, collections.isAvailable {
                Button { importShared(preview) } label: {
                    HStack(spacing: 5) {
                        Icon(name: "square.and.arrow.down", size: 13, weight: .semibold)
                        Text(importing ? "Importing…" : "Import to my collections")
                            .font(Typography.ui(Typography.base, weight: .medium))
                    }
                    .foregroundStyle(p.primaryForeground.color)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: Radius.md, style: .continuous).fill(p.primary.color))
                }
                .buttonStyle(.plain)
                .disabled(importing)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            centered { ProgressView().controlSize(.small) }
        case .notFound:
            centered {
                VStack(spacing: 8) {
                    Icon(name: "link.badge.plus", size: 28, weight: .light)
                        .foregroundStyle(p.mutedForeground.color)
                    Text("This shared collection isn't available. The link may be private or removed.")
                        .font(Typography.ui(Typography.base))
                        .foregroundStyle(p.mutedForeground.color)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                }
            }
        case .loaded(let preview):
            if preview.items.isEmpty {
                centered {
                    Text("This collection has no links.")
                        .font(Typography.ui(Typography.base))
                        .foregroundStyle(p.mutedForeground.color)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(preview.items.enumerated()), id: \.offset) { _, item in
                            CollectionLinkRow(title: item.title, url: item.url, faviconURL: item.faviconURL) {
                                open(item.url)
                            }
                        }
                    }
                    .padding(8)
                }
            }
        }
    }

    private func centered<V: View>(@ViewBuilder _ inner: () -> V) -> some View {
        inner().frame(maxWidth: .infinity, maxHeight: .infinity).padding(44)
    }

    private func fetch() async {
        state = .loading
        if let preview = await collections.fetchShared(token: token) {
            state = .loaded(preview)
        } else {
            state = .notFound
        }
    }

    private func importShared(_ preview: SharedCollectionPreview) {
        importing = true
        Task {
            let id = await collections.importShared(preview)
            importing = false
            if let id {
                ToastCenter.shared.show("Added to your collections", icon: "square.and.arrow.down", style: .info)
                store.openCollectionEditor(id)
            } else {
                ToastCenter.shared.show("Couldn't import", icon: "exclamationmark.triangle", style: .info)
            }
        }
    }

    private func open(_ url: String) {
        store.newTab(url: url, select: true)
        store.closeCollectionsOverlay()
    }
}

// MARK: - Rows

/// A link row shared by the editor, the recipient preview and the Library tab.
struct CollectionLinkRow: View {
    let title: String
    let url: String
    let faviconURL: String?
    let action: () -> Void

    @Environment(\.palette) private var p
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Favicon(icon: faviconURL, page: url, size: 15)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title.isEmpty ? url : title)
                        .font(Typography.ui(Typography.base))
                        .foregroundStyle(p.foreground.color)
                        .lineLimit(1)
                    Text(prettyURL)
                        .font(Typography.ui(Typography.small))
                        .foregroundStyle(p.mutedForeground.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                    .fill(hovering ? TabSurface.hoverFill(scheme) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.state, value: hovering)
    }

    private var prettyURL: String {
        guard let u = URL(string: url) else { return url }
        return (u.host ?? "") + u.path
    }
}

/// Library-popover row for a collection: name, item count, shared state.
struct CollectionRow: View {
    let collection: SharedCollection
    let itemCount: Int
    let action: () -> Void

    @Environment(\.palette) private var p
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Icon(name: collection.is_public ? "person.2.fill" : "square.stack.3d.up", size: 15)
                    .foregroundStyle(collection.is_public ? p.primary.color : p.mutedForeground.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(collection.name.isEmpty ? "Untitled Collection" : collection.name)
                        .font(Typography.ui(Typography.base))
                        .foregroundStyle(p.foreground.color)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(Typography.ui(Typography.small))
                        .foregroundStyle(p.mutedForeground.color)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                    .fill(hovering ? TabSurface.hoverFill(scheme) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.state, value: hovering)
    }

    private var subtitle: String {
        let n = "\(itemCount) link\(itemCount == 1 ? "" : "s")"
        return collection.is_public ? "\(n) · Shared" : n
    }
}
