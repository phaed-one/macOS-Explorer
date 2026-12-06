import Darwin
import Foundation

public struct FileEntry: Sendable, Equatable {
    public let url: URL
    public let isDirectory: Bool
    public let isHidden: Bool
    public let size: Int64
    public let modified: Date
    public let kind: String
    /// When the item went into the Trash; nil outside it.
    public let deleted: Date?
    public init(url: URL, isDirectory: Bool, isHidden: Bool, size: Int64, modified: Date, kind: String, deleted: Date? = nil) {
        self.url = url; self.isDirectory = isDirectory; self.isHidden = isHidden
        self.size = size; self.modified = modified; self.kind = kind; self.deleted = deleted
    }
    public func withDeleted(_ date: Date?) -> FileEntry {
        FileEntry(url: url, isDirectory: isDirectory, isHidden: isHidden, size: size, modified: modified, kind: kind, deleted: date)
    }
    public var name: String { url.lastPathComponent }
    public var isBrowsableFolder: Bool {
        guard isDirectory else { return false }
        let target = url.resolvingSymlinksInPath()
        return (try? target.resourceValues(forKeys: [.isPackageKey]).isPackage) != true
    }
}

public enum FileSort: String, CaseIterable, Sendable, Codable {
    case name, modified, kind, size
    /// Date Deleted, which only Trash items have.
    case deleted
}

/// What a transfer does when the destination folder already has an item with the same name.
public enum NameConflict: Sendable {
    case fail, replace, keepBoth
}

public enum FileSystem {
    /// Splits a name so numbering goes before the extension; plain folders keep dots in their name.
    private static func nameParts(_ source: URL) -> (name: String, suffix: String) {
        let values = try? source.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        let hasExtension = values?.isDirectory != true || values?.isPackage == true
        let suffix = hasExtension && !source.pathExtension.isEmpty ? "." + source.pathExtension : ""
        return (suffix.isEmpty ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent, suffix)
    }
    public static func itemExists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
    /// The first unused "name 2.ext", "name 3.ext", … in a directory, as Finder's Keep Both names them.
    public static func availableDestination(for source: URL, in directory: URL) -> URL {
        let (name, suffix) = nameParts(source)
        var number = 2
        while true {
            let candidate = directory.appendingPathComponent("\(name) \(number)\(suffix)")
            if !itemExists(candidate) { return candidate }
            number += 1
        }
    }
    /// `base` + `suffix` in `directory`, or the first unused "base 2" + `suffix`, "base 3" + `suffix`, ….
    private static func freeName(_ base: String, _ suffix: String, in directory: URL) -> URL {
        var candidate = directory.appendingPathComponent(base + suffix), number = 2
        while itemExists(candidate) {
            candidate = directory.appendingPathComponent("\(base) \(number)\(suffix)")
            number += 1
        }
        return candidate
    }
    /// Finder's Make Alias: an alias file named "<name> alias" beside the item.
    @discardableResult
    public static func makeAlias(_ source: URL) throws -> URL {
        let bookmark = try source.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        let destination = freeName("\(source.lastPathComponent) alias", "", in: source.deletingLastPathComponent())
        try URL.writeBookmarkData(bookmark, to: destination)
        return destination
    }
    /// Finder's Compress: one item becomes "<name>.zip", several become "Archive.zip", in `directory`.
    @discardableResult
    public static func compress(_ sources: [URL], into directory: URL) throws -> URL {
        guard let first = sources.first else { throw CocoaError(.fileNoSuchFile) }
        if sources.count == 1 {
            let destination = freeName(first.lastPathComponent, ".zip", in: directory)
            // --keepParent names a folder's contents after it; on a file it would add the enclosing folder.
            let isFolder = (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            try ditto(["-c", "-k", "--sequesterRsrc"] + (isFolder ? ["--keepParent"] : []) + [first.path, destination.path])
            return destination
        }
        // ditto archives one item, so gather the selection (APFS clones, not full copies) in one folder.
        let staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        for source in sources {
            let target = staging.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: itemExists(target) ? availableDestination(for: source, in: staging) : target)
        }
        let destination = freeName("Archive", ".zip", in: directory)
        try ditto(["-c", "-k", "--sequesterRsrc", staging.path, destination.path])
        return destination
    }
    private static func ditto(_ arguments: [String]) throws {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardError = errors
        try process.run()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "Explorer.Compress", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "The items couldn’t be compressed.",
                NSLocalizedFailureReasonErrorKey: message.trimmingCharacters(in: .whitespacesAndNewlines)
            ])
        }
    }
    private final class CopyTracker {
        var completedBytes: Int64 = 0
        var currentFileCopied: Int64 = 0
        var lastError: Int32?
        let onProgress: ((Int64) -> Void)?
        init(onProgress: ((Int64) -> Void)?) { self.onProgress = onProgress }
    }
    private static func posixError(_ code: Int32, path: String) -> Error {
        switch code {
        case EEXIST:
            return CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: path])
        case EACCES, EPERM:
            return CocoaError(.fileWriteNoPermission, userInfo: [
                NSFilePathErrorKey: path,
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            ])
        case ENOENT:
            return CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: path])
        case ENOSPC:
            return CocoaError(.fileWriteOutOfSpace, userInfo: [NSFilePathErrorKey: path])
        default:
            return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(code)),
                NSFilePathErrorKey: path
            ])
        }
    }
    /// Total regular-file bytes in `url` (recursing into directories, including hidden files,
    /// without following symlinks).
    public static func totalBytes(of url: URL) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFREG { return Int64(st.st_size) }
        guard kind == S_IFDIR else { return 0 }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: []) else { return 0 }
        var sum: Int64 = 0
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true else { continue }
            sum += Int64(values.fileSize ?? 0)
        }
        return sum
    }
    public static func totalBytes(of urls: [URL]) -> Int64 {
        urls.reduce(Int64(0)) { $0 + totalBytes(of: $1) }
    }
    /// Formats copy byte progress scaled to the total size (e.g. "Copying 3 KB / 300 KB", "Copying 3 MB / 300 MB").
    public static func copyProgressText(copied: Int64, total: Int64) -> String {
        guard total > 0 else { return "Copying…" }
        let done = min(max(0, copied), total)
        let unit: String
        let divisor: Double
        let fractionalThreshold: Double
        switch total {
        case ..<1_000:
            unit = "B"; divisor = 1; fractionalThreshold = 0
        case ..<1_000_000:
            unit = "KB"; divisor = 1_000; fractionalThreshold = 10
        case ..<1_000_000_000:
            unit = "MB"; divisor = 1_000_000; fractionalThreshold = 100
        case ..<1_000_000_000_000:
            unit = "GB"; divisor = 1_000_000_000; fractionalThreshold = 100
        default:
            unit = "TB"; divisor = 1_000_000_000_000; fractionalThreshold = 100
        }
        func format(_ bytes: Int64) -> String {
            if divisor == 1 { return "\(bytes) \(unit)" }
            let value = Double(bytes) / divisor
            if value == 0 || value >= fractionalThreshold { return "\(Int64(value.rounded())) \(unit)" }
            let rounded = (value * 10).rounded() / 10
            if rounded >= fractionalThreshold || rounded.truncatingRemainder(dividingBy: 1) == 0 {
                return "\(Int64(rounded)) \(unit)"
            }
            return String(format: "%.1f %@", rounded, unit)
        }
        return "Copying \(format(done)) / \(format(total))"
    }
    /// Copies a file, symlink, or directory using Darwin `copyfile(3)` with byte progress reporting.
    public static func copyItem(at source: URL, to destination: URL, allowClone: Bool = true, onProgress: ((Int64) -> Void)? = nil) throws {
        // copyfile with COPYFILE_RECURSIVE merges into an existing directory and copies files into an
        // existing directory instead of failing, so reject any existing destination up front.
        if itemExists(destination) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
        }
        var st = stat()
        guard lstat(source.path, &st) == 0 else { throw posixError(errno, path: source.path) }
        let kind = st.st_mode & S_IFMT
        let isDirectory = kind == S_IFDIR
        let isRegularFile = kind == S_IFREG
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
        if isDirectory { flags |= copyfile_flags_t(COPYFILE_RECURSIVE) }
        if allowClone { flags |= copyfile_flags_t(COPYFILE_CLONE) }

        let tracker = CopyTracker(onProgress: onProgress)
        let state = copyfile_state_alloc()!
        defer { copyfile_state_free(state) }
        let context = Unmanaged.passUnretained(tracker).toOpaque()
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context)
        let callback: copyfile_callback_t = { what, stage, state, srcPath, _, ctx in
            guard let ctx, let state else { return COPYFILE_CONTINUE }
            let tracker = Unmanaged<CopyTracker>.fromOpaque(ctx).takeUnretainedValue()
            if stage == COPYFILE_ERR {
                tracker.lastError = errno
                return COPYFILE_QUIT
            }
            if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_START {
                tracker.currentFileCopied = 0
                return COPYFILE_CONTINUE
            }
            if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                tracker.currentFileCopied = max(tracker.currentFileCopied, Int64(copied))
                tracker.onProgress?(tracker.completedBytes + tracker.currentFileCopied)
                return COPYFILE_CONTINUE
            }
            if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                if copied > 0 {
                    tracker.completedBytes += Int64(copied)
                } else if let srcPath {
                    var fileStat = stat()
                    if lstat(srcPath, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG {
                        tracker.completedBytes += Int64(fileStat.st_size)
                    }
                }
                tracker.currentFileCopied = 0
                tracker.onProgress?(tracker.completedBytes)
                return COPYFILE_CONTINUE
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeMutableRawPointer.self))

        let rc = copyfile(source.path, destination.path, state, flags)
        if rc != 0 {
            let code = tracker.lastError ?? errno
            try? FileManager.default.removeItem(at: destination)
            throw posixError(code, path: code == ENOENT ? source.path : destination.path)
        }
        if isRegularFile && tracker.completedBytes == 0 && tracker.currentFileCopied == 0 {
            onProgress?(Int64(st.st_size))
        }
    }
    @discardableResult
    public static func duplicate(_ source: URL, onProgress: ((Int64) -> Void)? = nil) throws -> URL {
        let (name, suffix) = nameParts(source)
        let parent = source.deletingLastPathComponent()
        var number = 1
        while true {
            let destination = parent.appendingPathComponent(name + (number == 1 ? " copy" : " copy \(number)") + suffix)
            do {
                try copyItem(at: source, to: destination, onProgress: onProgress)
                return destination
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                number += 1
            }
        }
    }
    /// `trash` disposes of an item being replaced, so a replaced item stays recoverable.
    /// Returns where the item ended up.
    @discardableResult
    public static func transfer(_ source: URL, into directory: URL, move: Bool, conflict: NameConflict = .fail,
                                trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
                                onProgress: ((Int64) -> Void)? = nil) throws -> URL {
        var destination = directory.appendingPathComponent(source.lastPathComponent)
        let originalPath = source.resolvingSymlinksInPath().path
        let targetPath = destination.resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory)
        if targetPath == originalPath || (isDirectory.boolValue && targetPath.hasPrefix(originalPath + "/")) {
            throw NSError(domain: "Pathfind", code: 2, userInfo: [NSLocalizedDescriptionKey: "A folder cannot be transferred into itself, and an item cannot replace itself."])
        }
        if itemExists(destination) {
            switch conflict {
            case .fail: break
            case .keepBoth: destination = availableDestination(for: source, in: directory)
            case .replace:
                guard !originalPath.hasPrefix(targetPath + "/") else {
                    throw NSError(domain: "Pathfind", code: 2, userInfo: [NSLocalizedDescriptionKey: "“\(destination.lastPathComponent)” can’t be replaced because it contains the item being \(move ? "moved" : "copied")."])
                }
                try replace(destination, with: source, move: move, trash: trash, onProgress: onProgress)
                return destination
            }
        }
        if move { try FileManager.default.moveItem(at: source, to: destination) }
        else { try copyItem(at: source, to: destination, onProgress: onProgress) }
        return destination
    }
    /// Stages the new item beside the target first, so a failed copy never costs the existing item.
    private static func replace(_ target: URL, with source: URL, move: Bool, trash: (URL) throws -> Void, onProgress: ((Int64) -> Void)? = nil) throws {
        let fm = FileManager.default
        let staged = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).explorer-\(UUID().uuidString)")
        if move { try fm.moveItem(at: source, to: staged) } else { try copyItem(at: source, to: staged, onProgress: onProgress) }
        do {
            try trash(target)
            try fm.moveItem(at: staged, to: target)
        } catch {
            if move { try? fm.moveItem(at: staged, to: source) } else { try? fm.removeItem(at: staged) }
            throw error
        }
    }
    public static func resolve(_ path: String, relativeTo current: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        return current.appendingPathComponent(expanded).standardizedFileURL
    }

    public static func contents(of directory: URL, showHidden: Bool) throws -> [FileEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isHiddenKey, .fileSizeKey,
                                       .contentModificationDateKey, .localizedTypeDescriptionKey, .isSymbolicLinkKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys),
            options: showHidden ? [] : [.skipsHiddenFiles])
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            var directory = ObjCBool(values.isDirectory ?? false)
            if values.isSymbolicLink == true {
                _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
            }
            return FileEntry(url: url, isDirectory: directory.boolValue,
                             isHidden: values.isHidden == true || url.lastPathComponent.hasPrefix("."),
                             size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast,
                             kind: directory.boolValue ? "Folder" : values.localizedTypeDescription ?? "File")
        }
    }

    public static func sorted(_ entries: [FileEntry], by key: FileSort, ascending: Bool, foldersFirst: Bool = true) -> [FileEntry] {
        entries.sorted { a, b in
            if foldersFirst && a.isDirectory != b.isDirectory { return a.isDirectory }
            // By name, dot items (hidden files and folders) lead in both directions.
            if key == .name, a.name.hasPrefix(".") != b.name.hasPrefix(".") { return a.name.hasPrefix(".") }
            let result: ComparisonResult
            switch key {
            case .name: result = a.name.localizedStandardCompare(b.name)
            case .kind: result = a.kind.localizedStandardCompare(b.kind)
            case .size: result = a.size == b.size ? .orderedSame : (a.size < b.size ? .orderedAscending : .orderedDescending)
            case .modified: result = a.modified.compare(b.modified)
            case .deleted: result = (a.deleted ?? .distantPast).compare(b.deleted ?? .distantPast)
            }
            let order = result == .orderedSame ? a.name.localizedStandardCompare(b.name) : result
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }
}

public struct NavigationHistory: Codable {
    public private(set) var locations: [URL] = []
    public private(set) var index = -1
    public init() {}
    public var canGoBack: Bool { index > 0 }
    public var canGoForward: Bool { index + 1 < locations.count }
    public mutating func visit(_ url: URL) {
        if index >= 0 && locations[index] == url { return }
        locations = Array(locations.prefix(index + 1))
        locations.append(url)
        index = locations.count - 1
    }
    public mutating func back() -> URL? {
        guard canGoBack else { return nil }
        index -= 1
        return locations[index]
    }
    public mutating func forward() -> URL? {
        guard canGoForward else { return nil }
        index += 1
        return locations[index]
    }
}
