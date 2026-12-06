import AppKit
import Metal
import UniformTypeIdentifiers

private final class DropBorder: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class DropView: NSView {
    var onOpen: ((URL) -> Void)?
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

    private func droppedFile(_ sender: any NSDraggingInfo) -> URL? {
        let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL]
        return files?.first(where: AppController.isSTEP)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        isTargeted = droppedFile(sender) != nil
        return isTargeted ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { isTargeted = false }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isTargeted = false
        guard let url = droppedFile(sender) else { return false }
        onOpen?(url)
        return true
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSToolbarDelegate, NSMenuItemValidation {
    private let openID = NSToolbarItem.Identifier("open")
    private let viewID = NSToolbarItem.Identifier("standardView")
    private let fitID = NSToolbarItem.Identifier("fit")
    private let edgesID = NSToolbarItem.Identifier("edges")
    private let stepTypes = [UTType(filenameExtension: "step"), UTType(filenameExtension: "stp")].compactMap { $0 }

    private var window: NSWindow?
    private var viewport: Viewport?
    private var axis = AxisView()
    private var emptyState = NSStackView()
    private var loadingState = NSVisualEffectView()
    private var loadingLabel = NSTextField(labelWithString: "")
    private var spinner = NSProgressIndicator()
    private var measurements = NSTextField(labelWithString: "")
    private var fitButton: NSToolbarItem?
    private var edgesButton: NSToolbarItem?
    private var viewsButton: NSToolbarItem?

    private var pendingURL: URL?
    private var isLoading = false
    private var hasModel = false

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
            alert.messageText = "STEPView 无法启动"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first(where: Self.isSTEP) { requestOpen(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    static func isSTEP(_ url: URL) -> Bool {
        url.isFileURL && ["step", "stp"].contains(url.pathExtension.lowercased())
    }

    private func makeWindow(_ viewport: Viewport) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "STEPView"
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

        let content = NSView()
        let canvas = DropView(frame: .zero)
        let footer = makeFooter()
        for view in [canvas, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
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
            loadingState.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            loadingState.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 16),
            loadingState.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -40)
        ])
        canvas.installDropBorder()
        canvas.onOpen = { [weak self] url in self?.requestOpen(url) }

        window.contentView = content
        self.window = window
        updateControls()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makeEmptyState() {
        let icon = NSImageView(image: symbol("cube", description: "STEP 模型")
            .withSymbolConfiguration(.init(pointSize: 37, weight: .light)) ?? NSImage())
        icon.contentTintColor = .controlAccentColor
        icon.setAccessibilityElement(false)
        icon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 48).isActive = true

        let title = NSTextField(labelWithString: "打开 STEP 模型")
        title.font = .systemFont(ofSize: 25, weight: .semibold)
        let hint = NSTextField(labelWithString: "将 .step 或 .stp 文件拖到这里")
        hint.font = .systemFont(ofSize: 13)
        hint.textColor = .secondaryLabelColor
        let open = NSButton(title: "选择文件…", target: self, action: #selector(chooseFile))
        open.bezelStyle = .rounded
        open.controlSize = .large
        open.keyEquivalent = "\r"

        emptyState = NSStackView(views: [icon, title, hint, open])
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 9
        emptyState.setCustomSpacing(15, after: icon)
        emptyState.setCustomSpacing(22, after: hint)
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
        measurements.toolTip = "模型整体范围，沿 X、Y、Z 轴，单位为毫米"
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
        panel.allowedContentTypes = stepTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK, let url = panel.url { self?.requestOpen(url) }
        }
    }

    private func requestOpen(_ url: URL) {
        pendingURL = url
        startReading()
    }

    private func startReading() {
        guard !isLoading, let url = pendingURL, let viewport, let device = viewport.device else { return }
        pendingURL = nil
        isLoading = true
        loadingLabel.stringValue = "正在打开 \(url.lastPathComponent)"
        loadingState.isHidden = false
        emptyState.isHidden = true
        spinner.startAnimation(nil)
        Task {
            let result: Result<RenderMesh, any Error>
            do { result = .success(try await RenderMesh.load(url, device: device)) }
            catch { result = .failure(error) }
            isLoading = false
            if pendingURL != nil {
                startReading()
                return
            }
            spinner.stopAnimation(nil)
            loadingState.isHidden = true
            switch result {
            case .success(let mesh):
                hasModel = true
                window?.representedURL = url
                window?.title = url.lastPathComponent
                viewport.show(mesh)
                let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...3))
                let d = mesh.dimensions
                measurements.stringValue = "\(d.x.formatted(format)) × \(d.y.formatted(format)) × \(d.z.formatted(format)) mm"
            case .failure(let error):
                if let window {
                    let alert = NSAlert(error: error)
                    alert.messageText = "无法打开「\(url.lastPathComponent)」"
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
            updateControls()
        }
    }

    private func updateControls() {
        axis.isHidden = !hasModel
        emptyState.isHidden = hasModel || isLoading
        fitButton?.isEnabled = hasModel
        edgesButton?.isEnabled = hasModel
        viewsButton?.isEnabled = hasModel
    }

    @objc private func fit() { viewport?.fit() }

    @objc private func toggleEdges() {
        guard let viewport else { return }
        viewport.showsEdges.toggle()
        edgesButton?.image = edgeIcon()
    }

    @objc private func standardView(_ item: NSMenuItem) {
        guard let view = item.representedObject as? StandardView else { return }
        viewport?.setView(view)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleEdges):
            item.state = viewport?.showsEdges == true ? .on : .off
            return hasModel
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
        let app = add("STEPView")
        app.addItem(withTitle: "关于 STEPView", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 STEPView", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "退出 STEPView", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = add("文件")
        file.addItem(item("打开…", action: #selector(chooseFile), key: "o"))
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let view = add("视图")
        view.addItem(item("适应窗口", action: #selector(fit), key: "0"))
        view.addItem(item("显示模型边线", action: #selector(toggleEdges), key: "e"))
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
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "标准视图"
            item.toolTip = "切换标准视图（⌘1–7）"
            item.image = symbol("cube", description: "标准视图")
            let menu = NSMenu(title: "标准视图")
            addStandardViews(to: menu)
            item.menu = menu
            viewsButton = item
            return item
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.target = self
        switch id {
        case openID:
            item.label = "打开"
            item.toolTip = "打开 STEP 文件（⌘O）"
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
enum STEPViewApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppController()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}
