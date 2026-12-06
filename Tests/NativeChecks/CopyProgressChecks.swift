import AppKit
import PathfindCore

func checkCopyProgress() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Explorer-CopyProgress-\(UUID())")
    let source = root.appendingPathComponent("source")
    let batch = source.appendingPathComponent("batch")
    let target = root.appendingPathComponent("target")
    try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Enough files in a folder to produce visible Copying X / Y status updates even on fast APFS.
    let chunk = Data(repeating: 0x5A, count: 15_000)
    for index in 0..<40 {
        try chunk.write(to: batch.appendingPathComponent(String(format: "part-%02d.bin", index)))
    }
    let expectedTotal = Int64(40 * 15_000) // 600 KB

    let browser = BrowserController(tabs: BrowserTabs(url: target))
    browser.showWindow(nil)
    defer { browser.window?.close() }
    try waitUntil { browser.window?.representedURL == target }

    let views = descendants(browser.window!.contentView!)
    let table = views.compactMap { $0 as? FileTableView }.first!
    let status = views.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("0 items") }!

    var observedStatuses: [String] = []
    let observation = status.observe(\.stringValue, options: [.new]) { _, change in
        if let text = change.newValue { observedStatuses.append(text) }
    }
    defer { observation.invalidate() }

    let drag = TestDrag()
    drag.draggingDestinationWindow = browser.window
    drag.draggingPasteboard.writeObjects([batch as NSURL])
    try require(browser.tableView(table, acceptDrop: drag, row: -1, dropOperation: .on), "Target window must accept copy drop")

    try waitUntil {
        browser.canTransferTabs
            && FileManager.default.fileExists(atPath: target.appendingPathComponent("batch/part-39.bin").path)
            && status.stringValue.hasPrefix("1 items")
    }

    try require(FileManager.default.fileExists(atPath: target.appendingPathComponent("batch/part-39.bin").path),
                "All files in the copied folder must exist at the destination")
    try require(FileSystem.totalBytes(of: target.appendingPathComponent("batch")) == expectedTotal,
                "Copied folder byte count must match source")
    try require(observedStatuses.contains("Copying 0 KB / 600 KB") && observedStatuses.contains("Copying 600 KB / 600 KB"),
                "Status bar must display scaled copy progress (0 KB / 600 KB through 600 KB / 600 KB), observed: \(observedStatuses)")
    try require(status.stringValue.hasPrefix("1 items"),
                "Status bar must restore normal item count after copy finishes: \(status.stringValue)")
    print("PASS: Copying files displays scaled byte progress on the status bar and restores normal status afterward")
}
