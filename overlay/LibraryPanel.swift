import SwiftUI
import AppKit

/// Omnibox star that bookmarks (or un-bookmarks) the current page.
struct BookmarkStarButton: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject private var bookmarks = BookmarkStore.shared
    @Environment(\.palette) private var p

    private var saved: Bool { bookmarks.isBookmarked(tab.urlString) }

    var body: some View {
        Button {
            bookmarks.toggle(url: tab.urlString, title: tab.title)
        } label: {
            Icon(name: saved ? "star.fill" : "star", size: 15)
                .foregroundStyle(saved ? p.statusWarningFg.color : p.mutedForeground.color)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(saved ? "Remove bookmark" : "Bookmark this page")
        .disabled(tab.urlString.isEmpty || tab.urlString == "about:blank")
    }
}

/// Toolbar entry point for the Library popover (history + bookmarks).
struct LibraryButton: View {
    @ObservedObject var store: BrowserStore
    @State private var open = false

    var body: some View {
        IconButton(systemName: "book", kind: open ? .primary : .ghost, size: 28) {
            open.toggle()
        }
        .help("History & Bookmarks")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            LibraryPanel(store: store, isOpen: $open)
        }
    }
}

struct LibraryPanel: View {
    @ObservedObject var store: BrowserStore
    @Binding var isOpen: Bool
    @ObservedObject private var history = HistoryStore.shared
    @ObservedObject private var bookmarks = BookmarkStore.shared
    @ObservedObject private var archive = ArchiveStore.shared
    @ObservedObject private var easels = EaselStore.shared
    @ObservedObject private var collections = CollectionsStore.shared
    @Environment(\.palette) private var p

    enum Tab: String, CaseIterable {
        case history = "History", bookmarks = "Bookmarks", archive = "Archive",
             easels = "Easels", collections = "Collections"
    }
    @State private var tab: Tab = .history

    var body: some View {
        VStack(spacing: 0) {
            picker
            Hairline().opacity(0.6)
            content
            Hairline().opacity(0.6)
            footer
        }
        .frame(width: 380)
        .frame(maxHeight: 460)
        .background(p.popover.color)
    }

    private var profileHistory: [HistoryEntry] {
        history.entries(for: store.activeProfileKey)
    }

    private var footer: some View {
        HStack {
            Button(role: .destructive) { confirmClearAll() } label: {
                Label("Clear browsing data…", systemImage: "trash")
                    .font(Typography.ui(Typography.label, weight: .medium))
                    .foregroundStyle(p.destructive.color)
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    private func confirmClearAll() {
        let alert = NSAlert()
        alert.messageText = "Clear browsing data?"
        alert.informativeText =
            "Choose what Millie should remove. Bookmarks are kept."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        let history = clearDataCheckbox("Browsing history", checked: true)
        let cookies = clearDataCheckbox("Cookies and site sessions", checked: true)
        let cache = clearDataCheckbox("Cached files", checked: true)
        let downloads = clearDataCheckbox("Download list", checked: false)
        let stack = NSStackView(views: [history, cookies, cache, downloads])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 0, right: 0)
        alert.accessoryView = stack
        if alert.runModal() == .alertFirstButtonReturn {
            store.clearBrowsingData(history: history.state == .on,
                                    cookies: cookies.state == .on,
                                    cache: cache.state == .on,
                                    downloads: downloads.state == .on)
            isOpen = false
        }
    }

    private func clearDataCheckbox(_ title: String, checked: Bool) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        button.state = checked ? .on : .off
        return button
    }

    private var picker: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Tab.allCases, id: \.self) { t in
                        Button { tab = t } label: {
                            Text(t.rawValue)
                                .font(Typography.ui(Typography.base, weight: .medium))
                                .foregroundStyle(tab == t ? p.primaryForeground.color : p.foreground.color.opacity(0.8))
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(
                                    RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                                        .fill(tab == t ? p.primary.color : .clear)
                                )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }
                }
            }
            Spacer(minLength: 4)
            if tab == .history && !profileHistory.isEmpty {
                Button { history.clear(profileKey: store.activeProfileKey) } label: {
                    Text("Clear")
                        .font(Typography.ui(Typography.label, weight: .medium))
                        .foregroundStyle(p.mutedForeground.color)
                }
                .buttonStyle(.plain)
            }
            if tab == .archive && !archive.tabs.isEmpty {
                Button { archive.clear() } label: {
                    Text("Clear")
                        .font(Typography.ui(Typography.label, weight: .medium))
                        .foregroundStyle(p.mutedForeground.color)
                }
                .buttonStyle(.plain)
            }
        }
        .animation(Motion.state, value: tab)
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .history:
            if profileHistory.isEmpty {
                emptyState("clock", store.activeContext.isPrivate ? "History is not saved in private Spaces" : "No history in this profile yet")
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(profileHistory.prefix(200)) { entry in
                            LibraryRow(title: entry.title, url: entry.url) { open(entry.url) }
                                .contextMenu {
                                    Button("Remove", role: .destructive) { history.remove(entry) }
                                }
                        }
                        if profileHistory.count > 200 {
                            Text("Showing the 200 most recent of \(profileHistory.count) entries")
                                .font(Typography.ui(Typography.small))
                                .foregroundStyle(p.mutedForeground.color)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                    }
                    .padding(8)
                }
            }
        case .bookmarks:
            if bookmarks.bookmarks.isEmpty {
                emptyState("star", "No bookmarks yet")
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(bookmarks.bookmarks) { mark in
                            LibraryRow(title: mark.title, url: mark.url) { open(mark.url) }
                                .contextMenu {
                                    Button("Remove", role: .destructive) { bookmarks.remove(mark) }
                                }
                        }
                    }
                    .padding(8)
                }
            }
        case .easels:
            ScrollView {
                LazyVStack(spacing: 1) {
                    Button {
                        openEasel(easels.newEasel().id)
                    } label: {
                        HStack(spacing: 10) {
                            Icon(name: "plus", size: 15)
                            Text("New Easel")
                                .font(Typography.ui(Typography.base, weight: .medium))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(p.foreground.color)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    ForEach(easels.easels) { easel in
                        EaselRow(easel: easel) { openEasel(easel.id) }
                            .contextMenu {
                                Button("Delete", role: .destructive) { easels.delete(easel.id) }
                            }
                    }
                }
                .padding(8)
            }
        case .collections:
            if !collections.isAvailable {
                emptyState("person.2", "Sign in to Millie sync to create shareable collections")
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        Button {
                            Task {
                                if let id = await collections.create(name: "New Collection") {
                                    openCollection(id)
                                }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Icon(name: "plus", size: 15)
                                Text("New Collection")
                                    .font(Typography.ui(Typography.base, weight: .medium))
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(p.foreground.color)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if collections.collections.isEmpty {
                            Text("No collections yet")
                                .font(Typography.ui(Typography.small))
                                .foregroundStyle(p.mutedForeground.color)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        ForEach(collections.collections) { c in
                            CollectionRow(collection: c, itemCount: collections.items(for: c.id).count) {
                                openCollection(c.id)
                            }
                            .contextMenu {
                                Button(c.is_public ? "Stop sharing" : "Share…") {
                                    Task { await collections.setShared(c.id, !c.is_public) }
                                }
                                if c.is_public {
                                    Button("Copy link") { copyLink(c.id) }
                                }
                                Button("Delete", role: .destructive) {
                                    Task { await collections.delete(c.id) }
                                }
                            }
                        }
                    }
                    .padding(8)
                }
                .task { await collections.load() }
            }
        case .archive:
            if archive.tabs.isEmpty {
                emptyState("archivebox", "No archived tabs")
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(archive.tabs) { archived in
                            LibraryRow(title: archived.title, url: archived.url) {
                                store.restoreArchived(archived)
                                isOpen = false
                            }
                            .contextMenu {
                                Button("Reopen") {
                                    store.restoreArchived(archived)
                                    isOpen = false
                                }
                                Button("Remove", role: .destructive) { archive.remove(archived) }
                            }
                        }
                    }
                    .padding(8)
                }
            }
        }
    }

    private func emptyState(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Icon(name: symbol, size: 28, weight: .light)
                .foregroundStyle(p.mutedForeground.color)
            Text(text)
                .font(Typography.ui(Typography.base))
                .foregroundStyle(p.mutedForeground.color)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private func openEasel(_ id: UUID) {
        store.activeEaselID = id
        isOpen = false
    }

    private func openCollection(_ id: UUID) {
        store.openCollectionEditor(id)
        isOpen = false
    }

    private func copyLink(_ id: UUID) {
        guard let url = collections.shareURL(for: id) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        ToastCenter.shared.show("Share link copied", icon: "link", style: .info)
    }

    private func open(_ url: String) {
        store.navigate(url)
        isOpen = false
    }
}

private struct LibraryRow: View {
    let title: String
    let url: String
    let action: () -> Void

    @Environment(\.palette) private var p
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Favicon(icon: nil, page: url, size: 15)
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
