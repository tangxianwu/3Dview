import AppKit
import Metal
import UniformTypeIdentifiers

private final class DropBorder: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class DropView: NSView {
    var onOpen: (([URL]) -> Void)?
    var isTargeted = false {
        didSet {
            dropBorder.layer?.borderWidth = isTargeted ? 3 : 0
            dropBorder.layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
    }
    private let dropBorder = DropBorder()

    func installDropBorder() {
        dropBorder.translatesAutoresizingMaskIntoConstraints = false
        dropBorder.wantsLayer = true
        dropBorder.layer?.cornerRadius = 10
        addSubview(dropBorder, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            dropBorder.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            dropBorder.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            dropBorder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dropBorder.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
        registerForDraggedTypes([.fileURL])
    }

    private func droppedFiles(_ sender: any NSDraggingInfo) -> [URL] {
        let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL]
        return files?.filter(AppController.isSupportedModel) ?? []
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        isTargeted = !droppedFiles(sender).isEmpty
        return isTargeted ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { isTargeted = false }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isTargeted = false
        let files = droppedFiles(sender)
        guard !files.isEmpty else { return false }
        onOpen?(files)
        return true
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSToolbarDelegate, NSMenuItemValidation,
                           NSTableViewDataSource, NSTableViewDelegate {
    private let openID = NSToolbarItem.Identifier("open")
    private let viewID = NSToolbarItem.Identifier("standardView")
    private let fitID = NSToolbarItem.Identifier("fit")
    private let edgesID = NSToolbarItem.Identifier("edges")
    private static let modelExtensions = ["step", "stp", "dwg", "glb", "gltf", "obj", "stl", "iges", "igs", "brep"]

    private var window: NSWindow?
    private var viewport: Viewport?
    private var axis = AxisView()
    private let fileTable = NSTableView()
    private var emptyState = NSStackView()
    private let emptyTitle = NSTextField(labelWithString: "打开三维模型")
    private let emptyHint = NSTextField(labelWithString: "")
    private var loadingState = NSVisualEffectView()
    private var loadingLabel = NSTextField(labelWithString: "")
    private var spinner = NSProgressIndicator()
    private var measurements = NSTextField(labelWithString: "")
    private var fitButton: NSToolbarItem?
    private var edgesButton: NSToolbarItem?
    private var viewsButton: NSPopUpButton?

    private var files: [URL] = []
    private var selectedFile: URL?
    private var isReading = false
    private var hasModel = false
    private var loadError: String?
    private var renderNotice: String?
    private var hasReferenceGeometry = false
    private var showsReferenceGeometry = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        do {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw ModelError(message: "此 Mac 的 Metal 设备无法使用。")
            }
            let viewport = try Viewport(device: device)
            viewport.onCameraChange = { [weak self] in self?.axis.needsDisplay = true }
            self.viewport = viewport
            makeWindow(viewport)
            startReading()
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "3Dview 无法启动"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        openFiles(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    static func isSupportedModel(_ url: URL) -> Bool {
        url.isFileURL && !url.hasDirectoryPath && modelExtensions.contains(url.pathExtension.lowercased())
    }

    private func makeWindow(_ viewport: Viewport) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "3Dview"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 670, height: 440)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.toolbarStyle = .unified
        window.center()
        window.setFrameAutosaveName("STEPView")
        let toolbar = NSToolbar(identifier: "STEPView")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        window.toolbar = toolbar

        let content = DropView(frame: .zero)
        let sidebar = makeSidebar()
        let canvas = NSView()
        let footer = makeFooter()
        for view in [sidebar, canvas, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: content.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: footer.topAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 222),
            canvas.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: content.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 33)
        ])

        makeEmptyState()
        makeLoadingState()
        axis.viewport = viewport
        axis.isHidden = true
        for view in [viewport, axis, emptyState, loadingState] {
            view.translatesAutoresizingMaskIntoConstraints = false
            canvas.addSubview(view)
        }
        NSLayoutConstraint.activate([
            viewport.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            viewport.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            viewport.topAnchor.constraint(equalTo: canvas.topAnchor),
            viewport.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            axis.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 13),
            axis.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: 10),
            axis.widthAnchor.constraint(equalToConstant: 76),
            axis.heightAnchor.constraint(equalToConstant: 72),
            emptyState.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: canvas.centerYAnchor, constant: -7),
            emptyState.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -48),
            loadingState.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            loadingState.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 16),
            loadingState.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -40)
        ])
        content.installDropBorder()
        content.onOpen = { [weak self] urls in self?.openFiles(urls) }

        window.contentView = content
        self.window = window
        fileTable.reloadData()
        syncFileSelection()
        updateControls()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makeSidebar() -> NSView {
        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .withinWindow

        let title = NSTextField(labelWithString: "文件")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("step-file"))
        column.title = "模型文件"
        fileTable.addTableColumn(column)
        fileTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        fileTable.headerView = nil
        fileTable.style = .sourceList
        fileTable.backgroundColor = .clear
        fileTable.rowHeight = 30
        fileTable.allowsEmptySelection = false
        fileTable.dataSource = self
        fileTable.delegate = self
        fileTable.setAccessibilityLabel("模型文件列表")

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = fileTable

        let divider = NSBox()
        divider.boxType = .separator
        for view in [title, scroll, divider] {
            view.translatesAutoresizingMaskIntoConstraints = false
            sidebar.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 15),
            title.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 17),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: divider.leadingAnchor),
            scroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            divider.topAnchor.constraint(equalTo: sidebar.topAnchor),
            divider.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            divider.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1)
        ])
        return sidebar
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("STEPFileCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = identifier
            let icon = NSImageView(image: symbol("doc", description: "模型文件"))
            icon.setAccessibilityElement(false)
            let name = NSTextField(labelWithString: "")
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            for view in [icon, name] {
                view.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(view)
            }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
                name.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                name.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            cell.imageView = icon
            cell.textField = name
        }
        let file = files[row]
        cell.textField?.stringValue = file.lastPathComponent
        cell.toolTip = file.path
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard files.indices.contains(fileTable.selectedRow) else { return }
        selectFile(files[fileTable.selectedRow])
    }

    private func makeEmptyState() {
        let icon = NSImageView(image: symbol("cube", description: "三维模型")
            .withSymbolConfiguration(.init(pointSize: 37, weight: .light)) ?? NSImage())
        icon.contentTintColor = .controlAccentColor
        icon.setAccessibilityElement(false)
        icon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 48).isActive = true

        emptyTitle.font = .systemFont(ofSize: 25, weight: .semibold)
        emptyHint.font = .systemFont(ofSize: 13)
        emptyHint.textColor = .secondaryLabelColor
        emptyHint.alignment = .center
        emptyHint.maximumNumberOfLines = 2
        emptyHint.lineBreakMode = .byTruncatingTail
        let open = NSButton(title: "选择文件…", target: self, action: #selector(chooseFile))
        open.bezelStyle = .rounded
        open.controlSize = .large
        open.keyEquivalent = "\r"

        emptyState = NSStackView(views: [icon, emptyTitle, emptyHint, open])
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 9
        emptyState.setCustomSpacing(15, after: icon)
        emptyState.setCustomSpacing(22, after: emptyHint)
        emptyHint.widthAnchor.constraint(lessThanOrEqualTo: emptyState.widthAnchor).isActive = true
    }

    private func makeLoadingState() {
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.widthAnchor.constraint(equalToConstant: 17).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 17).isActive = true
        loadingLabel.font = .systemFont(ofSize: 12, weight: .medium)
        loadingLabel.lineBreakMode = .byTruncatingMiddle
        loadingLabel.maximumNumberOfLines = 1

        let row = NSStackView(views: [spinner, loadingLabel])
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        loadingState.material = .popover
        loadingState.blendingMode = .withinWindow
        loadingState.wantsLayer = true
        loadingState.layer?.cornerRadius = 13
        loadingState.layer?.masksToBounds = true
        loadingState.isHidden = true
        loadingState.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: loadingState.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: loadingState.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: loadingState.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: loadingState.trailingAnchor, constant: -14)
        ])
    }

    private func makeFooter() -> NSView {
        let footer = NSVisualEffectView()
        footer.material = .windowBackground
        footer.blendingMode = .withinWindow

        let rule = NSBox()
        rule.boxType = .separator
        let help = NSTextField(labelWithString: "拖动旋转    Shift＋拖动平移    捏合／滚动缩放")
        help.textColor = .secondaryLabelColor
        help.font = .systemFont(ofSize: 11)
        help.lineBreakMode = .byTruncatingTail
        help.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        measurements.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        measurements.textColor = .secondaryLabelColor
        measurements.toolTip = "模型沿 X、Y、Z 轴的整体范围"
        for view in [rule, help, measurements] {
            view.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(view)
        }
        NSLayoutConstraint.activate([
            rule.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            rule.topAnchor.constraint(equalTo: footer.topAnchor),
            help.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 17),
            help.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            measurements.leadingAnchor.constraint(greaterThanOrEqualTo: help.trailingAnchor, constant: 16),
            measurements.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -17),
            measurements.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
        return footer
    }

    @objc private func chooseFile() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.modelExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK { self?.openFiles(panel.urls) }
        }
    }

    private func openFiles(_ urls: [URL]) {
        let requested = urls.filter(Self.isSupportedModel).map(\.standardizedFileURL)
        guard let first = requested.first else { return }
        var known = Set(files)
        let added = requested.filter { known.insert($0).inserted }
        files.append(contentsOf: added)
        if window != nil, !added.isEmpty { fileTable.reloadData() }
        selectFile(added.first ?? first, retryFailed: true)
        if window != nil { syncFileSelection() }
    }

    private func syncFileSelection() {
        guard let selectedFile, let row = files.firstIndex(of: selectedFile) else { return }
        fileTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        fileTable.scrollRowToVisible(row)
    }

    private func selectFile(_ url: URL, retryFailed: Bool = false) {
        guard url != selectedFile || (retryFailed && loadError != nil) else { return }
        selectedFile = url
        showsReferenceGeometry = false
        reloadSelectedFile()
    }

    private func reloadSelectedFile() {
        hasModel = false
        hasReferenceGeometry = false
        loadError = nil
        renderNotice = nil
        measurements.stringValue = ""
        viewport?.clear()
        updateControls()
        startReading()
    }

    private func startReading() {
        guard !isReading, !hasModel, loadError == nil, let url = selectedFile,
              let viewport, let device = viewport.device else { return }
        isReading = true
        let showReferences = showsReferenceGeometry
        Task {
            let result: Result<RenderMesh, any Error>
            do {
                result = .success(try await RenderMesh.load(url, device: device, showReferences: showReferences))
            } catch {
                result = .failure(error)
            }
            isReading = false
            guard selectedFile == url, showsReferenceGeometry == showReferences else {
                startReading()
                return
            }
            switch result {
            case .success(let mesh):
                hasModel = true
                renderNotice = mesh.notice
                hasReferenceGeometry = mesh.hasReferenceGeometry
                let planarDWG = url.pathExtension.lowercased() == "dwg" && mesh.halfExtents.z < 0.000001
                viewport.show(mesh, from: planarDWG ? .top : .isometric)
                let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...3))
                let d = mesh.dimensions
                measurements.stringValue = "\(d.x.formatted(format)) × \(d.y.formatted(format)) × \(d.z.formatted(format)) \(mesh.dimensionUnit)"
            case .failure(let error):
                loadError = error.localizedDescription
            }
            updateControls()
        }
    }

    private func updateControls() {
        window?.representedURL = selectedFile
        window?.title = selectedFile?.lastPathComponent ?? "3Dview"
        let isLoading = selectedFile != nil && !hasModel && loadError == nil
        spinner.isHidden = !isLoading
        if let selectedFile, isLoading {
            loadingLabel.stringValue = "正在打开 \(selectedFile.lastPathComponent)"
            spinner.startAnimation(nil)
        } else {
            loadingLabel.stringValue = renderNotice ?? ""
            spinner.stopAnimation(nil)
        }
        loadingState.isHidden = !isLoading && renderNotice == nil
        emptyTitle.stringValue = loadError == nil ? "打开三维模型" : "无法打开模型"
        emptyHint.stringValue = loadError ?? "可一次拖入多个 STEP、GLB、DWG 等文件"
        axis.isHidden = !hasModel
        emptyState.isHidden = hasModel || isLoading
        fitButton?.isEnabled = hasModel
        edgesButton?.isEnabled = viewport?.hasEdges == true
        viewsButton?.isEnabled = hasModel
    }

    @objc private func fit() { viewport?.fit() }

    @objc private func toggleEdges() {
        guard let viewport else { return }
        viewport.showsEdges.toggle()
        edgesButton?.image = edgeIcon()
    }

    @objc private func toggleReferenceGeometry() {
        guard hasReferenceGeometry else { return }
        showsReferenceGeometry.toggle()
        reloadSelectedFile()
    }

    @objc private func standardView(_ item: NSMenuItem) {
        guard let view = item.representedObject as? StandardView else { return }
        viewport?.setView(view)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleEdges):
            item.state = viewport?.showsEdges == true ? .on : .off
            return viewport?.hasEdges == true
        case #selector(toggleReferenceGeometry):
            item.state = showsReferenceGeometry ? .on : .off
            return hasReferenceGeometry
        case #selector(fit), #selector(standardView):
            return hasModel
        default:
            return true
        }
    }

    private func symbol(_ name: String, description: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
    }

    private func edgeIcon() -> NSImage {
        symbol(viewport?.showsEdges == false ? "square.dashed" : "square.dashed.inset.filled", description: "切换边线")
    }

    private func item(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func addStandardViews(to menu: NSMenu) {
        for (index, view) in StandardView.allCases.enumerated() {
            let entry = item(view.rawValue, action: #selector(standardView(_:)), key: String(index + 1))
            entry.representedObject = view
            menu.addItem(entry)
        }
    }

    private func installMenu() {
        let main = NSMenu()
        func add(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            let entry = NSMenuItem()
            entry.submenu = menu
            main.addItem(entry)
            return menu
        }
        let app = add("3Dview")
        app.addItem(withTitle: "关于 3Dview", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 3Dview", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "退出 3Dview", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = add("文件")
        file.addItem(item("打开…", action: #selector(chooseFile), key: "o"))
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let view = add("视图")
        view.addItem(item("适应窗口", action: #selector(fit), key: "0"))
        view.addItem(item("显示模型边线", action: #selector(toggleEdges), key: "e"))
        view.addItem(item("显示参考几何", action: #selector(toggleReferenceGeometry)))
        view.addItem(.separator())
        addStandardViews(to: view)
        view.addItem(.separator())
        let fullScreen = view.addItem(withTitle: "切换全屏", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        NSApp.mainMenu = main
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [openID, .flexibleSpace, viewID, fitID, edgesID]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == viewID {
            let popup = NSPopUpButton(frame: .zero, pullsDown: true)
            popup.bezelStyle = .rounded
            popup.setAccessibilityLabel("视图")
            popup.toolTip = "切换标准视图（⌘1–7）或显示参考几何"

            let menu = NSMenu(title: "视图")
            menu.addItem(withTitle: "视图", action: nil, keyEquivalent: "")
            addStandardViews(to: menu)
            menu.addItem(.separator())
            menu.addItem(item("显示参考几何", action: #selector(toggleReferenceGeometry)))
            popup.menu = menu
            popup.sizeToFit()

            let toolbarItem = NSToolbarItem(itemIdentifier: id)
            toolbarItem.label = "视图"
            toolbarItem.view = popup
            viewsButton = popup
            return toolbarItem
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.target = self
        switch id {
        case openID:
            item.label = "打开"
            item.toolTip = "打开模型文件（⌘O）"
            item.image = symbol("folder", description: "打开文件")
            item.action = #selector(chooseFile)
        case fitID:
            item.label = "适应窗口"
            item.toolTip = "适应窗口（⌘0）"
            item.image = symbol("arrow.up.left.and.down.right.magnifyingglass", description: "适应窗口")
            item.action = #selector(fit)
            fitButton = item
        case edgesID:
            item.label = "边线"
            item.toolTip = "切换模型边线（⌘E）"
            item.image = edgeIcon()
            item.action = #selector(toggleEdges)
            edgesButton = item
        default:
            return nil
        }
        return item
    }
}

@main
enum ThreeDViewApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppController()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}
