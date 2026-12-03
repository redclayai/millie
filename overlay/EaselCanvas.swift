import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Full-page Easel: a pannable, zoomable canvas of text notes and images.
/// Hosted inside the web card by RootView while `store.activeEaselID` is set.
struct EaselCanvas: View {
    @ObservedObject var store: BrowserStore
    let easelID: UUID

    @ObservedObject private var easels = EaselStore.shared
    @Environment(\.palette) private var p

    @State private var offset: CGSize = .zero
    @State private var panStart: CGSize?
    @State private var scale: CGFloat = 1
    @State private var zoomStart: CGFloat?
    @State private var viewSize: CGSize = CGSize(width: 800, height: 600)
    @State private var isDropTarget = false

    private static let spaceName = "easelCanvas"

    private var easel: Easel? { easels.easel(easelID) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline().opacity(0.6)
            canvas
        }
        .background(p.card.color)
        // ⌘Z → undo the last canvas change.
        .background(
            Button("Undo") { easels.undo(easelID) }
                .keyboardShortcut("z", modifiers: .command)
                .opacity(0)
                .allowsHitTesting(false)
        )
        // ⌘V → paste an image from the clipboard (e.g. a screenshot) onto the
        // canvas. If the clipboard has no image, forward the paste so text
        // still pastes into a focused note.
        .background(
            Button("Paste") { pasteFromKeyboard() }
                .keyboardShortcut("v", modifiers: .command)
                .opacity(0)
                .allowsHitTesting(false)
        )
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Button { store.activeEaselID = nil } label: {
                HStack(spacing: 5) {
                    Icon(name: "chevron.left", size: 13, weight: .semibold)
                    Text("Back")
                        .font(Typography.ui(Typography.base, weight: .medium))
                }
                .foregroundStyle(p.foreground.color.opacity(0.8))
            }
            .buttonStyle(.plain)

            TextField("Untitled Easel", text: Binding(
                get: { easel?.title ?? "" },
                set: { easels.rename(easelID, to: $0) }))
                .textFieldStyle(.plain)
                .font(Typography.ui(Typography.base, weight: .semibold))
                .foregroundStyle(p.foreground.color)
                .frame(maxWidth: 260)

            Spacer()

            IconButton(systemName: "textformat", kind: .ghost, size: 28,
                       help: "Add text note") { addText(at: viewCenter) }
            IconButton(systemName: "photo", kind: .ghost, size: 28,
                       help: "Add image…") { chooseImage() }
            IconButton(systemName: "doc.on.clipboard", kind: .ghost, size: 28,
                       help: "Paste image (e.g. a Millie screenshot)") { pasteImage() }
            IconButton(systemName: "arrow.uturn.backward", kind: .ghost, size: 28,
                       disabled: !easels.canUndo(easelID),
                       help: "Undo (⌘Z)") { easels.undo(easelID) }
            IconButton(systemName: "arrow.up.left.and.down.right.magnifyingglass",
                       kind: .ghost, size: 28,
                       help: "Reset view") {
                withAnimation(Motion.state) { offset = .zero; scale = 1 }
            }
            Text("\(Int((scale * 100).rounded()))%")
                .font(Typography.ui(Typography.small))
                .foregroundStyle(p.mutedForeground.color)
                .frame(width: 38, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    // MARK: Canvas

    private var canvas: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                // Background: pan with drag, double-click to add a note.
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(panGesture)
                    .simultaneousGesture(
                        SpatialTapGesture(count: 2).onEnded { value in
                            addText(at: value.location)
                        })

                ZStack(alignment: .topLeading) {
                    ForEach((easel?.items ?? []).sorted { $0.z < $1.z }) { item in
                        EaselItemView(easelID: easelID, item: item, scale: scale,
                                      spaceName: Self.spaceName)
                    }
                }
                .scaleEffect(scale, anchor: .topLeading)
                .offset(offset)
            }
            .coordinateSpace(name: Self.spaceName)
            .clipped()
            .overlay {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: Radius.lg, style: .continuous)
                        .strokeBorder(p.accent.color, lineWidth: 2)
                        .padding(2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.image, .fileURL, .url], isTargeted: $isDropTarget) { providers, location in
                handleDrop(providers, at: location)
            }
            .simultaneousGesture(zoomGesture)
            .onAppear { viewSize = geo.size }
            .onChange(of: geo.size) { _, new in viewSize = new }
        }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if panStart == nil { panStart = offset }
                let start = panStart ?? .zero
                offset = CGSize(width: start.width + value.translation.width,
                                height: start.height + value.translation.height)
            }
            .onEnded { _ in panStart = nil }
    }

    private var zoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if zoomStart == nil { zoomStart = scale }
                scale = min(max((zoomStart ?? 1) * value.magnification, 0.2), 4)
            }
            .onEnded { _ in zoomStart = nil }
    }

    // MARK: Adding items

    /// Center of the visible canvas, in screen coordinates.
    private var viewCenter: CGPoint {
        CGPoint(x: viewSize.width / 2 - 100, y: viewSize.height / 2 - 60)
    }

    /// Screen point → canvas point.
    private func canvasPoint(_ screen: CGPoint) -> CGPoint {
        CGPoint(x: (screen.x - offset.width) / scale,
                y: (screen.y - offset.height) / scale)
    }

    private func addText(at screen: CGPoint) {
        easels.addItem(easelID, kind: .text, text: "",
                       position: canvasPoint(screen),
                       size: CGSize(width: 220, height: 120))
    }

    private func addImage(_ image: NSImage, at screen: CGPoint? = nil,
                          kind: EaselItem.Kind = .image) {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:])
        else { return }
        let natural = image.size
        guard natural.width > 0, natural.height > 0 else { return }
        let width = min(natural.width, 320)
        let height = width * natural.height / natural.width
        // Drop/paste point is the card's top-left; nudge so the image lands
        // roughly centered under the cursor.
        let anchor = screen.map { CGPoint(x: $0.x - width / 2, y: $0.y - height / 2) }
        easels.addItem(easelID, kind: kind, imageData: png,
                       position: canvasPoint(anchor ?? viewCenter),
                       size: CGSize(width: width, height: height + EaselItemView.headerHeight))
    }

    /// Accept images dropped from Finder (file URL), from a web page (image
    /// data), or an http(s) image URL (downloaded). Drops land at the cursor.
    private func handleDrop(_ providers: [NSItemProvider], at screen: CGPoint) -> Bool {
        // 1) A file on disk (Finder / desktop).
        for provider in providers
        where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      let image = NSImage(contentsOf: url) else { return }
                DispatchQueue.main.async { addImage(image, at: screen) }
            }
            return true
        }
        // 2) Raw image data dragged out of a web page or another app.
        for provider in providers where provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
                guard let image = object as? NSImage, image.isValid else { return }
                DispatchQueue.main.async { addImage(image, at: screen) }
            }
            return true
        }
        // 3) A bare http(s) image URL — fetch it (anonymous, UA "Millie").
        for provider in providers
        where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else { return }
                var request = URLRequest(url: url)
                request.setValue("Millie", forHTTPHeaderField: "User-Agent")
                URLSession.shared.dataTask(with: request) { data, _, _ in
                    guard let data, let image = NSImage(data: data), image.isValid
                    else { return }
                    DispatchQueue.main.async { addImage(image, at: screen) }
                }.resume()
            }
            return true
        }
        return false
    }

    private func pasteImage() {
        guard let image = NSImage(pasteboard: NSPasteboard.general) else {
            ToastCenter.shared.show("No image on the clipboard", icon: "photo", style: .info)
            return
        }
        addImage(image)
    }

    /// ⌘V handler. An image on the clipboard lands on the canvas; otherwise the
    /// paste is forwarded to the responder chain so text pastes into a focused
    /// note instead of being swallowed by this shortcut.
    private func pasteFromKeyboard() {
        if NSImage(pasteboard: NSPasteboard.general) != nil {
            pasteImage()
        } else {
            NSApp.sendAction(Selector(("paste:")), to: nil, from: nil)
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let image = NSImage(contentsOf: url) else { return }
        addImage(image)
    }
}

/// One draggable, resizable card on the canvas.
private struct EaselItemView: View {
    static let headerHeight: CGFloat = 22

    let easelID: UUID
    let item: EaselItem
    let scale: CGFloat
    let spaceName: String

    @Environment(\.palette) private var p
    @State private var dragStart: CGPoint?
    @State private var resizeStart: CGSize?
    @FocusState private var focused: Bool

    private var easels: EaselStore { EaselStore.shared }

    var body: some View {
        VStack(spacing: 0) {
            handle
            content
        }
        .frame(width: item.size.width, height: item.size.height)
        .background(
            RoundedRectangle(cornerRadius: Radius.lg, style: .continuous)
                .fill(p.popover.color)
        )
        .clipShape(RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg, style: .continuous)
                .strokeBorder(p.border.color, lineWidth: 1)
        )
        .overlay(alignment: .bottomTrailing) { resizeGrip }
        .offset(x: item.position.x, y: item.position.y)
    }

    private var handle: some View {
        ZStack {
            Rectangle()
                .fill(p.accent.color.opacity(0.5))
                .contentShape(Rectangle())
                .gesture(moveGesture)
            HStack {
                Spacer()
                Button {
                    easels.removeItem(easelID, itemID: item.id)
                } label: {
                    Icon(name: "xmark", size: 9, weight: .bold)
                        .foregroundStyle(p.mutedForeground.color)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Delete")
            }
            .padding(.horizontal, 2)
        }
        .frame(height: Self.headerHeight)
    }

    @ViewBuilder
    private var content: some View {
        switch item.kind {
        case .text:
            TextEditor(text: Binding(
                get: { item.text ?? "" },
                set: { newValue in
                    var updated = item
                    updated.text = newValue
                    easels.updateItem(easelID, updated)
                }))
                .focused($focused)
                .font(Typography.ui(Typography.base))
                .foregroundStyle(p.foreground.color)
                .scrollContentBackground(.hidden)
                .padding(6)
                .onChange(of: focused) { _, isFocused in
                    // One undo step per editing session.
                    if isFocused { easels.checkpoint(easelID) }
                }
        case .image, .capture:
            if let data = item.imageData, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
        }
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(spaceName))
            .onChanged { value in
                if dragStart == nil {
                    dragStart = item.position
                    easels.checkpoint(easelID)
                    easels.raise(easelID, itemID: item.id)
                }
                let start = dragStart ?? item.position
                var updated = item
                updated.position = CGPoint(x: start.x + value.translation.width / scale,
                                           y: start.y + value.translation.height / scale)
                easels.updateItem(easelID, updated)
            }
            .onEnded { _ in dragStart = nil }
    }

    private var resizeGrip: some View {
        Icon(name: "arrow.up.left.and.arrow.down.right", size: 9, weight: .bold)
            .foregroundStyle(p.mutedForeground.color)
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(spaceName))
                    .onChanged { value in
                        if resizeStart == nil {
                            resizeStart = item.size
                            easels.checkpoint(easelID)
                        }
                        let start = resizeStart ?? item.size
                        var updated = item
                        updated.size = CGSize(
                            width: max(100, start.width + value.translation.width / scale),
                            height: max(60, start.height + value.translation.height / scale))
                        easels.updateItem(easelID, updated)
                    }
                    .onEnded { _ in resizeStart = nil }
            )
    }
}

/// A row in the Library's Easels tab.
struct EaselRow: View {
    let easel: Easel
    let action: () -> Void

    @Environment(\.palette) private var p
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Icon(name: "square.on.square", size: 15)
                    .foregroundStyle(p.mutedForeground.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(easel.title.isEmpty ? "Untitled Easel" : easel.title)
                        .font(Typography.ui(Typography.base))
                        .foregroundStyle(p.foreground.color)
                        .lineLimit(1)
                    Text("\(easel.items.count) item\(easel.items.count == 1 ? "" : "s")")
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
}
