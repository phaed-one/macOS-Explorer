import AppKit
import PathfindCore

func checkFolderScrollMemory() throws {
    let defaults = UserDefaults.standard
    let savedViews = defaults.object(forKey: "folderViews")
    let suite = "Explorer-ScrollMemory-\(UUID().uuidString)"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite).resolvingSymlinksInPath()
    let subA = root.appendingPathComponent("subA")
    let deep = subA.appendingPathComponent("deep")
    let subB = root.appendingPathComponent("subB")
    for folder in [root, subA, deep, subB] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    for folder in [root, subA, subB] {
        for index in 0..<80 {
            try Data().write(to: folder.appendingPathComponent(String(format: "item-%02d-with-a-readable-name.txt", index)))
        }
    }
    for index in 0..<5 {
        try Data().write(to: deep.appendingPathComponent(String(format: "deep-%02d.txt", index)))
    }
    defer {
        try? FileManager.default.removeItem(at: root)
        if let savedViews { defaults.set(savedViews, forKey: "folderViews") }
        else { defaults.removeObject(forKey: "folderViews") }
    }

    let store = FolderViewStore()
    func setMode(_ mode: FolderViewMode, for folder: URL) {
        var view = FolderViewPreferences()
        view.mode = mode
        if mode == .details {
            view.columnWidths = ["name": 500, "modified": 300, "kind": 280, "size": 240]
        }
        store.save(view, for: folder)
    }
    func samePath(_ a: URL?, _ b: URL) -> Bool {
        a?.resolvingSymlinksInPath().standardizedFileURL.path == b.resolvingSymlinksInPath().standardizedFileURL.path
    }
    func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        window.contentView?.layoutSubtreeIfNeeded()
    }
    func scrollClip(_ scroll: NSScrollView, x: CGFloat = 0, y: CGFloat = 0) {
        scroll.layoutSubtreeIfNeeded()
        scroll.tile()
        scroll.documentView?.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let insets = clip.contentInsets
        let target = NSPoint(x: x - insets.left, y: y - insets.top)
        let origin = clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }
    func logicalOrigin(_ scroll: NSScrollView) -> NSPoint {
        let clip = scroll.contentView
        let insets = clip.contentInsets
        return NSPoint(x: clip.bounds.origin.x + insets.left, y: clip.bounds.origin.y + insets.top)
    }
    func parentButton(in window: NSWindow) -> NSButton {
        let bar = descendants(window.contentView!).compactMap { $0 as? AncestorPathBar }.first!
        return descendants(bar).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Go to parent folder" }!
    }
    func breadcrumbButton(for url: URL, in window: NSWindow) -> NSButton {
        let bar = descendants(window.contentView!).compactMap { $0 as? AncestorPathBar }.first!
        let target = url.resolvingSymlinksInPath().standardizedFileURL.path
        return descendants(bar).compactMap { $0 as? NSButton }.first {
            guard let label = $0.accessibilityLabel(), label.hasPrefix("Go to ancestor folder: ") else { return false }
            let path = String(label.dropFirst("Go to ancestor folder: ".count))
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == target
        }!
    }
    func collectionScroll(in window: NSWindow) -> NSScrollView {
        descendants(window.contentView!).compactMap { $0 as? IconCollectionView }.first!.enclosingScrollView!
    }
    func tableView(in window: NSWindow) -> FileTableView {
        descendants(window.contentView!).compactMap { $0 as? FileTableView }.first!
    }
    func tableScroll(in window: NSWindow) -> NSScrollView {
        tableView(in: window).enclosingScrollView!
    }

    // 1. Icons mode: parent <, breadcrumb, re-enter, goBack/goForward
    for folder in [root, subA, deep, subB] { setMode(.icons, for: folder) }
    do {
        let browser = BrowserController(tabs: BrowserTabs(url: root))
        browser.showWindow(nil); defer { browser.window?.close() }
        let window = browser.window!
        window.setContentSize(NSSize(width: 980, height: 520))
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)

        let iconsScroll = collectionScroll(in: window)
        scrollClip(iconsScroll, y: 320)
        let rootY = logicalOrigin(iconsScroll).y
        try require(rootY > 250, "Icons root must scroll down before navigating: \(rootY)")

        browser.navigate(subA)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y) < 1, "Unvisited Icons subA must start at top: \(logicalOrigin(iconsScroll).y)")

        scrollClip(iconsScroll, y: 240)
        let subAY = logicalOrigin(iconsScroll).y
        try require(subAY > 180, "Icons subA must scroll down: \(subAY)")

        browser.navigate(deep)
        try waitUntil { samePath(window.representedURL, deep) }
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y) < 1, "Unvisited Icons deep must start at top")

        // Back arrow (<) returns to subA at exact y
        parentButton(in: window).performClick(nil)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y - subAY) < 1.5, "Icons < must restore subA scroll y: got \(logicalOrigin(iconsScroll).y), expected \(subAY)")

        // Breadcrumb returns to root at exact y
        breadcrumbButton(for: root, in: window).performClick(nil)
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y - rootY) < 1.5, "Icons breadcrumb must restore root scroll y: got \(logicalOrigin(iconsScroll).y), expected \(rootY)")

        // Re-entering subA restores exact y
        browser.navigate(subA)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y - subAY) < 1.5, "Re-entering Icons subA must restore scroll y: got \(logicalOrigin(iconsScroll).y), expected \(subAY)")

        // goBack / goForward preserve exact y
        NSApp.sendAction(NSSelectorFromString("goBack"), to: browser, from: nil)
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y - rootY) < 1.5, "Icons goBack must restore root scroll y: got \(logicalOrigin(iconsScroll).y), expected \(rootY)")

        NSApp.sendAction(NSSelectorFromString("goForward"), to: browser, from: nil)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y - subAY) < 1.5, "Icons goForward must restore subA scroll y: got \(logicalOrigin(iconsScroll).y), expected \(subAY)")
    }

    // 2. List mode: horizontal scroll across <, breadcrumb, and mixed mode bounce
    setMode(.list, for: root)
    setMode(.list, for: subA)
    setMode(.list, for: deep)
    setMode(.icons, for: subB)
    do {
        let browser = BrowserController(tabs: BrowserTabs(url: root))
        browser.showWindow(nil); defer { browser.window?.close() }
        let window = browser.window!
        window.setContentSize(NSSize(width: 980, height: 520))
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)

        let listScroll = collectionScroll(in: window)
        scrollClip(listScroll, x: 420, y: 0)
        let rootX = logicalOrigin(listScroll).x
        try require(rootX > 300, "List root must scroll horizontally: \(rootX)")

        browser.navigate(subA)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(logicalOrigin(listScroll).x) < 1, "Unvisited List subA must start at x=0: \(logicalOrigin(listScroll).x)")

        scrollClip(listScroll, x: 280, y: 0)
        let subAX = logicalOrigin(listScroll).x
        try require(subAX > 200, "List subA must scroll horizontally: \(subAX)")

        browser.navigate(deep)
        try waitUntil { samePath(window.representedURL, deep) }
        settle(window)

        parentButton(in: window).performClick(nil)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(logicalOrigin(listScroll).x - subAX) < 1.5, "List < must restore subA scroll x: got \(logicalOrigin(listScroll).x), expected \(subAX)")

        breadcrumbButton(for: root, in: window).performClick(nil)
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)
        try require(abs(logicalOrigin(listScroll).x - rootX) < 1.5, "List breadcrumb must restore root scroll x: got \(logicalOrigin(listScroll).x), expected \(rootX)")

        // Bounce through an Icons folder and return to List root
        browser.navigate(subB)
        try waitUntil { samePath(window.representedURL, subB) }
        settle(window)
        browser.navigate(root)
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)
        try require(abs(logicalOrigin(listScroll).x - rootX) < 1.5, "Returning to List root from Icons subB must restore scroll x: got \(logicalOrigin(listScroll).x), expected \(rootX)")
    }

    // 3. Details mode: vertical + horizontal + header inset alignment
    for folder in [root, subA, deep] { setMode(.details, for: folder) }
    do {
        let browser = BrowserController(tabs: BrowserTabs(url: root))
        browser.showWindow(nil); defer { browser.window?.close() }
        let window = browser.window!
        window.setContentSize(NSSize(width: 980, height: 520))
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)

        let table = tableView(in: window)
        let detailsScroll = tableScroll(in: window)
        scrollClip(detailsScroll, x: 180, y: 420)
        let rootPos = logicalOrigin(detailsScroll)
        try require(rootPos.x > 100 && rootPos.y > 300, "Details root must scroll in both axes: \(rootPos)")

        browser.navigate(subA)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        let subAInsetTop = detailsScroll.contentView.contentInsets.top
        try require(abs(detailsScroll.contentView.bounds.origin.y - (-subAInsetTop)) < 1.5,
                    "Unvisited Details subA must start below header (-inset): got \(detailsScroll.contentView.bounds.origin.y), expected \(-subAInsetTop)")

        browser.navigate(deep)
        try waitUntil { samePath(window.representedURL, deep) }
        settle(window)

        parentButton(in: window).performClick(nil)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(detailsScroll.contentView.bounds.origin.y - (-detailsScroll.contentView.contentInsets.top)) < 1.5,
                    "Returning to top-scrolled Details subA must stay below header: got \(detailsScroll.contentView.bounds.origin.y)")

        breadcrumbButton(for: root, in: window).performClick(nil)
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)
        let restoredPos = logicalOrigin(detailsScroll)
        try require(abs(restoredPos.x - rootPos.x) < 1.5 && abs(restoredPos.y - rootPos.y) < 1.5,
                    "Details breadcrumb must restore exact (x, y): got \(restoredPos), expected \(rootPos)")
        let headerClip = table.headerView!.superview as! NSClipView
        try require(abs(headerClip.bounds.minX - detailsScroll.contentView.bounds.minX) < 1.5,
                    "Details header clip must align with restored horizontal scroll: header \(headerClip.bounds.minX) vs content \(detailsScroll.contentView.bounds.minX)")
    }

    // 4. Tab switching & window close/reopen via BrowserWorkspace
    setMode(.list, for: root)
    setMode(.details, for: subA)
    do {
        let wsSuite = "PathfindScrollWS.\(UUID().uuidString)"
        let wsDefaults = UserDefaults(suiteName: wsSuite)!
        let workspace = BrowserWorkspace(defaults: wsDefaults)
        defer { wsDefaults.removePersistentDomain(forName: wsSuite) }

        let browser = workspace.newWindow(at: root)
        let window = browser.window!
        window.setContentSize(NSSize(width: 980, height: 520))
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)

        let listScroll = collectionScroll(in: window)
        scrollClip(listScroll, x: 350, y: 0)
        let rootX = logicalOrigin(listScroll).x
        try require(rootX > 250, "Workspace root List must scroll horizontally: \(rootX)")

        browser.navigate(subA)
        try waitUntil { samePath(window.representedURL, subA) }
        settle(window)
        let detailsScroll = tableScroll(in: window)
        scrollClip(detailsScroll, x: 0, y: 300)
        let subAY = logicalOrigin(detailsScroll).y
        try require(subAY > 220, "Workspace subA Details must scroll vertically: \(subAY)")

        // Open a second tab on root (independent scroll memory)
        let tab1ID = browser.sessionTabs.activeID
        let newTabButton = descendants(window.contentView!).compactMap { $0 as? NSButton }.first { $0.accessibilityHelp() == "New tab (⌘T)" }!
        newTabButton.performClick(nil)
        try waitUntil { browser.sessionTabs.items.count == 2 && samePath(window.representedURL, subA) }
        browser.navigate(root)
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)
        try require(abs(logicalOrigin(listScroll).x) < 1, "Second tab on root must have independent scroll at x=0: \(logicalOrigin(listScroll).x)")

        // Switch back to tab 1 -> subA restores y=300
        let tab1URL = browser.sessionTabs.items.first { $0.id == tab1ID }!.url
        let tab1Button = descendants(window.contentView!).compactMap { $0 as? NSButton }.first { $0.accessibilityHelp() == tab1URL.path }!
        tab1Button.performClick(nil)
        try waitUntil { browser.sessionTabs.activeID == tab1ID && samePath(window.representedURL, subA) }
        settle(window)
        try require(abs(logicalOrigin(detailsScroll).y - subAY) < 1.5, "Switching back to tab 1 must restore subA scroll y: got \(logicalOrigin(detailsScroll).y), expected \(subAY)")

        // Close and reopen window -> subA restores y=300, then < restores root List x=350
        window.close()
        try waitUntil { workspace.browsers.isEmpty }
        let reopened = workspace.reopenLastClosed()
        let again = reopened.window!
        defer { again.close() }
        try waitUntil { samePath(again.representedURL, subA) }
        settle(again)
        try require(abs(logicalOrigin(tableScroll(in: again)).y - subAY) < 1.5,
                    "Reopened window must restore subA Details scroll y: got \(logicalOrigin(tableScroll(in: again)).y), expected \(subAY)")

        parentButton(in: again).performClick(nil)
        try waitUntil { samePath(again.representedURL, root) }
        settle(again)
        try require(abs(logicalOrigin(collectionScroll(in: again)).x - rootX) < 1.5,
                    "Reopened window < must restore root List scroll x: got \(logicalOrigin(collectionScroll(in: again)).x), expected \(rootX)")
    }

    // 5. Search round-trip preserves Icons scroll
    setMode(.icons, for: root)
    do {
        let browser = BrowserController(tabs: BrowserTabs(url: root))
        browser.showWindow(nil); defer { browser.window?.close() }
        let window = browser.window!
        window.setContentSize(NSSize(width: 980, height: 520))
        try waitUntil { samePath(window.representedURL, root) }
        settle(window)

        let iconsScroll = collectionScroll(in: window)
        scrollClip(iconsScroll, y: 300)
        let rootY = logicalOrigin(iconsScroll).y
        try require(rootY > 220, "Search round-trip root must scroll down: \(rootY)")

        let fields = descendants(window.contentView!).compactMap { $0 as? HeaderTextField }
        let pathField = fields.first { $0.accessibilityLabel() == "Current folder path" }!
        let searchField = fields.first { $0 !== pathField }!
        searchField.stringValue = "item-01"
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
        settle(window)
        searchField.stringValue = ""
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
        settle(window)
        try require(abs(logicalOrigin(iconsScroll).y - rootY) < 1.5,
                    "Clearing search must restore root Icons scroll y: got \(logicalOrigin(iconsScroll).y), expected \(rootY)")
    }

    print("PASS: Folder scroll memory across Icons, List, Details, breadcrumbs, history, tabs, reopen, and search")
}
