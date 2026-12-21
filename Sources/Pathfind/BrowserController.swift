import AppKit
import PathfindCore
import UniformTypeIdentifiers

final class BrowserController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuDelegate, NSSplitViewDelegate {
    private let sidebar: Sidebar
    private let table = FileTableView()
    private let icons = IconBrowser()
    private let split = SidebarSplitView()
    private let files = BrowserScrollView()
    private let tabStrip = TabStrip()
    private let backdrop = WindowBackdrop()
    private let sidebarPane = BrowserViewport()
    private let contentPane = BrowserViewport()
    private let topChrome = NSView()
    private let titlebarChrome = NSView()
    private let windowOutline = WindowOutlineView()
    private let infoPresenter = FileInfoPresenter()
    private let trashStore: TrashStore
    private let trashActions: TrashActions
    private var creationButtons: [NSButton] = []
    private var favoriteButton: NSButton?
    private var settingsButton: NSButton?
    private let updateBadge = UpdateBadgeView()
    private let ancestorPathBar = AncestorPathBar()
    private let folderWatcher = FolderWatcher()
    private let indexedSearch: IndexedFolderSearch
    private var searchEntries: [FileEntry] = []
    private var searchState = IndexedFolderSearch.State.live
    private var isSearching: Bool { !search.stringValue.isEmpty }
    private var isTrashBrowsing: Bool { trashStore.contains(current) }
    private var tabs: BrowserTabs
    let windowID: UUID
    private let statePrefix: String
    var onSessionChanged: (() -> Void)?
    var onTabDrop: ((TabTransfer, UUID?) -> Bool)?
    var onDetachTab: ((UUID, NSPoint) -> Void)?
    /// The tabs as they look right now, including the active tab's selection and scroll position.
    var sessionTabs: BrowserTabs {
        var saved = tabs
        if let loadedFolder = viewFolder, loadedFolder.folderPreferenceKey == current.folderPreferenceKey, pendingRestore == nil {
            saved.current.selection = selection.map(\.url)
            let position = currentScrollPosition()
            saved.current.scrollPosition = position
            saved.current.scrollOffset = position.y
            if !isSearching { saved.current.rememberScroll(position, for: loadedFolder) }
        }
        return saved
    }
    /// Saved selection and scroll waiting for a folder (or its search results) to finish loading.
    private var pendingRestore: (folderKey: String, selection: Set<URL>, scroll: FolderScrollPosition?)?
    private var activeScroll: NSScrollView { isSearching || folderView.mode == .details ? files : icons.scroll }
    private func scrollPosition(of scroll: NSScrollView, mode: FolderViewMode?) -> FolderScrollPosition {
        let clip = scroll.contentView
        let origin = clip.constrainBoundsRect(clip.bounds).origin
        let insets = clip.contentInsets
        return FolderScrollPosition(
            x: max(0, Double(origin.x + insets.left)),
            y: max(0, Double(origin.y + insets.top)),
            mode: mode
        )
    }
    private func currentScrollPosition() -> FolderScrollPosition {
        scrollPosition(of: activeScroll, mode: isSearching ? nil : folderView.mode)
    }
    private func applyScrollPosition(_ position: FolderScrollPosition, to scroll: NSScrollView) {
        (window?.contentView ?? contentPane).layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        scroll.tile()
        scroll.documentView?.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let insets = clip.contentInsets
        let target = NSPoint(x: position.x - insets.left, y: position.y - insets.top)
        let constrained = clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin
        clip.scroll(to: constrained)
        scroll.reflectScrolledClipView(clip)
    }
    private func rememberCurrentFolderScroll() {
        guard let loadedFolder = viewFolder, pendingRestore == nil, !isSearching else { return }
        tabs.current.rememberScroll(currentScrollPosition(), for: loadedFolder)
    }
    private func restoreFolderScroll(for url: URL) {
        if let saved = tabs.current.rememberedScroll(for: url),
           saved.mode == nil || saved.mode == folderView.mode {
            applyScrollPosition(saved, to: activeScroll)
        } else {
            applyScrollPosition(.zero, to: activeScroll)
        }
    }
    private func rememberActiveTabState() {
        guard let loadedFolder = viewFolder, loadedFolder.folderPreferenceKey == current.folderPreferenceKey, pendingRestore == nil else { return }
        tabs.current.selection = selection.map(\.url)
        let position = currentScrollPosition()
        tabs.current.scrollPosition = position
        tabs.current.scrollOffset = position.y
        if !isSearching { tabs.current.rememberScroll(position, for: loadedFolder) }
    }
    private func restoreTabState() {
        pendingRestore = (current.folderPreferenceKey, Set((tabs.current.selection ?? []).map(\.standardizedFileURL)), tabs.current.effectiveScrollPosition)
    }
    private func applyPendingRestore() {
        guard let restore = pendingRestore else { return }
        pendingRestore = nil
        guard restore.folderKey == current.folderPreferenceKey else { return }
        let indexes = visible.indices.filter { restore.selection.contains(visible[$0].url.standardizedFileURL) }
        table.selectRowIndexes(IndexSet(indexes), byExtendingSelection: false)
        if !isSearching { icons.collection.selectionIndexPaths = Set(indexes.map { IndexPath(item: $0, section: 0) }) }
        let target: FolderScrollPosition
        if isSearching {
            target = restore.scroll ?? .zero
        } else if let scroll = restore.scroll, scroll.mode == nil || scroll.mode == folderView.mode {
            target = scroll
        } else {
            target = .zero
        }
        applyScrollPosition(target, to: activeScroll)
        updateStatus()
    }
    var canTransferTabs: Bool { !busy }
    private let iconSlider = LiveSlider(value: 64, minValue: 32, maxValue: 160, target: nil, action: nil)
    private let spacingSlider = LiveSlider(value: 10, minValue: 0, maxValue: 40, target: nil, action: nil)
    private var resetViewButton: NSButton?
    private let sortTrack = ChipTrack()
    private var sortKeys: [FileSort] = []
    private var sortChips: [SortChipButton] = []
    private var sortDirectionButton: SortChipButton?
    /// Labelled buttons that fall back to icons when the window is too narrow for their text.
    private var pills: [(button: NSButton, width: NSLayoutConstraint, full: CGFloat)] = []
    /// Captions on the right-hand buttons, which hide in a narrow window.
    private var trailingCaptions: [(label: NSTextField, text: String)] = []
    private var commandsRow: NSStackView?
    private var iconWell = NSView(), spacingWell = NSView()
    private var foldersFirstButton: NSButton?
    private let openWithMenu = OpenWithMenu()
    private let viewToggle = NSSegmentedControl()
    private let viewStore = FolderViewStore()
    private let hiddenFiles = HiddenFileStore()
    private var folderView = FolderViewPreferences()
    /// The folder `folderView` was loaded for. Saves go here, never to a folder whose view hasn't loaded yet.
    private var viewFolder: URL?
    private var restoringView = true
    private var restoringLayout = true
    private let dragSource = FileDragSource()
    private let inlineRename = InlineRenameController()
    private var pendingObservedReload = false
    private var permissionsPanel: PermissionsController?
    private let path = HeaderTextField()
    private var pathCompletion: PathCompletionController?
    private let search = HeaderTextField(symbol: "magnifyingglass")
    private var fieldSurfaces: [NSView] = []
    private let status = NSTextField(labelWithString: "")
    private let folderHidden = GlassToolbarButton()
    private var current: URL { get { tabs.current.url } set { tabs.current.url = newValue } }
    private var entries: [FileEntry] = []
    private var visible: [FileEntry] = []
    private var history: NavigationHistory { get { tabs.current.history } set { tabs.current.history = newValue } }
    private let queue = DispatchQueue(label: "pathfind.files", qos: .userInitiated)
    private var request = 0
    private var busy = false
    private var monitor: Any?
    private var sortKey: FileSort { get { folderView.sort } set { folderView.sort = newValue } }
    private var ascending: Bool { get { folderView.ascending } set { folderView.ascending = newValue } }
    private var showHidden: Bool { hiddenFiles.showsHidden(in: current) }
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter(); formatter.dateStyle = .medium; formatter.timeStyle = .short; return formatter
    }()

    init(tabs initialTabs: BrowserTabs? = nil, windowID: UUID? = nil, trashStore: TrashStore = .shared, indexedSearch: IndexedFolderSearch = IndexedFolderSearch()) {
        self.indexedSearch = indexedSearch
        self.trashStore = trashStore; trashActions = TrashActions(store: trashStore)
        self.windowID = windowID ?? UUID()
        statePrefix = windowID.map { $0.uuidString + "." } ?? ""
        sidebar = Sidebar(stateID: windowID?.uuidString)
        tabs = initialTabs ?? BrowserTabs.restore(fallback: FileManager.default.homeDirectoryForCurrentUser)
        BrowserTheme.initializeAccent()
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                              styleMask: [.borderless, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.hasShadow = true
        super.init(window: window)
        window.title = "Explorer"
        window.minSize = NSSize(width: 900, height: 440)
        window.center()
        if windowID == nil { window.setFrameAutosaveName("PathfindBrowser") }
        buildUI(window)
        window.initialFirstResponder = icons.collection
        tabStrip.onSelect = { [weak self] id in self?.selectTab(id) }
        tabStrip.onClose = { [weak self] id in self?.closeTab(id) }
        tabStrip.onNew = { [weak self] in self?.newTab() }
        tabStrip.windowID = self.windowID
        tabStrip.onTabDrop = { [weak self] payload, before in self?.onTabDrop?(payload, before) ?? false }
        tabStrip.onDetach = { [weak self] id, point in self?.onDetachTab?(id, point) }
        tabStrip.onDrop = { [weak self] urls, destination, move in self?.transfer(urls, into: destination, move: move) }
        tabStrip.update(tabs)
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged), name: BrowserTheme.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowResized), name: NSWindow.didResizeNotification, object: window)
        appearanceChanged()
        restoringView = false
        window.contentView?.layoutSubtreeIfNeeded()
        let savedWidth = (UserDefaults.standard.object(forKey: statePrefix + "sidebarWidth") as? Double) ?? UserDefaults.standard.double(forKey: "sidebarWidth")
        split.setPosition(savedWidth > 0 ? savedWidth : 230, ofDividerAt: 0)
        restoringLayout = false
        sidebar.reload()
        sidebar.onNavigate = { [weak self] url in self?.navigate(url) }
        sidebar.onUnmount = { [weak self] url in self?.unmount(url) }
        sidebar.onGetInfo = { [weak self] url in self?.showInfo(for: [url]) }
        sidebar.onClearTrash = { [weak self] in self?.clearTrash() }
        sidebar.onFavoritesChanged = { [weak self] in self?.updateFavoriteButton() }
        let transfer: ([URL], URL, Bool) -> Void = { [weak self] urls, destination, move in self?.transfer(urls, into: destination, move: move) }
        sidebar.onDrop = transfer; icons.onDrop = transfer
        icons.onOpen = { [weak self] in self?.openSelection() }
        icons.onSelection = { [weak self] in self?.cancelPendingSlowClick(); self?.updateStatus() }
        table.onSlowClickRename = { [weak self] row in self?.beginInlineRename(at: row) }
        icons.collection.onSlowClickRename = { [weak self] index in self?.beginInlineRename(at: index) }
        table.onRightDrag = { [weak self] event in
            guard let self else { return }
            self.dragSource.begin(urls: self.selection.map(\.url), in: self.table, event: event)
        }
        icons.collection.onRightDrag = { [weak self] event in
            guard let self else { return }
            self.dragSource.begin(urls: self.selection.map(\.url), in: self.icons.collection, event: event)
        }
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(volumesChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(otherWindowChangedFiles(_:)), name: .pathfindFilesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hiddenFilesChanged(_:)), name: HiddenFileStore.changed, object: nil)
        folderWatcher.onChange = { [weak self] in self?.reloadObservedFolder(onlyIfChanged: true) }
        NotificationCenter.default.addObserver(self, selector: #selector(reloadObservedFolderOnActivation), name: NSApplication.didBecomeActiveNotification, object: nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, event.window == self.window else { return event }
            if event.type == .keyDown {
                self.cancelPendingSlowClick()
                return self.handleKey(event) ? nil : event
            }
            if self.inlineRename.isEditing && !self.inlineRename.contains(windowPoint: event.locationInWindow) {
                self.table.slowClickRename.suppressedEventNumber = event.eventNumber
                self.icons.collection.slowClickRename.suppressedEventNumber = event.eventNumber
                self.inlineRename.commit(restoreFocus: false)
            }
            self.releaseInputFocusForHeaderClick(event)
            return event
        }
        restoreTabState()
        navigate(current, record: false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    private func button(_ symbol: String, _ title: String, _ action: Selector, size: CGFloat = 28) -> NSButton {
        let button = GlassToolbarButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: title)!, target: self, action: action)
        button.bezelStyle = .texturedRounded
        button.isBordered = false; button.contentTintColor = .labelColor
        button.setAccessibilityLabel(title)
        ToolbarHelp.install(on: button, text: title)
        button.widthAnchor.constraint(equalToConstant: size).isActive = true
        button.heightAnchor.constraint(equalToConstant: size).isActive = true
        button.image = button.image?.withSymbolConfiguration(.init(pointSize: size >= 36 ? 18 : 15, weight: .regular))
        return button
    }
    private func buildUI(_ window: NSWindow) {
        let root = ChromeView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        root.onAppearanceChange = { [weak self] in self?.appearanceChanged() }
        window.contentView = backdrop
        backdrop.install(root)
        for background in [titlebarChrome, topChrome] {
            background.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(background)
        }
        folderHidden.image = NSImage(systemSymbolName: "eye", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        folderHidden.setButtonType(.momentaryPushIn); folderHidden.showsOnState = true; folderHidden.bezelStyle = .texturedRounded
        folderHidden.isBordered = false; folderHidden.imagePosition = .imageOnly
        folderHidden.contentTintColor = .labelColor
        folderHidden.widthAnchor.constraint(equalToConstant: 28).isActive = true
        folderHidden.heightAnchor.constraint(equalToConstant: 28).isActive = true
        folderHidden.target = self; folderHidden.action = #selector(toggleFolderHidden)
        folderHidden.setAccessibilityLabel("Show hidden files in this folder")
        ToolbarHelp.install(on: folderHidden, text: "Show hidden files in this folder. ⌘⇧. changes the default for all folders.")
        search.placeholderString = "Search this folder and subfolders"
        search.hidesPlaceholderWhileEditing = true
        search.setAccessibilityLabel("Search this folder")
        search.delegate = self
        search.controlSize = .large
        search.font = .systemFont(ofSize: 14)
        search.heightAnchor.constraint(equalToConstant: 36).isActive = true
        search.widthAnchor.constraint(equalToConstant: 280).isActive = true
        let folderOptions = button("chevron.down", "More folder view options", #selector(showFolderViewOptions(_:)), size: 22)
        folderOptions.setAccessibilityLabel("More folder view options")
        let resetView = pillButton("arrow.counterclockwise", "Reset", "Reset this folder to the default view and hidden-file setting", #selector(restoreViewDefault))
        resetView.setAccessibilityLabel("Reset this folder to the default")
        resetViewButton = resetView
        updateHiddenControls()
        viewToggle.segmentCount = 3
        viewToggle.setImage(NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "Icons view"), forSegment: 0)
        viewToggle.setImage(NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "List view"), forSegment: 1)
        viewToggle.setImage(NSImage(systemSymbolName: "tablecells", accessibilityDescription: "Details view"), forSegment: 2)
        for segment in 0..<3 { viewToggle.setWidth(28, forSegment: segment) }
        viewToggle.trackingMode = .selectOne
        viewToggle.target = self; viewToggle.action = #selector(changeViewSegment(_:))
        viewToggle.setAccessibilityLabel("Folder view")
        ToolbarHelp.install(on: viewToggle, text: "Icons / List / Details view", textAtPoint: { [weak viewToggle] point in
            let third = (viewToggle?.bounds.width ?? 90) / 3
            return point.x < third ? "Icons view" : point.x < 2 * third ? "List view" : "Details view"
        })
        sortTrack.spacing = 1; sortTrack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        sortTrack.setAccessibilityElement(true); sortTrack.setAccessibilityRole(.radioGroup); sortTrack.setAccessibilityLabel("Sort by")
        let sortDirection = SortChipButton(title: "", image: NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil), target: self, action: #selector(toggleSortDirection))
        ToolbarHelp.install(on: sortDirection, text: "Ascending — click for descending")
        sortDirectionButton = sortDirection
        let foldersFirst = button("folder", "Keep folders above files", #selector(toggleFoldersFirst))
        (foldersFirst as? GlassToolbarButton)?.showsOnState = true
        foldersFirstButton = foldersFirst
        updateSortControls()
        iconSlider.target = self; iconSlider.action = #selector(iconSizeChanged)
        iconSlider.isContinuous = true
        iconSlider.widthAnchor.constraint(equalToConstant: 50).isActive = true
        iconSlider.setAccessibilityLabel("Icon size")
        ToolbarHelp.install(on: iconSlider, text: "Icon size")
        spacingSlider.target = self; spacingSlider.action = #selector(iconSpacingChanged)
        spacingSlider.isContinuous = true; spacingSlider.controlSize = .small
        spacingSlider.widthAnchor.constraint(equalToConstant: 40).isActive = true
        spacingSlider.setAccessibilityLabel("Icon spacing")
        ToolbarHelp.install(on: spacingSlider, text: "Spacing — tight to wide. Icons and List each keep their own.")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.acceptsMouseMovedEvents = true
        path.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        path.controlSize = .large
        path.heightAnchor.constraint(equalToConstant: 36).isActive = true
        path.placeholderString = "Enter a path, then press Return"
        path.bezelStyle = .roundedBezel
        path.target = self; path.action = #selector(pathEntered)
        path.setAccessibilityLabel("Current folder path")
        pathCompletion = PathCompletionController(field: path, baseURL: { [weak self] in
            guard let self, self.current.isFileURL else { return FileManager.default.homeDirectoryForCurrentUser }
            return self.current
        })
        path.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let connect = button("server.rack", "Connect to Server (⌘K)", #selector(connectToServer))
        connect.setAccessibilityLabel("Connect to Server")
        let pathSurface = GlassControls.fieldSurface(for: path)
        let searchSurface = GlassControls.fieldSurface(for: search)
        if searchSurface !== search { searchSurface.widthAnchor.constraint(equalToConstant: 280).isActive = true }
        pathSurface.setContentHuggingPriority(.defaultLow, for: .horizontal)
        fieldSurfaces = [pathSurface, searchSurface]
        let navigation = NSStackView(views: fieldSurfaces)
        searchSurface.trailingAnchor.constraint(equalTo: navigation.trailingAnchor).isActive = true
        navigation.spacing = 6
        navigation.heightAnchor.constraint(equalToConstant: 52).isActive = true
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        creationButtons = [button("folder.badge.plus", "New folder (⌘⇧N)", #selector(newFolder)), button("doc.badge.plus", "New file", #selector(newFile))]
        let favorite = button("star", "Add selected folder to Favorites", #selector(toggleSelectedFavorite))
        favorite.setButtonType(.toggle)
        favorite.isEnabled = false
        favoriteButton = favorite
        let settings = button("gearshape", "Settings (⌘,)", #selector(showSettings))
        settingsButton = settings
        updateBadge.translatesAutoresizingMaskIntoConstraints = false
        settings.addSubview(updateBadge)
        NSLayoutConstraint.activate([updateBadge.widthAnchor.constraint(equalToConstant: 8), updateBadge.heightAnchor.constraint(equalToConstant: 8), updateBadge.trailingAnchor.constraint(equalTo: settings.trailingAnchor), updateBadge.topAnchor.constraint(equalTo: settings.topAnchor)])
        NotificationCenter.default.addObserver(self, selector: #selector(updateIndicatorChanged), name: AppUpdater.changed, object: nil)
        updateIndicatorChanged()
        // The switcher's own track is nearly black here; a grey track behind it shows the unselected modes.
        // The native slider track is nearly black here too; a grey strip behind it matches the chip tracks.
        iconWell = SliderWell(iconSlider, fillAlpha: 0.03); spacingWell = SliderWell(spacingSlider, fillAlpha: 0.03)
        let viewTrack = ChipTrack(views: [viewToggle])
        viewTrack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        viewTrack.fillAlpha = 0.05  // Plus the switcher's own faint track, this matches the sort chips' grey.
        let edit = [
            button("scissors", "Cut (⌘X)", #selector(cutFiles)),
            button("rectangle.portrait.on.rectangle.portrait", "Copy (⌘C)", #selector(copyFiles)),
            button("clipboard", "Paste (⌘V)", #selector(pasteFiles)),
            button("pencil", "Rename (F2)", #selector(rename)),
            button("trash", "Move to Trash (⌘Delete)", #selector(trash))
        ]
        let commands = NSStackView(views: [
            toolbarGroup("New", creationButtons), divider(),
            toolbarGroup("Edit", edit), divider(),
            toolbarGroup("View", [viewTrack, iconWell, spacingWell]), divider(),
            toolbarGroup("Sort", [sortTrack, foldersFirst]), divider(),
            toolbarGroup("This folder", [folderHidden, resetView, folderOptions]),
            spacer,
            toolbarGroup("Favorite", [favorite]),
            toolbarGroup("Server", [connect]),
            toolbarGroup("Settings", [settings])
        ])
        commandsRow = commands
        trailingCaptions = commands.arrangedSubviews.suffix(3).compactMap { group in
            guard let label = (group as? NSStackView)?.arrangedSubviews.last as? NSTextField else { return nil }
            return (label, label.stringValue)
        }
        commands.spacing = 4; commands.alignment = .top
        commands.heightAnchor.constraint(equalToConstant: 46).isActive = true
        let top = NSStackView(views: [navigation, commands])
        top.orientation = .vertical; top.alignment = .leading; top.spacing = 6
        top.heightAnchor.constraint(equalToConstant: 104).isActive = true
        for row in [navigation, commands] { row.widthAnchor.constraint(equalTo: top.widthAnchor).isActive = true }
        split.isVertical = true; split.dividerStyle = .thin; split.delegate = self
        sidebarPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        split.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        files.documentView = table; files.hasVerticalScroller = true; files.hasHorizontalScroller = true
        files.automaticallyAdjustsContentInsets = false
        files.autohidesScrollers = true
        files.scrollerStyle = .overlay
        table.style = .fullWidth; table.rowHeight = 29
        table.backgroundColor = .clear
        files.drawsBackground = false
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(openSelection)
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        configureTableColumns()
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        table.menu = menu
        icons.collection.menu = menu
        for view in [files, icons.scroll] {
            contentPane.install(view)
        }
        installAncestorPathBar()
        sidebarPane.install(sidebar.scroll)
        split.addArrangedSubview(sidebarPane); split.addArrangedSubview(contentPane)
        // The sidebar keeps its width when the window resizes, so a restored window looks the same.
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(250), forSubviewAt: 1)
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); status.textColor = .secondaryLabelColor
        for view in [tabStrip, top, split, status] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            titlebarChrome.topAnchor.constraint(equalTo: root.topAnchor), titlebarChrome.leadingAnchor.constraint(equalTo: root.leadingAnchor), titlebarChrome.trailingAnchor.constraint(equalTo: root.trailingAnchor), titlebarChrome.bottomAnchor.constraint(equalTo: topChrome.topAnchor),
            topChrome.topAnchor.constraint(equalTo: tabStrip.bottomAnchor), topChrome.leadingAnchor.constraint(equalTo: root.leadingAnchor), topChrome.trailingAnchor.constraint(equalTo: root.trailingAnchor), topChrome.bottomAnchor.constraint(equalTo: split.topAnchor),
            tabStrip.topAnchor.constraint(equalTo: root.topAnchor), tabStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 94), tabStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12), tabStrip.heightAnchor.constraint(equalToConstant: 46),
            top.topAnchor.constraint(equalTo: tabStrip.bottomAnchor, constant: 8), top.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), top.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            split.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10), split.leadingAnchor.constraint(equalTo: root.leadingAnchor), split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            status.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 7), status.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -7), status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16)
        ])
        installWindowControls(in: root, window: window)
        windowOutline.frame = root.bounds
        windowOutline.autoresizingMask = [.width, .height]
        root.addSubview(windowOutline)
        let resize = WindowResizeView(frame: root.bounds)
        resize.autoresizingMask = [.width, .height]
        root.addSubview(resize)
    }
    private func installWindowControls(in root: NSView, window: NSWindow) {
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(type)?.isHidden = true
        }
        let controls: [(NSWindow.ButtonType, Selector)] = [(.closeButton, #selector(NSWindow.performClose(_:))), (.miniaturizeButton, #selector(NSWindow.performMiniaturize(_:))), (.zoomButton, #selector(NSWindow.performZoom(_:)))]
        for (index, definition) in controls.enumerated() {
            guard let control = NSWindow.standardWindowButton(definition.0, for: [.titled, .closable, .miniaturizable, .resizable]) else { continue }
            control.target = window; control.action = definition.1
            control.translatesAutoresizingMaskIntoConstraints = false
            control.isHidden = false; control.alphaValue = 1
            ToolbarHelp.install(on: control, text: ["Close window", "Minimize window", "Maximize / restore window"][index])
            root.addSubview(control)
            NSLayoutConstraint.activate([control.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16 + CGFloat(index * 20)), control.topAnchor.constraint(equalTo: root.topAnchor, constant: 14), control.widthAnchor.constraint(equalToConstant: 14), control.heightAnchor.constraint(equalToConstant: 14)])
        }
    }
    private func divider() -> NSView {
        let separator = ToolbarDivider()
        separator.widthAnchor.constraint(equalToConstant: 1).isActive = true
        separator.heightAnchor.constraint(equalToConstant: 42).isActive = true
        return separator
    }
    /// An outlined icon-and-text button, like Default and Reset.
    private func pillButton(_ symbol: String, _ title: String, _ help: String, _ action: Selector) -> NSButton {
        let button = GlassToolbarButton(title: title, image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!, target: self, action: action)
        button.bezelStyle = .texturedRounded; button.isBordered = false
        button.imagePosition = .imageLeading; button.imageHugsTitle = true
        button.font = .systemFont(ofSize: 12.5); button.contentTintColor = .labelColor
        button.drawsOutline = true
        ToolbarHelp.install(on: button, text: help)
        let full = ceil(button.intrinsicContentSize.width) + 18
        let width = button.widthAnchor.constraint(equalToConstant: full); width.isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        pills.append((button, width, full))
        return button
    }
    /// Labels on Default, Reset, and Settings give way to icons when the window is too narrow for them.
    private func updateToolbarDensity() {
        guard let commands = commandsRow, let width = window?.contentView?.bounds.width, width > 0 else { return }
        func setCompact(_ compact: Bool) {
            for pill in pills {
                pill.button.imagePosition = compact ? .imageOnly : .imageLeading
                pill.width.constant = compact ? 26 : pill.full
            }
            for caption in trailingCaptions { caption.label.stringValue = compact ? "" : caption.text }
        }
        setCompact(false)
        setCompact(commands.fittingSize.width > width - 40)
    }
    /// A row of toolbar controls with a small caption under it, so each group says what it is for.
    private func toolbarGroup(_ caption: String, _ controls: [NSView], showsCaption: Bool = true) -> NSView {
        let row = NSStackView(views: controls)
        row.spacing = 2; row.alignment = .centerY
        row.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let label = NSTextField(labelWithString: showsCaption ? caption : "")
        label.alignment = .center
        label.font = .systemFont(ofSize: 10.5); label.textColor = .secondaryLabelColor
        label.setAccessibilityElement(false)
        let group = NSStackView(views: [row, label])
        group.orientation = .vertical; group.alignment = .centerX; group.spacing = 2
        group.setAccessibilityElement(true); group.setAccessibilityRole(.group); group.setAccessibilityLabel(caption)
        return group
    }
    private func installAncestorPathBar() {
        ancestorPathBar.onNavigate = { [weak self] in self?.navigate($0) }
        contentPane.installHeader(ancestorPathBar)
    }
    private var parentLocation: URL? {
        guard current != TrashStore.location, current.path != "/" else { return nil }
        let parent = current.deletingLastPathComponent()
        return isTrashBrowsing && trashStore.isRoot(parent) ? TrashStore.location : parent
    }
    private func updateAncestorPathBar() {
        var ancestors: [URL] = []
        var parent = parentLocation
        while let location = parent {
            ancestors.insert(location, at: 0)
            if location == TrashStore.location || location.path == "/" { break }
            let next = location.deletingLastPathComponent()
            parent = isTrashBrowsing && trashStore.isRoot(next) ? TrashStore.location : next
        }
        ancestors.append(current)
        ancestorPathBar.update(ancestors)
        contentPane.headerHeight = 40
    }

    func navigate(_ destination: URL, record: Bool = true, historyOnSuccess: NavigationHistory? = nil, selecting urls: [URL] = []) {
        guard !busy else { return }
        inlineRename.cancel(restoreFocus: false)
        cancelPendingSlowClick()
        pathCompletion?.dismiss()
        indexedSearch.cancel()
        let url = destination.isFileURL && trashStore.isRoot(destination) ? TrashStore.location : destination
        rememberCurrentFolderScroll()
        if pendingRestore?.folderKey != url.folderPreferenceKey { pendingRestore = nil }
        if !hiddenFiles.showsHidden(in: url), urls.contains(where: {
            $0.lastPathComponent.hasPrefix(".") || (try? $0.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true
        }) {
            hiddenFiles.set(true, for: url)
        }
        request += 1
        var preferences = viewStore.view(for: url)
        // Revealing files clears the folder's filter so they show; save that so the filter doesn't return.
        let clearsFilter = !urls.isEmpty && !preferences.filter.isEmpty
        if clearsFilter { preferences.filter = "" }
        let version = request, showHidden = hiddenFiles.showsHidden(in: url)
        status.stringValue = "Loading \(url.path)…"
        queue.async {
            let result = Result { try url == TrashStore.location ? self.trashStore.contents(showHidden: showHidden) : FileSystem.contents(of: url, showHidden: showHidden) }
            DispatchQueue.main.async {
                guard self.request == version else { return }
                switch result {
                case .success(let entries):
                    self.current = url; self.entries = entries
                    SameNameDefaults.shared.adopt(entries.map(\.url))
                    self.folderWatcher.watch(url == TrashStore.location ? self.trashStore.directories : [url])
                    if let historyOnSuccess { self.history = historyOnSuccess }
                    else if record { self.history.visit(url) }
                    self.tabStrip.update(self.tabs)
                    self.path.stringValue = BrowserLocation.path(url)
                    self.window?.title = "\(BrowserLocation.title(url)) — Explorer"
                    self.window?.representedURL = url
                    self.applyView(preferences)
                    if clearsFilter { self.saveView() }
                    self.creationButtons.forEach { $0.isEnabled = !self.isTrashBrowsing }
                    self.table.deselectAll(nil)
                    self.applyFilter()
                    if !self.isSearching {
                        if self.pendingRestore != nil {
                            self.applyPendingRestore()
                        } else {
                            self.restoreFolderScroll(for: url)
                        }
                    } else if self.pendingRestore == nil {
                        self.applyScrollPosition(.zero, to: self.files)
                    }
                    if !urls.isEmpty {
                        let selected = Set(urls.map(\.standardizedFileURL))
                        let indexes = self.visible.indices.filter { selected.contains(self.visible[$0].url.standardizedFileURL) }
                        self.table.selectRowIndexes(IndexSet(indexes), byExtendingSelection: false)
                        self.icons.collection.selectionIndexPaths = Set(indexes.map { IndexPath(item: $0, section: 0) })
                        if let first = indexes.first {
                            self.table.scrollRowToVisible(first)
                            self.icons.scrollToItem(first)
                        }
                        self.updateStatus()
                    }
                    self.onSessionChanged?()
                case .failure(let error):
                    self.pendingRestore = nil
                    self.path.stringValue = BrowserLocation.path(self.current)
                    self.updateStatus()
                    self.show(error)
                }
            }
        }
    }
    @objc private func reloadObservedFolderOnActivation() {
        reloadObservedFolder(onlyIfChanged: false)
    }
    private func reloadObservedFolder(onlyIfChanged: Bool) {
        guard !busy else { return }
        if inlineRename.isEditing { pendingObservedReload = true; return }
        let url = current, version = request, showHidden = showHidden
        queue.async {
            let result = Result { try url == TrashStore.location ? self.trashStore.contents(showHidden: showHidden) : FileSystem.contents(of: url, showHidden: showHidden) }
            DispatchQueue.main.async {
                guard self.request == version, self.current == url, !self.busy else { return }
                if self.inlineRename.isEditing { self.pendingObservedReload = true; return }
                guard case .success(let entries) = result else { return }
                if onlyIfChanged, !self.isSearching {
                    let nextVisible = FileSystem.sorted(entries, by: self.sortKey, ascending: self.ascending, foldersFirst: self.folderView.foldersFirst)
                    if nextVisible == self.visible {
                        self.sidebar.reload()
                        return
                    }
                }
                let selected = Set(self.selection.map(\.url))
                self.entries = entries
                SameNameDefaults.shared.adopt(entries.map(\.url))
                if self.isSearching { self.sidebar.reload(); return }
                let savedScroll = self.pendingRestore == nil && !self.isSearching ? self.currentScrollPosition() : nil
                self.applyFilter()
                if let savedScroll { self.applyScrollPosition(savedScroll, to: self.activeScroll) }
                let indexes = self.visible.indices.filter { selected.contains(self.visible[$0].url) }
                self.table.selectRowIndexes(IndexSet(indexes), byExtendingSelection: false)
                self.icons.collection.selectionIndexPaths = Set(indexes.map { IndexPath(item: $0, section: 0) })
                self.updateStatus()
                self.sidebar.reload()
            }
        }
    }
    private func applyFilter() {
        inlineRename.cancel(restoreFocus: false)
        cancelPendingSlowClick()
        updateFilePanePresentation()
        if isSearching {
            let roots = current == TrashStore.location ? trashStore.directories : [current]
            indexedSearch.start(text: search.stringValue, roots: roots, showHidden: showHidden) { [weak self] matches, state in
                guard let self, self.isSearching else { return }
                self.searchEntries = matches; self.searchState = state
                self.renderSearchResults()
            }
            return
        }
        indexedSearch.cancel(); searchEntries = []
        visible = FileSystem.sorted(entries, by: sortKey, ascending: ascending, foldersFirst: folderView.foldersFirst)
        table.reloadData(); icons.reload(visible); updateStatus()
    }
    private func renderSearchResults() {
        let selected = Set(selection.map(\.url))
        let sort = table.sortDescriptors.first
        if sort?.key == "path" {
            visible = searchEntries.sorted {
                let order = $0.url.path.localizedStandardCompare($1.url.path)
                return sort?.ascending == false ? order == .orderedDescending : order == .orderedAscending
            }
        } else {
            visible = FileSystem.sorted(searchEntries, by: FileSort(rawValue: sort?.key ?? "") ?? sortKey, ascending: sort?.ascending ?? ascending, foldersFirst: folderView.foldersFirst)
        }
        table.reloadData()
        table.selectRowIndexes(IndexSet(visible.indices.filter { selected.contains(visible[$0].url) }), byExtendingSelection: false)
        updateStatus()
        if searchState != .gathering { applyPendingRestore() }
    }
    private func updateStatus() {
        let count = visible.count, selected = selection
        var selectionStatus = selected.isEmpty ? "" : " · \(selected.count) selected"
        if !selected.isEmpty && selected.allSatisfy({ !$0.isDirectory }) {
            let size = selected.reduce(Int64(0)) { $0 + $1.size }
            selectionStatus += " · " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        if isSearching {
            let progress = searchState == .gathering ? "Searching Spotlight…" : searchState == .unavailable ? "Spotlight search is unavailable" : "Spotlight"
            status.stringValue = "\(count) results" + selectionStatus + " · \(progress) · Folder and subfolders · Excluded locations are not searched"
            updateFavoriteButton()
            return
        }
        status.stringValue = "\(count) items" + selectionStatus + "    ·    \(BrowserLocation.path(current))" + (showHidden ? "    ·    Hidden files visible" : "")
        updateFavoriteButton()
    }
    func controlTextDidChange(_ obj: Notification) {
        let wasSearching = !folderView.filter.isEmpty
        if !wasSearching && isSearching, let loadedFolder = viewFolder, pendingRestore == nil {
            let source = folderView.mode == .details ? files : icons.scroll
            tabs.current.rememberScroll(scrollPosition(of: source, mode: folderView.mode), for: loadedFolder)
        }
        folderView.filter = search.stringValue; saveView(); applyView(folderView); applyFilter()
        if wasSearching && !isSearching {
            restoreFolderScroll(for: current)
        } else if !wasSearching && isSearching {
            applyScrollPosition(.zero, to: files)
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        FileRowView(alternate: row % 2 == 1)
    }
    func tableViewSelectionDidChange(_ notification: Notification) { cancelPendingSlowClick(); updateStatus() }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !restoringView else { return }
        if isSearching { renderSearchResults(); return }
        guard let sort = tableView.sortDescriptors.first, let key = sort.key, let value = FileSort(rawValue: key) else { return }
        sortKey = value; ascending = sort.ascending; saveView(); applyFilter()
    }
    func tableViewColumnDidResize(_ notification: Notification) {
        // Window resizes also resize columns; only a column the user drags makes this folder's view its own.
        guard table.headerView?.resizedColumn ?? -1 >= 0 else { return }
        saveColumnLayout()
    }
    func tableViewColumnDidMove(_ notification: Notification) { saveColumnLayout() }
    private func saveColumnLayout() {
        guard !restoringView, !isSearching else { return }
        folderView.columnWidths = Dictionary(uniqueKeysWithValues: table.tableColumns.map { ($0.identifier.rawValue, Double($0.width)) })
        folderView.columnOrder = table.tableColumns.map { $0.identifier.rawValue }
        saveView()
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !restoringLayout, sidebar.scroll.frame.width >= 170 else { return }
        UserDefaults.standard.set(sidebar.scroll.frame.width, forKey: statePrefix + "sidebarWidth")
    }
    private func applyView(_ view: FolderViewPreferences) {
        restoringView = true
        defer { restoringView = false }
        folderView = view
        viewFolder = current
        updateDefaultButtons()
        updateSortControls()
        viewToggle.selectedSegment = view.mode == .icons ? 0 : view.mode == .list ? 1 : 2
        if search.stringValue != view.filter { search.stringValue = view.filter }
        updateHiddenControls()
        configureTableColumns()
        table.sortDescriptors = [NSSortDescriptor(key: view.sort.rawValue, ascending: view.ascending)]
        for (target, id) in (isSearching ? [] : view.columnOrder).enumerated() {
            let index = table.column(withIdentifier: .init(id))
            if index >= 0 && index != target && target < table.tableColumns.count { table.moveColumn(index, toColumn: target) }
        }
        for column in table.tableColumns where !isSearching {
            column.width = max(70, view.columnWidths[column.identifier.rawValue] ?? defaultColumnWidth(column.identifier.rawValue))
        }
        icons.iconSize = min(160, max(32, view.iconSize))
        let spacing = view.mode == .list ? view.listSpacing ?? FolderViewPreferences.defaultListSpacing : view.iconSpacing ?? FolderViewPreferences.defaultIconSpacing
        icons.iconSpacing = min(40, max(0, spacing))
        icons.currentFolder = current
        iconSlider.doubleValue = Double(icons.iconSize)
        spacingSlider.doubleValue = Double(icons.iconSpacing)
        updateFilePanePresentation()
        updateAncestorPathBar()
    }
    private func configureTableColumns() {
        let definitions: [(String, String, Double)] = isSearching
            ? [("name", "Name", 300), ("path", "Full Path", 600)]
            : [("name", "Name", 350)] + (current == TrashStore.location ? [("deleted", "Date Deleted", 170)] : [])
                + [("modified", "Date modified", 170), ("kind", "Kind", 140), ("size", "Size", 120)]
        guard Set(table.tableColumns.map { $0.identifier.rawValue }) != Set(definitions.map { $0.0 }) else { return }
        let wasRestoring = restoringView; restoringView = true
        defer { restoringView = wasRestoring }
        table.tableColumns.forEach { table.removeTableColumn($0) }
        for (key, title, width) in definitions {
            let column = NSTableColumn(identifier: .init(key)); column.title = title; column.width = width; column.minWidth = 70
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            table.addTableColumn(column)
        }
        table.sortDescriptors = [NSSortDescriptor(key: sortKey.rawValue, ascending: ascending)]
        table.setAccessibilityLabel(isSearching ? "Search results" : "Folder contents")
    }
    private func updateFilePanePresentation() {
        inlineRename.cancel(restoreFocus: false)
        cancelPendingSlowClick()
        configureTableColumns()
        files.isHidden = !isSearching && folderView.mode != .details
        icons.scroll.isHidden = isSearching || folderView.mode == .details
        icons.isListView = folderView.mode == .list
        viewToggle.isEnabled = !isSearching
        viewToggle.selectedSegment = isSearching ? 2 : folderView.mode == .icons ? 0 : folderView.mode == .list ? 1 : 2
        updateSizeSliderVisibility()
    }
    private func defaultColumnWidth(_ key: String) -> Double {
        ["name": 350, "deleted": 170, "modified": 170, "kind": 140, "size": 120][key] ?? 100
    }
    private func updateSizeSliderVisibility() {
        iconSlider.isHidden = isSearching || folderView.mode != .icons
        spacingSlider.isHidden = isSearching || folderView.mode == .details
        iconWell.isHidden = iconSlider.isHidden; spacingWell.isHidden = spacingSlider.isHidden
        updateToolbarDensity()
    }
    private func saveView() {
        guard !restoringView, let viewFolder else { return }
        viewStore.save(folderView, for: viewFolder)
        updateDefaultButtons()
    }
    private static func sortTitle(_ key: FileSort) -> String {
        switch key {
        case .name: return "Name"
        case .deleted: return "Deleted"
        case .modified: return "Date"
        case .size: return "Size"
        case .kind: return "Kind"
        }
    }
    /// One-click sort chips; only the Trash has Date Deleted.
    private func updateSortControls() {
        guard sortDirectionButton != nil else { return }  // The toolbar isn't built yet.
        let keys: [FileSort] = [.name] + (current == TrashStore.location ? [.deleted] : []) + [.modified, .size, .kind]
        if keys != sortKeys {
            sortKeys = keys
            sortChips.forEach { $0.removeFromSuperview() }
            sortChips = keys.map { key in
                let chip = SortChipButton(title: Self.sortTitle(key), target: self, action: #selector(changeSortChip(_:)))
                chip.setAccessibilityLabel("Sort by \(Self.sortTitle(key).lowercased())")
                ToolbarHelp.install(on: chip, text: "Sort by \(Self.sortTitle(key).lowercased()). Click again to reverse the order.")
                return chip
            }
            sortTrack.setViews(sortChips + [sortDirectionButton].compactMap { $0 }, in: .leading)
        }
        for (chip, key) in zip(sortChips, keys) { chip.isSelected = key == sortKey }
        if let direction = sortDirectionButton {
            let text = ascending ? "Ascending — click for descending" : "Descending — click for ascending"
            direction.image = NSImage(systemSymbolName: ascending ? "arrow.up" : "arrow.down", accessibilityDescription: text)
            direction.needsDisplay = true
            direction.setAccessibilityLabel(ascending ? "Sort ascending" : "Sort descending")
            ToolbarHelp.update(on: direction, text: text)
        }
        foldersFirstButton?.state = folderView.foldersFirst ? .on : .off
        updateToolbarDensity()
    }
    /// Default and Reset only matter when this folder has its own view or hidden-file choice.
    private func updateDefaultButtons() {
        let custom = viewStore.hasOverride(for: current) || hiddenFiles.hasOverride(for: current)
        resetViewButton?.isEnabled = custom
    }
    /// Making a folder's view the default is rare, so it sits behind the chevron beside Reset.
    @objc private func showFolderViewOptions(_ sender: NSButton) {
        let menu = NSMenu(); menu.autoenablesItems = false
        let custom = viewStore.hasOverride(for: current) || hiddenFiles.hasOverride(for: current)
        let item = menu.addItem(withTitle: "Use This Folder's View as the Default", action: #selector(makeViewDefault), keyEquivalent: "")
        item.target = self; item.isEnabled = custom
        if !custom { menu.addItem(withTitle: "This folder already uses the default view", action: nil, keyEquivalent: "").isEnabled = false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4), in: sender)
    }
    @objc private func changeViewSegment(_ sender: NSSegmentedControl) {
        let mode: FolderViewMode = sender.selectedSegment == 0 ? .icons : sender.selectedSegment == 1 ? .list : .details
        let changed = mode != folderView.mode
        folderView.mode = mode; saveView(); applyView(folderView)
        if changed { applyScrollPosition(.zero, to: activeScroll) }
        window?.makeFirstResponder(mode == .details ? table : icons.collection)
    }
    @objc private func iconSizeChanged() {
        folderView.iconSize = iconSlider.doubleValue
        icons.iconSize = iconSlider.doubleValue; saveView()
    }
    @objc private func iconSpacingChanged() {
        let spacing = spacingSlider.doubleValue
        if folderView.mode == .list { folderView.listSpacing = spacing }
        else { folderView.iconSpacing = spacing }
        icons.iconSpacing = spacing
        saveView()
    }
    @objc private func makeViewDefault() {
        var defaults = folderView; defaults.filter = ""
        let shows = showHidden
        viewStore.makeDefault(defaults)
        // This folder now follows the default it just set, so Default and Reset dim.
        if current != TrashStore.location { viewStore.restoreDefault(for: current) }
        hiddenFiles.useDefault(for: current)
        hiddenFiles.defaultShowsHidden = shows
        updateDefaultButtons()
        status.stringValue = "This folder's view is now the default for folders without their own settings."
    }
    @objc private func restoreViewDefault() {
        viewStore.restoreDefault(for: current)
        hiddenFiles.useDefault(for: current)
        navigate(current)
    }
    @objc private func changeSortChip(_ sender: SortChipButton) {
        guard let index = sortChips.firstIndex(where: { $0 === sender }), sortKeys.indices.contains(index) else { return }
        let key = sortKeys[index]
        // Clicking the selected chip again reverses the order, like a column header.
        if key == sortKey { ascending.toggle() } else { sortKey = key }
        saveView(); applyView(folderView); applyFilter()
    }
    @objc private func toggleSortDirection() { ascending.toggle(); saveView(); applyView(folderView); applyFilter() }
    @objc private func toggleFoldersFirst() { folderView.foldersFirst.toggle(); saveView(); updateSortControls(); applyFilter() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = visible[row]
        let key = tableColumn!.identifier.rawValue
        let cell = NSTableCellView()
        let label = FileNameLabel(labelWithString: "")
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.textColor = entry.isHidden ? .secondaryLabelColor : .labelColor
        switch key {
        case "name": label.stringValue = entry.name
        case "modified": label.stringValue = dateFormatter.string(from: entry.modified)
        case "deleted": label.stringValue = entry.deleted.map(dateFormatter.string(from:)) ?? "—"
        case "kind": label.stringValue = entry.kind
        case "path": label.stringValue = entry.url.path; label.toolTip = entry.url.path
        default:
            label.stringValue = entry.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
            label.alignment = .right
        }
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label); cell.textField = label
        var inset: CGFloat = 8
        if key == "name" {
            let icon = FilePreviewImageView()
            let iconSize: CGFloat = 19
            icon.configure(for: entry, size: iconSize, scale: tableView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            NSLayoutConstraint.activate([icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor), icon.widthAnchor.constraint(equalToConstant: iconSize), icon.heightAnchor.constraint(equalToConstant: iconSize)])
            inset = 35
        }
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: inset), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }
    private var selection: [FileEntry] {
        let indexes = !isSearching && folderView.mode != .details ? icons.collection.selectionIndexPaths.map(\.item).sorted() : Array(table.selectedRowIndexes)
        return indexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
    }
    @objc private func updateIndicatorChanged() {
        let available = AppUpdater.shared.state.hasUpdate
        updateBadge.isHidden = !available
        settingsButton?.setAccessibilityLabel(available ? "Settings — update available" : "Settings")
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let groups: [[MenuAction]]
        if isTrashBrowsing {
            groups = [selection.isEmpty ? [("Clear Trash…", #selector(clearTrash), nil), ("Refresh", #selector(refresh), nil)] : [("Open", #selector(openSelection), nil), ("Get Info", #selector(getInfo), nil), ("Restore", #selector(restoreTrashSelection), nil), ("Copy", #selector(copyFiles), nil), ("Copy Path", #selector(copyPath), nil), ("Reveal in Finder", #selector(reveal), nil)]]
        } else if selection.isEmpty {
            groups = [[("New Folder…", #selector(newFolder), nil), ("New File…", #selector(newFile), nil), ("Paste", #selector(pasteFiles), nil), ("Refresh", #selector(refresh), nil)]]
        } else {
            groups = itemMenuGroups
        }
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for (title, action, symbol) in group {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self; item.isEnabled = !busy
                item.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                if action == #selector(rename) { item.isEnabled = !busy && selection.count == 1 }
                if action == #selector(pasteFiles) {
                    item.isEnabled = !busy && NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                }
            }
        }
        if !isTrashBrowsing, !busy, selection.count == 1,
           let entry = selection.first, !entry.isDirectory,
           let openIndex = menu.items.firstIndex(where: { $0.title == "Open" }) {
            let item = openWithMenu.makeMenuItem(for: entry.url, defaultApplication: DefaultApplication.application(for: entry.url)) { [weak self] fileURL, applicationURL, makeDefault in
                self?.open(fileURL, with: applicationURL, makeDefault: makeDefault)
            }
            menu.insertItem(item, at: openIndex + 1)
        }
        if !isTrashBrowsing, selection.isEmpty {
            TerminalLauncher.shared.appendItem(to: menu, folder: current)
        }
        if !isTrashBrowsing, selection.count == 1, let entry = selection.first, entry.isDirectory {
            menu.addItem(.separator())
            sidebar.appendContextItems(to: menu, for: entry.url)
        }
    }
    /// A menu command: title, action, and the SF Symbol drawn beside it.
    private typealias MenuAction = (title: String, action: Selector, symbol: String?)
    /// The menu for selected items, in Finder's order, groups and icons, without the Finder features
    /// Explorer doesn't have (Quick Look, Share, Tags, Quick Actions). Its last group has no icons,
    /// like Finder's, and folders add their terminal and favorite commands after it.
    private var itemMenuGroups: [[MenuAction]] {
        let compress = selection.count == 1 ? "Compress “\(selection[0].name)”" : "Compress \(selection.count) Items"
        // The ellipsis promises a question, so it shows only while Move to Trash asks first.
        let trash = ConfirmationPreference.moveToTrash.isEnabled ? "Move to Trash…" : "Move to Trash"
        return [
            [("Open", #selector(openSelection), "arrow.up.forward.square")],
            [(trash, #selector(self.trash), "trash")],
            [("Get Info", #selector(getInfo), "info.circle"), ("Rename", #selector(rename), "pencil"),
             (compress, #selector(self.compress), "doc.zipper"), ("Duplicate", #selector(duplicate), "plus.square.on.square"),
             ("Make Alias", #selector(makeAlias), "square.dashed"), ("Permissions…", #selector(editPermissions), "lock")],
            [("Copy", #selector(copyFiles), "doc.on.doc"), ("Cut", #selector(cutFiles), "scissors"), ("Copy Path", #selector(copyPath), "link")],
            [("Reveal in Finder", #selector(reveal), nil)]
        ]
    }
    @objc private func compress() {
        guard !isTrashBrowsing else { return }
        let urls = selection.map(\.url)
        guard let first = urls.first else { return }
        let log = FileUndo.Log()
        performFileOperation(undo: ("Compress", log)) { log.add(.created(try FileSystem.compress(urls, into: first.deletingLastPathComponent()))) }
    }
    @objc private func makeAlias() {
        guard !isTrashBrowsing else { return }
        let urls = selection.map(\.url)
        guard !urls.isEmpty else { return }
        let log = FileUndo.Log()
        performFileOperation(undo: ("Make Alias", log)) { for url in urls { log.add(.created(try FileSystem.makeAlias(url))) } }
    }
    @objc private func pathEntered() {
        if ["trash", TrashStore.location.absoluteString].contains(path.stringValue.lowercased()) { navigate(TrashStore.location) }
        else { navigate(FileSystem.resolve(path.stringValue, relativeTo: current.isFileURL ? current : FileManager.default.homeDirectoryForCurrentUser)) }
    }
    @objc private func goBack() {
        var next = history
        if let url = next.back() { navigate(url, record: false, historyOnSuccess: next) }
    }
    @objc private func goForward() {
        var next = history
        if let url = next.forward() { navigate(url, record: false, historyOnSuccess: next) }
    }
    @objc private func goUp() {
        if let parent = parentLocation { navigate(parent) }
    }
    @objc private func refresh() { sidebar.reload(); navigate(current) }
    @objc private func toggleHidden() {
        hiddenFiles.defaultShowsHidden.toggle()
    }
    @objc private func toggleFolderHidden() { hiddenFiles.set(!showHidden, for: current) }
    private func updateHiddenControls() {
        folderHidden.state = showHidden ? .on : .off
        let action = showHidden ? "Hide hidden files in this folder" : "Show hidden files in this folder"
        folderHidden.setAccessibilityLabel(action)
        ToolbarHelp.update(on: folderHidden, text: action + ". ⌘⇧. changes the default for all folders.")
        updateDefaultButtons()
    }
    @objc private func hiddenFilesChanged(_ notification: Notification) {
        if let folder = notification.userInfo?["folder"] as? URL {
            let same = folder.isFileURL && current.isFileURL ? folder.standardizedFileURL.path == current.standardizedFileURL.path : folder == current
            if !same { return }
        }
        updateHiddenControls(); navigate(current, record: false)
    }
    private var selectedFavoriteFolder: URL? {
        guard !isTrashBrowsing, selection.count == 1, let entry = selection.first, entry.isDirectory else { return nil }
        return entry.url
    }
    private func updateFavoriteButton() {
        guard let button = favoriteButton else { return }
        let folder = selectedFavoriteFolder
        let saved = folder.map { sidebar.isFavorite($0) } ?? false
        button.isEnabled = folder != nil
        button.state = saved ? .on : .off
        let description = saved ? "Remove selected folder from Favorites" : "Add selected folder to Favorites"
        button.setAccessibilityLabel(description)
        ToolbarHelp.update(on: button, text: description)
    }
    @objc private func toggleSelectedFavorite() {
        if let folder = selectedFavoriteFolder { sidebar.toggleFavorite(folder) }
    }
    @objc private func volumesChanged(_ notification: Notification) {
        sidebar.reload()
        if let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
           notification.name == NSWorkspace.didUnmountNotification, isInside(url) {
            navigate(FileManager.default.homeDirectoryForCurrentUser)
        } else { navigate(current) }
    }
    private func isInside(_ volume: URL) -> Bool {
        current.path == volume.path || current.path.hasPrefix(volume.path + "/")
    }
    private func unmount(_ url: URL) {
        guard !busy else { return }
        busy = true; request += 1
        status.stringValue = "Unmounting \(url.lastPathComponent)…"
        queue.async {
            let result = Result { try NSWorkspace.shared.unmountAndEjectDevice(at: url) }
            DispatchQueue.main.async {
                self.busy = false
                self.sidebar.reload()
                if case .failure(let error) = result { self.updateStatus(); self.show(error); return }
                self.navigate(self.isInside(url) ? FileManager.default.homeDirectoryForCurrentUser : self.current)
            }
        }
    }
    @objc private func openSelection() {
        let selected = selection
        for entry in selected {
            if entry.isBrowsableFolder {
                if selected.count == 1 { navigate(entry.url) }
            } else {
                NSWorkspace.shared.open(entry.url)
            }
        }
    }
    @objc private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selection.isEmpty ? current.path : selection.map { $0.url.path }.joined(separator: "\n"), forType: .string)
    }
    private func showInfo(for urls: [URL]) {
        for url in urls { infoPresenter.show(url, relativeTo: window) }
    }
    @objc private func getInfo() {
        if window?.firstResponder === sidebar.outline,
           let node = sidebar.outline.item(atRow: sidebar.outline.selectedRow) as? FolderNode, let url = node.url {
            if url != TrashStore.location { showInfo(for: [url]) }
        } else { showInfo(for: selection.map(\.url)) }
    }
    @objc private func duplicate() {
        guard !isTrashBrowsing else { return }
        let urls = selection.map(\.url)
        guard !urls.isEmpty else { return }
        let log = FileUndo.Log()
        performFileOperation(undo: ("Duplicate", log), initialStatus: "Copying…") { reportStatus in
            try self.copyItemsWithProgress(sources: urls, reportStatus: reportStatus) { index, onProgress in
                log.add(.created(try FileSystem.duplicate(urls[index], onProgress: onProgress)))
            }
        }
    }
    @objc private func reveal() { NSWorkspace.shared.activateFileViewerSelecting(selection.isEmpty ? [current] : selection.map(\.url)) }
    @objc private func copyFiles() {
        let urls = selection.map { $0.url as NSURL }
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects(urls)
    }
    @objc private func cutFiles() {
        guard !selection.isEmpty else { return }
        copyFiles()
        NSPasteboard.general.setString("true", forType: FileTransfer.moveType)
        status.stringValue = "\(selection.count) items ready to move. Paste in the destination folder."
    }
    @objc private func pasteFiles() {
        guard let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return }
        let destination = current, clipboardVersion = NSPasteboard.general.changeCount
        let moving = NSPasteboard.general.string(forType: FileTransfer.moveType) == "true"
        guard !busy else { return }
        resolveNameConflicts(urls, into: destination) { plan in
            var remaining = plan.map(\.source)
            let log = FileUndo.Log()
            let showCopyProgress = !moving && destination != TrashStore.location
            self.performFileOperation(
                undo: (Self.transferName(into: destination, move: moving), log),
                initialStatus: showCopyProgress ? "Copying…" : "Working…",
                onCompletion: { _ in
                    guard moving, NSPasteboard.general.changeCount == clipboardVersion else { return }
                    NSPasteboard.general.clearContents()
                    if !remaining.isEmpty {
                        NSPasteboard.general.writeObjects(remaining.map { $0 as NSURL })
                        NSPasteboard.general.setString("true", forType: FileTransfer.moveType)
                    }
                }
            ) { reportStatus in
                if showCopyProgress {
                    try self.copyItemsWithProgress(sources: plan.map(\.source), reportStatus: reportStatus) { index, onProgress in
                        let (source, conflict) = plan[index]
                        try self.transferOne(source, into: destination, move: false, conflict: conflict, log: log, onProgress: onProgress)
                        remaining.removeFirst()
                    }
                } else {
                    for (source, conflict) in plan {
                        try self.transferOne(source, into: destination, move: moving, conflict: conflict, log: log)
                        remaining.removeFirst()
                    }
                }
            }
        }
    }
    private func transfer(_ urls: [URL], into destination: URL, move: Bool) {
        guard !busy else { return }
        resolveNameConflicts(urls, into: destination) { plan in
            let log = FileUndo.Log()
            let showCopyProgress = !move && destination != TrashStore.location
            self.performFileOperation(
                undo: (Self.transferName(into: destination, move: move), log),
                initialStatus: showCopyProgress ? "Copying…" : "Working…"
            ) { reportStatus in
                if showCopyProgress {
                    try self.copyItemsWithProgress(sources: plan.map(\.source), reportStatus: reportStatus) { index, onProgress in
                        let (url, conflict) = plan[index]
                        try self.transferOne(url, into: destination, move: false, conflict: conflict, log: log, onProgress: onProgress)
                    }
                } else {
                    for (url, conflict) in plan { try self.transferOne(url, into: destination, move: move, conflict: conflict, log: log) }
                }
            }
        }
    }
    private static func transferName(into destination: URL, move: Bool) -> String {
        destination == TrashStore.location ? "Move to Trash" : move ? "Move" : "Copy"
    }
    private func copyItemsWithProgress(sources: [URL], reportStatus: @escaping (String) -> Void,
                                       copyOne: (Int, @escaping (Int64) -> Void) throws -> Void) throws {
        let sizes = sources.map { FileSystem.totalBytes(of: $0) }
        let total = sizes.reduce(Int64(0), +)
        var lastReportTime: CFAbsoluteTime = 0
        var lastText = ""
        func emit(_ copied: Int64, force: Bool = false) {
            let now = CFAbsoluteTimeGetCurrent()
            guard force || copied >= total || now - lastReportTime >= 0.05 else { return }
            let text = FileSystem.copyProgressText(copied: copied, total: total)
            guard force || text != lastText else { return }
            lastReportTime = now
            lastText = text
            reportStatus(text)
        }
        emit(0, force: true)
        var completed: Int64 = 0
        for index in sources.indices {
            try copyOne(index) { itemCopied in emit(completed + itemCopied) }
            completed += sizes[index]
            emit(completed, force: completed >= total)
        }
    }
    private func transferOne(_ url: URL, into destination: URL, move: Bool, conflict: NameConflict, log: FileUndo.Log,
                             onProgress: ((Int64) -> Void)? = nil) throws {
        if destination == TrashStore.location {
            log.add(.trashed(original: url, inTrash: try trashActions.moveToTrash(url)))
            return
        }
        // A replaced item goes to the Trash first, so undoing puts the new item back, then the old one.
        let final = try FileSystem.transfer(url, into: destination, move: move, conflict: conflict, trash: { replaced in
            log.add(.trashed(original: replaced, inTrash: try self.trashStore.trash(replaced)))
        }, onProgress: onProgress)
        log.add(move ? .moved(from: url, to: final) : .created(final))
    }
    /// Asks, like Finder, what to do with each name already in the destination. Skipped items are left out
    /// of the plan, and Stop cancels the whole operation.
    func resolveNameConflicts(_ urls: [URL], into destination: URL, then proceed: @escaping ([(source: URL, conflict: NameConflict)]) -> Void) {
        let clashes = destination == TrashStore.location ? [] : urls.filter { url in
            let target = destination.appendingPathComponent(url.lastPathComponent)
            return FileSystem.itemExists(target) && target.resolvingSymlinksInPath().path != url.resolvingSymlinksInPath().path
        }
        guard !clashes.isEmpty, let window else { proceed(urls.map { ($0, .fail) }); return }
        var choices: [URL: NameConflict?] = [:]
        func ask(_ index: Int) {
            guard index < clashes.count else {
                proceed(urls.compactMap { url in
                    guard let choice = choices[url] else { return (url, .fail) }
                    return choice.map { (url, $0) }
                })
                return
            }
            let url = clashes[index]
            let alert = NSAlert()
            alert.messageText = "An item named “\(url.lastPathComponent)” already exists in “\(destination.lastPathComponent)”."
            alert.informativeText = "Replacing it moves the existing item to the Trash."
            for title in ["Replace", "Keep Both"] + (clashes.count > 1 ? ["Skip"] : []) + ["Stop"] { alert.addButton(withTitle: title) }
            if index < clashes.count - 1 {
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Apply to All"
            }
            alert.beginGlassSheetModal(for: window) { response in
                let button = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                let choice: NameConflict?
                switch alert.buttons.indices.contains(button) ? alert.buttons[button].title : "Stop" {
                case "Replace": choice = .replace
                case "Keep Both": choice = .keepBoth
                case "Skip": choice = nil
                default: return
                }
                let applyToAll = alert.suppressionButton?.state == .on
                for clash in clashes[index...(applyToAll ? clashes.count - 1 : index)] { choices[clash] = .some(choice) }
                ask(applyToAll ? clashes.count : index + 1)
            }
        }
        ask(0)
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? { visible[row].url as NSURL }
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        table.slowClickRename.markDragStarted()
    }
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let target = visible.indices.contains(row) && visible[row].isDirectory ? row : -1
        tableView.setDropRow(target, dropOperation: .on)
        return busy ? [] : FileTransfer.dragOperation(info)
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let destination = visible.indices.contains(row) && visible[row].isDirectory ? visible[row].url : current
        return FileTransfer.accept(info, destination: destination) { [weak self] urls, destination, move in self?.transfer(urls, into: destination, move: move) }
    }
    @objc private func newFolder() {
        guard !isTrashBrowsing else { return }
        prompt("New Folder", value: "New Folder", isDirectory: true, initialMode: 0o755) { name, mode in
            let destination = self.current.appendingPathComponent(name)
            let log = FileUndo.Log()
            self.performFileOperation(undo: ("New Folder", log)) {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                log.add(.created(destination))
                try FileSystem.setPermissions(mode, for: destination)
            }
        }
    }
    @objc private func newFile() {
        guard !isTrashBrowsing else { return }
        prompt("New File", value: "New File.txt", isDirectory: false, initialMode: 0o644) { name, mode in
            let destination = self.current.appendingPathComponent(name)
            let log = FileUndo.Log()
            self.performFileOperation(undo: ("New File", log)) {
                try Data().write(to: destination, options: .withoutOverwriting)
                log.add(.created(destination))
                try FileSystem.setPermissions(mode, for: destination)
            }
        }
    }
    @objc private func editPermissions() {
        let urls = selection.map(\.url)
        guard !urls.isEmpty, let window else { return }
        do {
            let panel = try PermissionsController(urls: urls)
            permissionsPanel = panel
            panel.onApply = { [weak self] mode in
                self?.performFileOperation { for url in urls { try FileSystem.setPermissions(mode, for: url) } }
            }
            panel.present(on: window)
        } catch { show(error) }
    }
    private func cancelPendingSlowClick() {
        table.slowClickRename.cancel()
        icons.collection.slowClickRename.cancel()
    }
    @objc private func rename() {
        guard !isTrashBrowsing, !busy else { return }
        let index: Int? = (!isSearching && folderView.mode != .details)
            ? (icons.collection.selectionIndexPaths.count == 1 ? icons.collection.selectionIndexPaths.first?.item : nil)
            : (table.selectedRowIndexes.count == 1 ? table.selectedRowIndexes.first : nil)
        guard let index else { return }
        beginInlineRename(at: index)
    }
    private func beginInlineRename(at index: Int) {
        guard !isTrashBrowsing, !busy, visible.indices.contains(index) else { return }
        cancelPendingSlowClick()
        let entry = visible[index]
        let finishCancel: () -> Void = { [weak self] in
            guard let self, self.pendingObservedReload else { return }
            self.pendingObservedReload = false
            self.reloadObservedFolder(onlyIfChanged: true)
        }
        if isSearching || folderView.mode == .details {
            table.scrollRowToVisible(index)
            table.layoutSubtreeIfNeeded()
            let col = table.column(withIdentifier: .init("name"))
            guard col >= 0,
                  let cell = table.view(atColumn: col, row: index, makeIfNecessary: true) as? NSTableCellView,
                  let label = cell.textField else { return }
            let columnRect = table.rect(ofColumn: col)
            inlineRename.begin(
                entry: entry, label: label, container: table, pane: table,
                presentation: .details(columnMaxX: columnRect.maxX),
                onCommit: { [weak self] name in self?.commitRename(entry, to: name) },
                onCancel: finishCancel
            )
        } else {
            icons.scrollToItem(index)
            icons.collection.layoutSubtreeIfNeeded()
            guard let item = icons.collection.item(at: IndexPath(item: index, section: 0)),
                  let label = item.textField else { return }
            let presentation: InlineRenameController.Presentation = folderView.mode == .list
                ? .list : .icons(itemWidth: item.view.frame.width)
            inlineRename.begin(
                entry: entry, label: label, container: icons.collection, pane: icons.collection,
                presentation: presentation,
                onCommit: { [weak self] name in self?.commitRename(entry, to: name) },
                onCancel: finishCancel
            )
        }
    }
    private func commitRename(_ entry: FileEntry, to name: String) {
        guard validateItemName(name) else {
            if pendingObservedReload { pendingObservedReload = false; reloadObservedFolder(onlyIfChanged: true) }
            return
        }
        let destination = entry.url.deletingLastPathComponent().appendingPathComponent(name)
        guard destination != entry.url else {
            if pendingObservedReload { pendingObservedReload = false; reloadObservedFolder(onlyIfChanged: true) }
            return
        }
        pendingObservedReload = false
        let reselect = (!isSearching && (showHidden || !name.hasPrefix("."))) ? [destination] : []
        let log = FileUndo.Log()
        performFileOperation(undo: ("Rename", log), selecting: reselect) {
            try FileManager.default.moveItem(at: entry.url, to: destination)
            log.add(.moved(from: entry.url, to: destination))
        }
    }
    @objc private func trash() {
        if isTrashBrowsing { restoreTrashSelection(); return }
        let urls = selection.map(\.url)
        guard !urls.isEmpty, let window else { return }
        let moveToTrash = {
            let log = FileUndo.Log()
            self.performFileOperation(undo: ("Move to Trash", log)) {
                for url in urls { log.add(.trashed(original: url, inTrash: try self.trashActions.moveToTrash(url))) }
            }
        }
        guard ConfirmationPreference.moveToTrash.isEnabled else { moveToTrash(); return }
        let alert = NSAlert()
        alert.messageText = "Move \(urls.count) item\(urls.count == 1 ? "" : "s") to the Trash?"
        alert.informativeText = "You can restore these items from the Trash."
        alert.addButton(withTitle: "Move to Trash"); alert.addButton(withTitle: "Cancel")
        alert.beginGlassSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            moveToTrash()
        }
    }
    private func prompt(_ title: String, value: String, isDirectory: Bool, initialMode: UInt16, completion: @escaping (String, UInt16) -> Void) {
        guard let window, !busy else { return }
        let permissions = CreatePermissionsView(initialMode: initialMode, isDirectory: isDirectory)
        let alert = NSAlert(); alert.messageText = title
        let input = NSTextField(string: value); input.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        let fields = NSStackView(views: [input, permissions])
        fields.orientation = .vertical; fields.alignment = .leading; fields.spacing = 12
        input.widthAnchor.constraint(equalTo: permissions.widthAnchor).isActive = true
        fields.frame = NSRect(x: 0, y: 0, width: permissions.fittingSize.width, height: permissions.fittingSize.height + 36)
        alert.accessoryView = fields
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        permissions.onValidityChange = { [weak alert] in alert?.buttons.first?.isEnabled = $0 }
        alert.window.initialFirstResponder = input
        alert.beginGlassSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            guard let name = self.itemName(from: input) else { return }
            completion(name, permissions.mode)
        }
    }
    private func validateItemName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            show(NSError(domain: "Pathfind", code: 1, userInfo: [NSLocalizedDescriptionKey: "Enter a filename without a slash. ‘.’ and ‘..’ are reserved."]))
            return false
        }
        return true
    }
    private func itemName(from input: NSTextField) -> String? {
        let name = input.stringValue
        return validateItemName(name) ? name : nil
    }
    /// `undo` names the operation for Edit > Undo and collects its changes; whatever finished, even if
    /// a later item failed, becomes one undo step.
    private func performFileOperation(
        undo: (name: String, log: FileUndo.Log)? = nil,
        initialStatus: String = "Working…",
        selecting: [URL] = [],
        onCompletion: ((Error?) -> Void)? = nil,
        _ operation: @escaping () throws -> Void
    ) {
        performFileOperation(undo: undo, initialStatus: initialStatus, selecting: selecting, onCompletion: onCompletion) { _ in
            try operation()
        }
    }
    private func performFileOperation(
        undo: (name: String, log: FileUndo.Log)? = nil,
        initialStatus: String = "Working…",
        selecting: [URL] = [],
        onCompletion: ((Error?) -> Void)? = nil,
        _ operation: @escaping (@escaping (String) -> Void) throws -> Void
    ) {
        guard !busy else { return }
        busy = true; request += 1
        let version = request
        status.stringValue = initialStatus
        let reportStatus: (String) -> Void = { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.busy, self.request == version else { return }
                self.status.stringValue = text
            }
        }
        queue.async {
            let result = Result { try operation(reportStatus) }
            DispatchQueue.main.async {
                self.busy = false
                if let undo { FileUndo.shared.record(undo.log.changes, name: undo.name) }
                let error: Error?
                switch result { case .failure(let failure): error = failure; case .success: error = nil }
                onCompletion?(error)
                if error == nil && !selecting.isEmpty {
                    self.sidebar.reload()
                    self.navigate(self.current, selecting: selecting)
                } else {
                    self.refresh()
                }
                NotificationCenter.default.post(name: .pathfindFilesChanged, object: self)
                if case .failure(let error) = result { self.show(error) }
            }
        }
    }
    /// Opens `fileURL` in the chosen app. When making it the default, the open waits until macOS has
    /// finished changing (or declined to change) the default, so the two never race.
    private func open(_ fileURL: URL, with applicationURL: URL, makeDefault: Bool) {
        let launch = { [weak self] in
            NSWorkspace.shared.open([fileURL], withApplicationAt: applicationURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                DispatchQueue.main.async { self?.show(error) }
            }
        }
        guard makeDefault else { launch(); return }
        let target = DefaultApplication.target(for: fileURL)
        let name = fileURL.lastPathComponent
        let app = FileManager.default.displayName(atPath: applicationURL.path).replacingOccurrences(of: ".app", with: "")
        let finished: (Error?) -> Void = { [weak self] error in
            guard let self else { return }
            if let error {
                if !Self.isCancellation(error) { self.show(error) }
            } else {
                let kind = target == .sameName ? "every \(name)"
                    : fileURL.pathExtension.isEmpty ? "files like \(name)" : ".\(fileURL.pathExtension) files"
                self.status.stringValue = target == .sameName ? "\(app) now opens \(kind). Finding other \(name) files…" : "\(app) now opens \(kind)."
                // Document icons come from the default app, so drop icons cached under the old one.
                FilePreviewImageView.clearCache()
                self.table.reloadData(); self.icons.refreshItems()
            }
            launch()
        }
        if target == .sameName {
            // macOS has no default for files with no extension, so the choice is saved on each one by name.
            SameNameDefaults.shared.set(applicationURL, for: fileURL, saved: finished) { [weak self] count in
                self?.status.stringValue = "\(app) now opens every \(name): \(count) other\(count == 1 ? "" : "s") in your home folder updated."
            }
        } else {
            NSWorkspace.shared.setDefaultApplication(at: applicationURL, toOpenContentTypeOfFileAt: fileURL) { error in
                DispatchQueue.main.async { finished(error) }
            }
        }
    }
    /// Declining macOS's confirmation comes back either as Cocoa's cancel or wrapped as `userCanceledErr`.
    private static func isCancellation(_ error: Error) -> Bool {
        let detail = error as NSError
        if detail.domain == NSCocoaErrorDomain && detail.code == NSUserCancelledError { return true }
        let underlying = detail.userInfo[NSUnderlyingErrorKey] as? NSError
        return underlying?.domain == NSOSStatusErrorDomain && underlying?.code == userCanceledErr
    }
    private func show(_ error: Error) {
        guard let window else { return }
        let alert = NSAlert(error: error)
        let detail = error as NSError
        if detail.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(detail.code) {
            alert.informativeText += "\n\nFor protected folders, macOS may require Explorer to have Full Disk Access in System Settings → Privacy & Security."
        }
        alert.beginGlassSheetModal(for: window)
    }
    func releaseInputFocusForHeaderClick(_ event: NSEvent) {
        guard let window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return }
        let inHeader = [topChrome, titlebarChrome].contains { $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) }
        guard inHeader else { return }
        var hit = window.contentView?.hitTest(event.locationInWindow)
        while let view = hit {
            if view is NSControl || view is NSTextView { return }
            hit = view.superview
        }
        pathCompletion?.dismiss()
        window.makeFirstResponder(nil)
    }
    private func handleKey(_ event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) { return handleCommand(event) }
        // ⌘Tab belongs to the system app switcher, so tabs cycle with ⌃Tab.
        if event.keyCode == 48, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control { nextTab(); return true }
        guard filePaneHasFocus else { return false }
        switch event.keyCode {
        case 36: openSelection()
        case 120: rename()
        default: return false
        }
        return true
    }
    private func handleCommand(_ event: NSEvent) -> Bool {
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let actions: [String: Selector] = ["l": #selector(focusPath), "[": #selector(goBack), "]": #selector(goForward), "r": #selector(refresh), "t": #selector(newTab), "w": #selector(closeActiveTab), "i": #selector(getInfo), "k": #selector(connectToServer), ",": #selector(showSettings)]
        let shifted: [String: Selector] = ["n": #selector(newFolder), ".": #selector(toggleHidden), ">": #selector(toggleHidden)]
        let action = event.modifierFlags.contains(.shift) ? shifted[key] ?? actions[key] : actions[key]
        if let action { perform(action); return true }
        if event.keyCode == 126 { goUp(); return true }
        guard filePaneHasFocus else { return false }
        return handleFileCommand(key: key, code: event.keyCode)
    }
    private func handleFileCommand(key: String, code: UInt16) -> Bool {
        switch key {
        case "c": copyFiles()
        case "x": cutFiles()
        case "v": pasteFiles()
        case "d": duplicate()
        default:
            guard code == 51 else { return false }
            trash()
        }
        return true
    }
    @objc private func focusPath() {
        window?.makeFirstResponder(path)
        path.selectText(nil)
    }
    @objc private func showSettings() {
        (NSApplication.shared.delegate as? SettingsPresenting)?.showSettings()
    }
    @objc private func connectToServer() {
        (NSApplication.shared.delegate as? ServerConnectionPresenting)?.connectToServer()
    }
    @objc private func windowResized() { updateToolbarDensity() }
    @objc private func appearanceChanged() {
        updateHiddenControls(); updateSortControls()
        guard let window, let root = window.contentView else { return }
        root.effectiveAppearance.performAsCurrentDrawingAppearance {
            BrowserTheme.paint(root, color: .clear)
            BrowserTheme.paint(topChrome, color: BrowserTheme.chrome)
            BrowserTheme.paint(titlebarChrome, color: BrowserTheme.titlebarTint.withAlphaComponent(BrowserTheme.titlebarOpacity))
            titlebarChrome.isHidden = !BrowserTheme.titlebarTintEnabled
            windowOutline.isHidden = !BrowserTheme.outlineEnabled
            windowOutline.needsDisplay = true
            let fieldColor = BrowserTheme.fieldTintEnabled ? BrowserTheme.fieldTint : BrowserTheme.shade(dark: 0.105, light: 0.955)
            path.backgroundColor = fieldColor
            search.backgroundColor = fieldColor
            fieldSurfaces.forEach(GlassControls.tintFieldSurface)
            GlassControls.apply(to: root, excluding: [tabStrip, ancestorPathBar])
            sidebar.outline.backgroundColor = .clear
            table.backgroundColor = .clear
            icons.collection.backgroundColors = [.clear]
            icons.scroll.drawsBackground = false
            table.needsDisplay = true; sidebar.outline.needsDisplay = true
            table.enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
            sidebar.outline.enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
        }
    }
    @objc private func newTab() {
        guard !busy else { return }
        rememberActiveTabState()
        tabs.open(current); activateTab()
    }
    private func selectTab(_ id: UUID) {
        guard !busy, id != tabs.activeID else { return }
        rememberActiveTabState()
        tabs.select(id); activateTab()
    }
    private func closeTab(_ id: UUID) {
        guard !busy else { return }
        rememberActiveTabState()
        if !tabs.close(id) { window?.performClose(nil); return }
        activateTab()
    }
    private func activateTab() {
        inlineRename.cancel(restoreFocus: false)
        cancelPendingSlowClick()
        request += 1
        entries = []; visible = []; viewFolder = nil; table.reloadData(); icons.reload([])
        onSessionChanged?(); tabStrip.update(tabs)
        restoreTabState()
        navigate(current, record: false)
    }
    @objc private func closeActiveTab() { closeTab(tabs.activeID) }
    @objc private func nextTab() {
        let next = (tabs.activeIndex + 1) % tabs.items.count
        selectTab(tabs.items[next].id)
    }
    private var filePaneHasFocus: Bool { window?.firstResponder === table || window?.firstResponder === icons.collection }
    @objc private func restoreTrashSelection() {
        guard let window, !busy else { return }
        let log = FileUndo.Log()
        trashActions.restore(selection.map(\.url), on: window, log: log) { [weak self] operation in self?.performFileOperation(undo: ("Restore", log), operation) }
    }
    @objc private func clearTrash() {
        guard let window, !busy else { return }
        trashActions.clear(on: window) { [weak self] operation in self?.performFileOperation(operation) }
    }
    func tab(_ id: UUID) -> BrowserTab? { (id == tabs.activeID ? sessionTabs : tabs).items.first { $0.id == id } }
    func receiveTab(_ tab: BrowserTab, before id: UUID?) {
        rememberActiveTabState()
        tabs.insert(tab, before: id); activateTab()
    }
    func reorderTab(_ id: UUID, before otherID: UUID?) {
        tabs.move(id, before: otherID); onSessionChanged?(); tabStrip.update(tabs)
    }
    func removeTransferredTab(_ id: UUID) {
        if tabs.close(id) { activateTab() } else { window?.close() }
    }
    @objc private func otherWindowChangedFiles(_ notification: Notification) {
        guard notification.object as? BrowserController !== self, !busy else { return }
        refresh()
    }
}

private final class FileRowView: AccentRowView {
    private let alternate: Bool
    init(alternate: Bool) { self.alternate = alternate; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func drawBackground(in dirtyRect: NSRect) {
        let opacity = BrowserTheme.frosted ? BrowserTheme.opacity : 1
        let color = alternate ? NSColor.black.withAlphaComponent(0.025 * opacity) : .clear
        color.setFill()
        dirtyRect.fill()
    }
}
