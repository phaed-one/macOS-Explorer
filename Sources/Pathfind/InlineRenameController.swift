import AppKit
import PathfindCore

/// Tracks Windows Explorer-style slow clicks on an already-sole-selected item.
/// Click 1 selects; waiting past double-click time and clicking again arms rename after
/// the double-click interval so double-clicking an already-selected item still opens it.
final class SlowClickRenameTracker {
    var delay: () -> TimeInterval = { NSEvent.doubleClickInterval }
    /// Set when an outside click just committed an inline rename so that same click never re-arms rename.
    var suppressedEventNumber: Int?
    private var pending: DispatchWorkItem?
    private var draggedDuringClick = false

    func cancel() {
        pending?.cancel()
        pending = nil
    }

    func markDragStarted() {
        draggedDuringClick = true
        cancel()
    }

    func handleMouseDown(
        event: NSEvent,
        in view: NSView,
        hitIndex: Int?,
        selectedIndex: @escaping () -> Int?,
        performSuper: () -> Void,
        onRename: @escaping (Int) -> Void
    ) {
        cancel()
        draggedDuringClick = false
        if suppressedEventNumber == event.eventNumber {
            suppressedEventNumber = nil
            performSuper()
            return
        }
        let activeWindow = NSApp.activationPolicy() != .regular || view.window?.isKeyWindow == true
        let wasFocused = activeWindow && view.window?.firstResponder === view
        let noModifiers = event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
        let wasSoleSelected = hitIndex != nil && selectedIndex() == hitIndex

        performSuper()

        guard !draggedDuringClick, event.clickCount == 1, wasFocused, noModifiers, wasSoleSelected,
              let target = hitIndex, selectedIndex() == target else { return }
        let work = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view else { return }
            self.pending = nil
            let stillActive = NSApp.activationPolicy() != .regular || view.window?.isKeyWindow == true
            guard stillActive, view.window?.firstResponder === view, selectedIndex() == target else { return }
            onRename(target)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay()), execute: work)
    }
}

private final class InlineRenameCell: NSTextFieldCell {
    static let horizontalPadding: CGFloat = 3
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        if usesSingleLineMode {
            let font = self.font ?? .systemFont(ofSize: 13)
            let height = min(rect.height, ceil(font.ascender - font.descender + font.leading))
            return NSRect(
                x: rect.minX + Self.horizontalPadding,
                y: floor(rect.midY - height / 2),
                width: max(0, rect.width - Self.horizontalPadding * 2),
                height: height
            )
        }
        return rect.insetBy(dx: Self.horizontalPadding, dy: 3)
    }
    override func select(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, start selStart: Int, length selLength: Int) {
        super.select(withFrame: drawingRect(forBounds: rect), in: controlView, editor: editor, delegate: delegate, start: selStart, length: selLength)
    }
    override func edit(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: drawingRect(forBounds: rect), in: controlView, editor: editor, delegate: delegate, event: event)
    }
}

/// Manages a single inline filename editor overlaid directly over the item's label in Details, List, or Icons view.
final class InlineRenameController: NSObject, NSTextFieldDelegate {
    enum Presentation {
        case details(columnMaxX: CGFloat)
        case list
        case icons(itemWidth: CGFloat)
    }

    private struct Session {
        let field: NSTextField
        let originalName: String
        let hiddenLabel: NSTextField
        let originalLabelAlpha: CGFloat
        let container: NSView
        let pane: NSView
        let presentation: Presentation
        let minWidth: CGFloat
        let maxWidth: CGFloat
        let minHeight: CGFloat
        let onCommit: (String) -> Void
        let onCancel: () -> Void
    }

    private var session: Session?
    var isEditing: Bool { session != nil }
    var activeField: NSTextField? { session?.field }

    /// UTF-16 length to pre-select: stem before the last extension dot for files/packages, full name for plain folders and dotfiles.
    static func selectionLength(for name: String, isBrowsableFolder: Bool) -> Int {
        let ns = name as NSString
        guard !isBrowsableFolder else { return ns.length }
        let dot = ns.range(of: ".", options: .backwards)
        return (dot.location != NSNotFound && dot.location > 0 && dot.location < ns.length - 1) ? dot.location : ns.length
    }

    func contains(windowPoint: NSPoint) -> Bool {
        guard let field = session?.field else { return false }
        return field.bounds.contains(field.convert(windowPoint, from: nil))
    }

    func begin(
        entry: FileEntry,
        label: NSTextField,
        container: NSView,
        pane: NSView,
        presentation: Presentation,
        onCommit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        cancel(restoreFocus: false)
        let field = NSTextField(frame: .zero)
        let cell = InlineRenameCell(textCell: entry.name)
        cell.isEditable = true
        cell.isSelectable = true
        cell.isBezeled = false
        cell.isBordered = false
        cell.drawsBackground = true
        cell.focusRingType = .none
        cell.font = label.font ?? .systemFont(ofSize: 12)
        switch presentation {
        case .details, .list:
            cell.alignment = .left
            cell.usesSingleLineMode = true
            cell.wraps = false
            cell.isScrollable = true
        case .icons:
            cell.alignment = .center
            cell.usesSingleLineMode = false
            cell.wraps = true
            cell.isScrollable = false
        }
        field.cell = cell
        field.font = cell.font
        field.stringValue = entry.name
        field.textColor = .labelColor
        field.backgroundColor = .textBackgroundColor
        field.drawsBackground = true
        field.isBezeled = false
        field.isBordered = false
        field.focusRingType = .none
        field.setAccessibilityLabel("Rename \(entry.name)")
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        field.layer?.borderWidth = 1.5
        container.effectiveAppearance.performAsCurrentDrawingAppearance {
            field.layer?.borderColor = NSColor.controlAccentColor.cgColor
        }

        let labelRect = container.convert(label.bounds, from: label)
        let geometry = initialGeometry(for: labelRect, text: entry.name, font: cell.font!, container: container, presentation: presentation)
        field.frame = geometry.frame

        let originalAlpha = label.alphaValue
        label.alphaValue = 0
        container.addSubview(field)
        // AppKit can fire controlTextDidEndEditing while preparing the field editor inside makeFirstResponder,
        // so attach the delegate and active session only after focus succeeds.
        guard container.window?.makeFirstResponder(field) == true else {
            field.removeFromSuperview()
            label.alphaValue = originalAlpha
            onCancel()
            return
        }
        let length = Self.selectionLength(for: entry.name, isBrowsableFolder: entry.isBrowsableFolder)
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: length)
        field.delegate = self
        session = Session(
            field: field,
            originalName: entry.name,
            hiddenLabel: label,
            originalLabelAlpha: originalAlpha,
            container: container,
            pane: pane,
            presentation: presentation,
            minWidth: geometry.minWidth,
            maxWidth: geometry.maxWidth,
            minHeight: max(labelRect.height + 6, 22),
            onCommit: onCommit,
            onCancel: onCancel
        )
    }

    func commit(restoreFocus: Bool = true) {
        finish(committing: true, restoreFocus: restoreFocus)
    }

    func cancel(restoreFocus: Bool = true) {
        finish(committing: false, restoreFocus: restoreFocus)
    }

    private func finish(committing: Bool, restoreFocus: Bool) {
        guard let current = session else { return }
        session = nil
        let proposed = current.field.currentEditor()?.string ?? current.field.stringValue
        let window = current.container.window
        let editor = current.field.currentEditor()
        let hadFocus = window?.firstResponder === current.field || (editor != nil && window?.firstResponder === editor)

        current.field.delegate = nil
        current.field.removeFromSuperview()
        current.hiddenLabel.alphaValue = current.originalLabelAlpha
        if restoreFocus && hadFocus {
            window?.makeFirstResponder(current.pane)
        }

        if committing, !proposed.isEmpty, proposed != current.originalName {
            current.onCommit(proposed)
        } else {
            current.onCancel()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertTab(_:)),
             #selector(NSResponder.insertBacktab(_:)):
            commit(restoreFocus: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancel(restoreFocus: true)
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commit(restoreFocus: false)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let current = session else { return }
        let text = current.field.currentEditor()?.string ?? current.field.stringValue
        let font = current.field.font ?? .systemFont(ofSize: 12)
        switch current.presentation {
        case .details, .list:
            let targetWidth = singleLineWidth(for: text, font: font, minWidth: current.minWidth, maxWidth: current.maxWidth)
            if abs(current.field.frame.width - targetWidth) > 0.5 {
                var frame = current.field.frame
                frame.size.width = targetWidth
                current.field.frame = frame
            }
        case .icons:
            let targetHeight = iconFieldHeight(for: text, width: current.field.frame.width, font: font, minHeight: current.minHeight)
            if abs(current.field.frame.height - targetHeight) > 0.5 {
                var frame = current.field.frame
                frame.size.height = targetHeight
                current.field.frame = frame
            }
        }
    }

    private func singleLineWidth(for text: String, font: NSFont, minWidth: CGFloat, maxWidth: CGFloat) -> CGFloat {
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        // 4pt matches NSTextFieldCell/NSTextView's 2pt left + 2pt right line-fragment padding,
        // keeping horizontal padding symmetric on both sides of the filename.
        let desired = textWidth + 4 + InlineRenameCell.horizontalPadding * 2
        return min(maxWidth, max(minWidth, desired))
    }

    private func initialGeometry(for labelRect: NSRect, text: String, font: NSFont, container: NSView, presentation: Presentation) -> (frame: NSRect, minWidth: CGFloat, maxWidth: CGFloat) {
        let pad = InlineRenameCell.horizontalPadding
        switch presentation {
        case .details(let columnMaxX):
            let x = max(0, labelRect.minX - pad)
            let maxWidth = max(60, columnMaxX - 6 - x)
            let width = singleLineWidth(for: text, font: font, minWidth: 44, maxWidth: maxWidth)
            let height = labelRect.height + 6
            return (NSRect(x: x, y: round(labelRect.minY - 3), width: width, height: height), 44, maxWidth)
        case .list:
            let x = max(0, labelRect.minX - pad)
            let limit = max(container.bounds.maxX, container.visibleRect.maxX) - 8
            let maxWidth = max(60, limit - x)
            let width = singleLineWidth(for: text, font: font, minWidth: 44, maxWidth: maxWidth)
            let height = labelRect.height + 6
            return (NSRect(x: x, y: round(labelRect.minY - 3), width: width, height: height), 44, maxWidth)
        case .icons(let itemWidth):
            let width = min(max(labelRect.width + 6, itemWidth - 4), max(80, container.bounds.width - 8))
            let x = min(max(4, round(labelRect.midX - width / 2)), max(4, container.bounds.maxX - width - 4))
            let y = max(0, labelRect.minY - 3)
            let height = iconFieldHeight(for: text, width: width, font: font, minHeight: max(labelRect.height + 6, 22))
            return (NSRect(x: x, y: y, width: width, height: height), width, width)
        }
    }

    private func iconFieldHeight(for text: String, width: CGFloat, font: NSFont, minHeight: CGFloat) -> CGFloat {
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let maxHeight = lineHeight * 5 + 8
        let contentWidth = max(20, width - 10)
        let sample = text.isEmpty ? " " : text
        let measured = ceil((sample as NSString).boundingRect(
            with: NSSize(width: contentWidth, height: maxHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).height) + 8
        return min(maxHeight, max(minHeight, measured))
    }
}
