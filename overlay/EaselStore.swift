import SwiftUI

/// One thing on an Easel canvas.
struct EaselItem: Codable, Identifiable {
    enum Kind: String, Codable { case text, image, capture }

    var id = UUID()
    var kind: Kind
    var text: String?
    /// PNG/JPEG bytes for `.image` and `.capture` items (base64 in the JSON).
    var imageData: Data?
    /// Top-left corner in canvas coordinates.
    var position: CGPoint
    var size: CGSize
    var z: Int
}

/// An infinite canvas of items, one per Easel.
struct Easel: Codable, Identifiable {
    var id = UUID()
    var title: String
    var items: [EaselItem] = []
    var createdAt: Date
    var updatedAt: Date
}

/// Persistent Easels, stored as JSON in Application Support. Newest first.
/// Undo history is per Easel and in-memory only.
final class EaselStore: ObservableObject {
    static let shared = EaselStore()

    @Published private(set) var easels: [Easel] = []

    private let fileURL: URL
    private var saveScheduled = false
    private var undoStacks: [UUID: [[EaselItem]]] = [:]
    private let maxUndo = 50

    init() {
        let fm = FileManager.default
        let dir = BrowserSettings.dataDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("easels.json")
        load()
    }

    func easel(_ id: UUID) -> Easel? {
        easels.first { $0.id == id }
    }

    // MARK: Easels

    @discardableResult
    func newEasel(title: String? = nil) -> Easel {
        let now = Date()
        let easel = Easel(title: title ?? "Easel \(easels.count + 1)",
                          createdAt: now, updatedAt: now)
        easels.insert(easel, at: 0)
        scheduleSave()
        return easel
    }

    func delete(_ id: UUID) {
        easels.removeAll { $0.id == id }
        undoStacks[id] = nil
        scheduleSave()
    }

    func rename(_ id: UUID, to title: String) {
        mutate(id) { $0.title = title }
    }

    // MARK: Items

    /// Snapshot the items so the next change(s) can be undone as one step.
    func checkpoint(_ id: UUID) {
        guard let easel = easel(id) else { return }
        var stack = undoStacks[id] ?? []
        stack.append(easel.items)
        if stack.count > maxUndo { stack.removeFirst(stack.count - maxUndo) }
        undoStacks[id] = stack
    }

    func canUndo(_ id: UUID) -> Bool {
        !(undoStacks[id] ?? []).isEmpty
    }

    func undo(_ id: UUID) {
        guard var stack = undoStacks[id], let last = stack.popLast() else { return }
        undoStacks[id] = stack
        mutate(id) { $0.items = last }
    }

    /// Add an item on top of the stack. Records an undo step.
    @discardableResult
    func addItem(_ easelID: UUID, kind: EaselItem.Kind, text: String? = nil,
                 imageData: Data? = nil, position: CGPoint, size: CGSize) -> UUID? {
        guard let easel = easel(easelID) else { return nil }
        checkpoint(easelID)
        let item = EaselItem(kind: kind, text: text, imageData: imageData,
                             position: position, size: size,
                             z: (easel.items.map(\.z).max() ?? 0) + 1)
        mutate(easelID) { $0.items.append(item) }
        return item.id
    }

    /// Replace an item (move / resize / edit text). Callers that want the
    /// change undoable call `checkpoint` once before a drag or edit session.
    func updateItem(_ easelID: UUID, _ item: EaselItem) {
        mutate(easelID) { easel in
            guard let idx = easel.items.firstIndex(where: { $0.id == item.id }) else { return }
            easel.items[idx] = item
        }
    }

    /// Bring an item to the front (no undo step).
    func raise(_ easelID: UUID, itemID: UUID) {
        mutate(easelID) { easel in
            let top = (easel.items.map(\.z).max() ?? 0)
            guard let idx = easel.items.firstIndex(where: { $0.id == itemID }),
                  easel.items[idx].z < top else { return }
            easel.items[idx].z = top + 1
        }
    }

    func removeItem(_ easelID: UUID, itemID: UUID) {
        checkpoint(easelID)
        mutate(easelID) { $0.items.removeAll { $0.id == itemID } }
    }

    private func mutate(_ id: UUID, _ change: (inout Easel) -> Void) {
        guard let idx = easels.firstIndex(where: { $0.id == id }) else { return }
        change(&easels[idx])
        easels[idx].updatedAt = Date()
        scheduleSave()
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Easel].self, from: data)
        else { return }
        easels = decoded
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.saveScheduled = false
            self?.save()
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(easels) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
