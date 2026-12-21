import Foundation

public struct FolderScrollPosition: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    /// View mode when recorded, so a folder whose mode changed doesn't inherit another layout's pixel offset.
    /// Nil for positions migrated from older sessions that only stored a vertical offset.
    public var mode: FolderViewMode?
    public init(x: Double = 0, y: Double = 0, mode: FolderViewMode? = nil) {
        self.x = x; self.y = y; self.mode = mode
    }
    public static let zero = FolderScrollPosition(x: 0, y: 0, mode: nil)
}

public struct FolderScrollMemory: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let folder: String
        public var position: FolderScrollPosition
        public init(folder: String, position: FolderScrollPosition) {
            self.folder = folder; self.position = position
        }
    }
    public static let defaultLimit = 200
    public private(set) var entries: [Entry]
    public init(entries: [Entry] = []) { self.entries = entries }
    public func position(for folder: URL) -> FolderScrollPosition? {
        let key = folder.folderPreferenceKey
        return entries.last { $0.folder == key }?.position
    }
    public mutating func set(_ position: FolderScrollPosition, for folder: URL, limit: Int = defaultLimit) {
        let key = folder.folderPreferenceKey
        entries.removeAll { $0.folder == key }
        entries.append(Entry(folder: key, position: position))
        if limit > 0, entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
    }
}

public struct BrowserTab: Codable {
    public let id: UUID
    public var url: URL
    public var history: NavigationHistory
    /// What the tab showed when it was last left, so reopening looks the same. Older sessions lack these.
    public var selection: [URL]?
    public var scrollOffset: Double?
    public var scrollPosition: FolderScrollPosition?
    public var folderScrolls: FolderScrollMemory?
    public var effectiveScrollPosition: FolderScrollPosition? {
        scrollPosition ?? scrollOffset.map { FolderScrollPosition(x: 0, y: $0) }
    }
    public mutating func rememberScroll(_ position: FolderScrollPosition, for folder: URL) {
        var memory = folderScrolls ?? FolderScrollMemory()
        memory.set(position, for: folder)
        folderScrolls = memory
    }
    public func rememberedScroll(for folder: URL) -> FolderScrollPosition? {
        folderScrolls?.position(for: folder)
    }
    public init(url: URL) {
        id = UUID(); self.url = url; history = NavigationHistory(); history.visit(url)
    }
}

public struct BrowserTabs: Codable {
    public private(set) var items: [BrowserTab]
    public private(set) var activeID: UUID
    public init(url: URL) {
        let tab = BrowserTab(url: url); items = [tab]; activeID = tab.id
    }
    public init(tab: BrowserTab) { items = [tab]; activeID = tab.id }
    public mutating func insert(_ tab: BrowserTab, before otherID: UUID? = nil) {
        if items.contains(where: { $0.id == tab.id }) { move(tab.id, before: otherID); return }
        let index = otherID.flatMap { id in items.firstIndex { $0.id == id } } ?? items.count
        items.insert(tab, at: index); activeID = tab.id
    }
    public mutating func move(_ id: UUID, before otherID: UUID?) {
        guard id != otherID, let index = items.firstIndex(where: { $0.id == id }) else { return }
        let tab = items.remove(at: index)
        let destination = otherID.flatMap { id in items.firstIndex { $0.id == id } } ?? items.count
        items.insert(tab, at: destination)
    }
    public var activeIndex: Int { items.firstIndex { $0.id == activeID } ?? 0 }
    public var current: BrowserTab {
        get { items[activeIndex] }
        set { items[activeIndex] = newValue }
    }
    public mutating func open(_ url: URL) {
        let tab = BrowserTab(url: url); items.append(tab); activeID = tab.id
    }
    public mutating func select(_ id: UUID) {
        if items.contains(where: { $0.id == id }) { activeID = id }
    }
    @discardableResult public mutating func close(_ id: UUID) -> Bool {
        guard items.count > 1, let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: index)
        if activeID == id { activeID = items[min(index, items.count - 1)].id }
        return true
    }
    public static func restore(from defaults: UserDefaults = .standard, fallback: URL) -> BrowserTabs {
        guard let data = defaults.data(forKey: "browserTabs"),
              let saved = try? JSONDecoder().decode(BrowserTabs.self, from: data), !saved.items.isEmpty,
              saved.items.contains(where: { $0.id == saved.activeID }) else { return BrowserTabs(url: fallback) }
        return saved
    }
    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: "browserTabs")
    }
}
