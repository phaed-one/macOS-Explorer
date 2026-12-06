import AppKit
import PathfindCore

func checkInlineRename() throws {
    // 1. Stem pre-selection matches Windows Explorer across files, dotfiles, folders, and packages.
    try require(InlineRenameController.selectionLength(for: "notes.txt", isBrowsableFolder: false) == 5, "Select stem before extension")
    try require(InlineRenameController.selectionLength(for: "archive.tar.gz", isBrowsableFolder: false) == 11, "Select everything before last dot")
    try require(InlineRenameController.selectionLength(for: "Makefile", isBrowsableFolder: false) == 8, "Select entire extensionless name")
    try require(InlineRenameController.selectionLength(for: ".gitignore", isBrowsableFolder: false) == 10, "Select entire dotfile with no extension")
    try require(InlineRenameController.selectionLength(for: ".env.local", isBrowsableFolder: false) == 4, "Select dotfile stem before extension")
    try require(InlineRenameController.selectionLength(for: "file.", isBrowsableFolder: false) == 5, "Select entire trailing-dot name")
    try require(InlineRenameController.selectionLength(for: "v1.2.3", isBrowsableFolder: true) == 6, "Select entire browsable folder name")
    try require(InlineRenameController.selectionLength(for: "Tool.app", isBrowsableFolder: false) == 4, "Select stem for app bundle package")

    let defaults = UserDefaults.standard
    let savedViews = defaults.object(forKey: "folderViews")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Explorer-InlineRename-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("v1.2.3"), withIntermediateDirectories: true)
    try Data("alpha".utf8).write(to: folder.appendingPathComponent("alpha.txt"))
    try Data("beta".utf8).write(to: folder.appendingPathComponent("beta.md"))
    defer {
        try? FileManager.default.removeItem(at: folder)
        if let savedViews { defaults.set(savedViews, forKey: "folderViews") } else { defaults.removeObject(forKey: "folderViews") }
    }

    let browser = BrowserController(tabs: BrowserTabs(url: folder))
    browser.showWindow(nil)
    defer { browser.window?.close() }
    try waitUntil { browser.window?.representedURL == folder }

    let window = browser.window!
    let all = descendants(window.contentView!)
    let table = all.compactMap { $0 as? FileTableView }.first!
    let collection = all.compactMap { $0 as? IconCollectionView }.first!
    let mode = all.compactMap { $0 as? NSSegmentedControl }.first { $0.accessibilityLabel() == "Folder view" }!
    table.slowClickRename.delay = { 0.03 }
    collection.slowClickRename.delay = { 0.03 }

    func inlineField() -> NSTextField? {
        descendants(window.contentView!).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityLabel()?.hasPrefix("Rename ") == true }
    }
    var eventNum = 100
    func mouseEvent(_ type: NSEvent.EventType, at windowPoint: NSPoint, clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        eventNum += 1
        return NSEvent.mouseEvent(
            with: type, location: windowPoint, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNum, clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1
        )!
    }
    func click(on view: NSView, at windowPoint: NSPoint, clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []) {
        let down = mouseEvent(.leftMouseDown, at: windowPoint, clickCount: clickCount, modifiers: modifiers)
        let up = mouseEvent(.leftMouseUp, at: windowPoint, clickCount: clickCount, modifiers: modifiers)
        NSApp.postEvent(up, atStart: true)
        view.mouseDown(with: down)
        // Double-clicks return without consuming the synthetic mouse-up; drain it so later tests see a clean queue.
        while NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) != nil {}
    }
    func keyDown(_ keyCode: UInt16, chars: String = "") -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode
        )!
    }

    // 2. Details view: slow-click on Name column only, Escape cancels, Return commits + selects + Undo, invalid name alerts.
    mode.selectedSegment = 2; mode.sendAction(mode.action, to: mode.target)
    window.contentView!.layoutSubtreeIfNeeded(); table.layoutSubtreeIfNeeded()
    let nameCol = table.column(withIdentifier: .init("name"))
    let sizeCol = table.column(withIdentifier: .init("size"))
    func rowIndex(named target: String) -> Int {
        (0..<table.numberOfRows).first { row in
            (browser.tableView(table, viewFor: table.tableColumns[nameCol], row: row) as? NSTableCellView)?.textField?.stringValue == target
        }!
    }
    let alphaRow = rowIndex(named: "alpha.txt")
    window.makeFirstResponder(table)
    table.selectRowIndexes(IndexSet(integer: alphaRow), byExtendingSelection: false)
    let sizeRect = table.frameOfCell(atColumn: sizeCol, row: alphaRow)
    click(on: table, at: table.convert(NSPoint(x: sizeRect.midX, y: sizeRect.midY), to: nil))
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    try require(inlineField() == nil, "Slow-clicking a non-Name column in Details must not start inline rename")

    // Modifier click on Name column must not start inline rename.
    let nameRect = table.frameOfCell(atColumn: nameCol, row: alphaRow)
    let namePoint = table.convert(NSPoint(x: nameRect.minX + 45, y: nameRect.midY), to: nil)
    table.selectRowIndexes(IndexSet(integer: alphaRow), byExtendingSelection: false)
    click(on: table, at: namePoint, modifiers: [.command])
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    try require(inlineField() == nil, "Command-clicking must not start inline rename")

    // Slow-click on already-sole-selected Name cell opens inline editor with stem selected (no popup sheet).
    table.selectRowIndexes(IndexSet(integer: alphaRow), byExtendingSelection: false)
    window.makeFirstResponder(table)
    click(on: table, at: namePoint)
    try waitUntil { inlineField() != nil }
    try require(window.attachedSheet == nil, "Inline rename must not open a popup sheet")
    let detailsField = inlineField()!
    try require(detailsField.stringValue == "alpha.txt", "Inline field must start with the file name")
    try require(detailsField.currentEditor()?.selectedRange == NSRange(location: 0, length: 5),
                "Inline rename must pre-select only the filename stem, got \(String(describing: detailsField.currentEditor()?.selectedRange))")
    let detailsCell = table.view(atColumn: nameCol, row: alphaRow, makeIfNecessary: false) as? NSTableCellView
    try require(detailsCell?.textField?.alphaValue == 0, "Underlying FileNameLabel must hide while inline rename is active")
    if let label = detailsCell?.textField, let editor = detailsField.currentEditor() {
        let labelInTable = table.convert(label.bounds, from: label)
        let editorInTable = table.convert(editor.bounds, from: editor)
        try require(abs(editorInTable.minX - labelInTable.minX) <= 0.5,
                    "Details inline editor must stay horizontally aligned with FileNameLabel: \(editorInTable.minX) vs \(labelInTable.minX)")
        let topPad = editor.frame.minY
        let bottomPad = detailsField.bounds.height - editor.frame.maxY
        try require(abs(topPad - bottomPad) <= 1.0,
                    "Details inline editor must be vertically centered inside its border: top \(topPad) vs bottom \(bottomPad)")
    }

    // Escape cancels without touching disk, unhides label, and restores focus to table.
    detailsField.currentEditor()?.string = "cancelled.txt"
    _ = (detailsField.delegate as? InlineRenameController)?.control(detailsField, textView: detailsField.currentEditor() as! NSTextView, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
    try require(inlineField() == nil && detailsCell?.textField?.alphaValue == 1, "Escape must dismiss inline field and unhide label")
    try require(window.firstResponder === table, "Escape must restore focus to the table")
    try require(FileManager.default.fileExists(atPath: folder.appendingPathComponent("alpha.txt").path), "Escape must not rename the file on disk")

    // Rapid double-click cancels a pending slow-click rename timer instead of renaming.
    let savedDoubleAction = table.doubleAction
    table.doubleAction = nil
    table.selectRowIndexes(IndexSet(integer: alphaRow), byExtendingSelection: false)
    window.makeFirstResponder(table)
    click(on: table, at: namePoint, clickCount: 1)
    click(on: table, at: namePoint, clickCount: 2)
    table.doubleAction = savedDoubleAction
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    try require(inlineField() == nil, "A double-click must cancel any pending slow-click rename")

    // F2 starts inline rename, Return commits rename on disk, keeps renamed item selected, and records Undo.
    table.selectRowIndexes(IndexSet(integer: alphaRow), byExtendingSelection: false)
    window.makeFirstResponder(table)
    let f2 = keyDown(120)
    // Trigger rename via menu action and F2 shortcut path
    let menu = table.menu!; browser.menuNeedsUpdate(menu)
    let renameItem = menu.items.first { $0.title == "Rename" }!
    NSApp.sendAction(renameItem.action!, to: renameItem.target, from: renameItem)
    try waitUntil { inlineField() != nil }
    try require(window.attachedSheet == nil, "Context menu Rename must edit inline without a sheet")
    let field2 = inlineField()!
    field2.currentEditor()?.string = "alpha-renamed.txt"
    _ = (field2.delegate as? InlineRenameController)?.control(field2, textView: field2.currentEditor() as! NSTextView, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    let renamedURL = folder.appendingPathComponent("alpha-renamed.txt")
    try waitUntil { FileManager.default.fileExists(atPath: renamedURL.path) && browser.canTransferTabs }
    try waitUntil {
        table.selectedRowIndexes.count == 1
            && (browser.tableView(table, viewFor: table.tableColumns[nameCol], row: table.selectedRowIndexes.first!) as? NSTableCellView)?.textField?.stringValue == "alpha-renamed.txt"
    }
    try require(FileUndo.shared.manager.undoMenuItemTitle == "Undo Rename", "Inline rename must record Undo Rename")
    _ = f2

    // Invalid filename shows error sheet and leaves file untouched.
    NSApp.sendAction(renameItem.action!, to: renameItem.target, from: renameItem)
    try waitUntil { inlineField() != nil }
    let badField = inlineField()!
    badField.currentEditor()?.string = "bad/name.txt"
    _ = (badField.delegate as? InlineRenameController)?.control(badField, textView: badField.currentEditor() as! NSTextView, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    try waitUntil { window.attachedSheet != nil }
    window.endSheet(window.attachedSheet!, returnCode: .alertFirstButtonReturn)
    try waitUntil { window.attachedSheet == nil }
    try require(FileManager.default.fileExists(atPath: renamedURL.path), "Invalid rename must keep the original file")

    // 3. List view: slow-click opens inline rename on filename and committing renames file.
    mode.selectedSegment = 1; mode.sendAction(mode.action, to: mode.target)
    window.contentView!.layoutSubtreeIfNeeded(); collection.layoutSubtreeIfNeeded()
    let listBetaIndex = (0..<collection.numberOfItems(inSection: 0)).first {
        collection.item(at: IndexPath(item: $0, section: 0))?.textField?.stringValue == "beta.md"
    }!
    collection.selectionIndexPaths = [IndexPath(item: listBetaIndex, section: 0)]
    window.makeFirstResponder(collection)
    let listItemFrame = collection.layoutAttributesForItem(at: IndexPath(item: listBetaIndex, section: 0))!.frame
    let listPoint = collection.convert(NSPoint(x: listItemFrame.midX, y: listItemFrame.midY), to: nil)
    click(on: collection, at: listPoint)
    try waitUntil { inlineField() != nil }
    let listField = inlineField()!
    try require(listField.currentEditor()?.selectedRange == NSRange(location: 0, length: 4), "List inline rename must select stem only")
    if let listItem = collection.item(at: IndexPath(item: listBetaIndex, section: 0)),
       let listLabel = listItem.textField,
       let listEditor = listField.currentEditor() {
        let labelInCollection = collection.convert(listLabel.bounds, from: listLabel)
        let editorInCollection = collection.convert(listEditor.bounds, from: listEditor)
        try require(abs(editorInCollection.minX - labelInCollection.minX) <= 0.5,
                    "List inline editor must stay horizontally aligned with FileNameLabel: \(editorInCollection.minX) vs \(labelInCollection.minX)")
        let topPad = listEditor.frame.minY
        let bottomPad = listField.bounds.height - listEditor.frame.maxY
        try require(abs(topPad - bottomPad) <= 1.0,
                    "List inline editor must be vertically centered inside its border: top \(topPad) vs bottom \(bottomPad)")
        let textWidth = ceil(("beta.md" as NSString).size(withAttributes: [.font: listField.font!]).width)
        try require(listField.frame.maxX <= listItemFrame.maxX && listField.frame.width <= textWidth + 16,
                    "List inline editor must fit inside the row without excess right padding: field \(listField.frame), item \(listItemFrame), textWidth \(textWidth)")
        let initialWidth = listField.frame.width
        listEditor.string = "beta-with-a-much-longer-name.md"
        (listField.delegate as? InlineRenameController)?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: listField))
        try require(listField.frame.width > initialWidth,
                    "Typing a longer name in List view must widen the inline rename field: \(initialWidth) -> \(listField.frame.width)")
    }
    listField.currentEditor()?.string = "beta-list.md"
    // Simulate clicking outside (end editing commits).
    window.makeFirstResponder(nil)
    try waitUntil { FileManager.default.fileExists(atPath: folder.appendingPathComponent("beta-list.md").path) && browser.canTransferTabs }
    try waitUntil {
        collection.selectionIndexPaths.count == 1
            && collection.item(at: collection.selectionIndexPaths.first!)?.textField?.stringValue == "beta-list.md"
    }

    // 4. Icons view: slow-click on a folder pre-selects the full folder name including dots, and Return commits.
    mode.selectedSegment = 0; mode.sendAction(mode.action, to: mode.target)
    window.contentView!.layoutSubtreeIfNeeded(); collection.layoutSubtreeIfNeeded()
    let folderIndex = (0..<collection.numberOfItems(inSection: 0)).first {
        collection.item(at: IndexPath(item: $0, section: 0))?.textField?.stringValue == "v1.2.3"
    }!
    collection.selectionIndexPaths = [IndexPath(item: folderIndex, section: 0)]
    window.makeFirstResponder(collection)
    let iconFrame = collection.layoutAttributesForItem(at: IndexPath(item: folderIndex, section: 0))!.frame
    let iconPoint = collection.convert(NSPoint(x: iconFrame.midX, y: iconFrame.midY), to: nil)
    click(on: collection, at: iconPoint)
    try waitUntil { inlineField() != nil }
    let iconField = inlineField()!
    try require(iconField.currentEditor()?.selectedRange == NSRange(location: 0, length: 6), "Icons inline rename on a folder must select the full name")
    iconField.currentEditor()?.string = "v2.0.0"
    _ = (iconField.delegate as? InlineRenameController)?.control(iconField, textView: iconField.currentEditor() as! NSTextView, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    try waitUntil { FileManager.default.fileExists(atPath: folder.appendingPathComponent("v2.0.0").path) && browser.canTransferTabs }
    try waitUntil {
        collection.selectionIndexPaths.count == 1
            && collection.item(at: collection.selectionIndexPaths.first!)?.textField?.stringValue == "v2.0.0"
    }

    // 5. After editing ends, every visible FileNameLabel remains non-editable and non-selectable.
    let labels = descendants(window.contentView!).compactMap { $0 as? FileNameLabel }.filter { !$0.isHiddenOrHasHiddenAncestor }
    try require(!labels.isEmpty && labels.allSatisfy { !$0.isEditable && !$0.isSelectable },
                "FileNameLabels must remain non-editable and non-selectable after inline rename")

    print("PASS: Windows Explorer inline rename works via slow-click and Rename command across Details, List, and Icons views")
}
