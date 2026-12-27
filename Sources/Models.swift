import AppKit
import Foundation
import Metal
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// 全局偏好设置存储键。
enum AppPreferenceKey {
    static let defaultShowsEdges = "defaultShowsEdges"
    static let defaultShowReferences = "defaultShowReferences"
    static let defaultBackdropStyle = "defaultBackdropStyle"
    static let enableCameraAnimations = "enableCameraAnimations"
    static let recentFilePaths = "recentFilePaths"
}

/// 支持的三维模型格式分类。
enum ModelFormat: String, CaseIterable, Sendable {
    case step = "STEP"
    case iges = "IGES"
    case brep = "BREP"
    case gltf = "glTF"
    case obj = "OBJ"
    case stl = "STL"
    case ply = "PLY"
    case sldprt = "SLDPRT"
    case sldasm = "SLDASM"
    case slddrw = "SLDDRW"
    case dwg = "DWG"

    static func from(url: URL) -> ModelFormat {
        switch url.pathExtension.lowercased() {
        case "step", "stp": .step
        case "iges", "igs": .iges
        case "brep": .brep
        case "glb", "gltf": .gltf
        case "obj": .obj
        case "stl": .stl
        case "ply": .ply
        case "sldprt": .sldprt
        case "sldasm": .sldasm
        case "slddrw": .slddrw
        case "dwg": .dwg
        default: .step
        }
    }

    var badgeText: String { rawValue }

    var displayName: String {
        switch self {
        case .step: "STEP 实体装配"
        case .iges: "IGES 工业曲面"
        case .brep: "Open CASCADE BREP"
        case .gltf: "glTF / GLB 三维网格"
        case .obj: "Wavefront OBJ"
        case .stl: "STL 增材网格"
        case .ply: "PLY 网格或点云"
        case .sldprt: "SOLIDWORKS 零件"
        case .sldasm: "SOLIDWORKS 装配体"
        case .slddrw: "SOLIDWORKS 工程图"
        case .dwg: "AutoCAD DWG 图纸"
        }
    }

    var symbolName: String {
        switch self {
        case .step, .iges, .brep, .sldprt: "cube.transparent"
        case .sldasm: "cube"
        case .gltf, .obj, .stl: "skew"
        case .ply: "point.3.connected.trianglepath.dotted"
        case .dwg, .slddrw: "doc.plaintext"
        }
    }

    var accentColor: Color {
        switch self {
        case .step: .blue
        case .iges: .indigo
        case .brep: .cyan
        case .gltf: .teal
        case .obj: .orange
        case .stl: .purple
        case .ply: .green
        case .dwg, .slddrw: .mint
        case .sldprt, .sldasm: .blue
        }
    }
}

/// 侧边栏中的单个已导入三维模型文件条目。
struct ModelItem: Identifiable, Hashable, Sendable {
    let url: URL
    let format: ModelFormat
    let fileSizeBytes: Int64?

    var id: URL { url }
    var name: String { url.lastPathComponent }

    var fileSizeText: String {
        guard let fileSizeBytes else { return "未知大小" }
        return ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    init(url: URL) {
        let standardized = url.standardizedFileURL
        self.url = standardized
        self.format = ModelFormat.from(url: standardized)
        let values = try? standardized.resourceValues(forKeys: [.fileSizeKey])
        self.fileSizeBytes = values?.fileSize.map(Int64.init)
    }
}

/// 隔离 SwiftUI 视图树与 Metal 120Hz 视口重绘的桥接器，避免相机拖拽时高频刷新 SwiftUI。
@MainActor
final class ViewportBridge {
    weak var viewport: Viewport?
    weak var axisView: AxisView?
    weak var cursorRegion: NSView?
    var onViewportAttached: (() -> Void)?
    private var contextMenuCoordinator: ViewportContextMenuCoordinator?

    func attach(viewport: Viewport) {
        self.viewport = viewport
        viewport.cursorRegion = cursorRegion
        if let axisView {
            axisView.viewport = viewport
        }
        onViewportAttached?()
    }

    func attach(cursorRegion: NSView) {
        self.cursorRegion = cursorRegion
        viewport?.cursorRegion = cursorRegion
        viewport?.refreshPointerCursor()
    }

    func attach(axisView: AxisView) {
        self.axisView = axisView
        axisView.viewport = viewport
    }

    func refreshAxis() {
        axisView?.needsDisplay = true
    }

    func presentContextMenu(event: NSEvent, in view: NSView, model: WorkspaceModel) -> NSMenu {
        let coordinator = ViewportContextMenuCoordinator(model: model)
        self.contextMenuCoordinator = coordinator
        return coordinator.buildMenu()
    }
}

@MainActor
private final class ViewportContextMenuCoordinator: NSObject {
    weak var model: WorkspaceModel?

    init(model: WorkspaceModel) {
        self.model = model
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu(title: "视口操作")
        guard let model else { return menu }

        let fitItem = NSMenuItem(title: "适应窗口", action: #selector(fitAction), keyEquivalent: "0")
        fitItem.target = self
        fitItem.isEnabled = model.hasModel
        menu.addItem(fitItem)

        let edgesItem = NSMenuItem(title: "显示模型边线", action: #selector(toggleEdgesAction), keyEquivalent: "e")
        edgesItem.target = self
        edgesItem.state = model.showsEdges ? .on : .off
        edgesItem.isEnabled = model.hasEdges
        menu.addItem(edgesItem)

        let refItem = NSMenuItem(title: "显示参考几何", action: #selector(toggleReferenceAction), keyEquivalent: "")
        refItem.target = self
        refItem.state = model.showsReferenceGeometry ? .on : .off
        refItem.isEnabled = model.hasReferenceGeometry
        menu.addItem(refItem)

        menu.addItem(.separator())

        let viewSubmenu = NSMenu(title: "标准视图")
        for view in StandardView.allCases {
            let entry = NSMenuItem(title: view.rawValue, action: #selector(selectStandardView(_:)), keyEquivalent: view.shortcutDigit)
            entry.target = self
            entry.representedObject = view
            entry.state = model.activeStandardView == view ? .on : .off
            entry.isEnabled = model.hasModel
            viewSubmenu.addItem(entry)
        }
        let viewRoot = NSMenuItem(title: "切换标准视图", action: nil, keyEquivalent: "")
        viewRoot.submenu = viewSubmenu
        viewRoot.isEnabled = model.hasModel
        menu.addItem(viewRoot)

        menu.addItem(.separator())

        let copyDimItem = NSMenuItem(title: "复制模型尺寸", action: #selector(copyDimensionsAction), keyEquivalent: "")
        copyDimItem.target = self
        copyDimItem.isEnabled = model.hasModel && !model.formattedDimensions.isEmpty
        menu.addItem(copyDimItem)

        let inspectorTitle = model.showInspector ? "隐藏模型检视器" : "显示模型检视器"
        let inspectorItem = NSMenuItem(title: inspectorTitle, action: #selector(toggleInspectorAction), keyEquivalent: "")
        inspectorItem.target = self
        menu.addItem(inspectorItem)

        if let url = model.selectedItem?.url {
            let finderItem = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealInFinderAction), keyEquivalent: "")
            finderItem.target = self
            finderItem.representedObject = url
            menu.addItem(finderItem)
        }

        return menu
    }

    @objc private func fitAction() { model?.fit() }
    @objc private func toggleEdgesAction() { model?.toggleEdges() }
    @objc private func toggleReferenceAction() { model?.toggleReferenceGeometry() }
    @objc private func copyDimensionsAction() { model?.copyDimensions() }
    @objc private func toggleInspectorAction() { model?.toggleInspector() }

    @objc private func selectStandardView(_ sender: NSMenuItem) {
        guard let view = sender.representedObject as? StandardView else { return }
        model?.setStandardView(view)
    }

    @objc private func revealInFinderAction(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        model?.revealInFinder(url)
    }
}

/// 单个文档窗口的核心状态与业务协调器。
@MainActor
@Observable
final class WorkspaceModel {
    static let supportedExtensions = ["step", "stp", "dwg", "glb", "gltf", "obj", "stl", "ply", "iges", "igs", "brep", "sldprt", "sldasm", "slddrw"]

    let id = UUID()
    let viewportBridge = ViewportBridge()

    var items: [ModelItem] = []
    var searchText = ""
    var selectedID: URL?
    var quickLookURL: URL?

    var hasModel = false
    var drawingSheets: [SolidWorksSheet] = []
    var loadError: String?
    var renderNotice: String?
    var missingAssemblyParts: [String] = []
    private var assemblyReferenceFolders: [URL: URL] = [:]
    var isNoticeDismissed = false
    var hasReferenceGeometry = false
    var showsReferenceGeometry: Bool
    var showsEdges: Bool
    var hasEdges = false

    var activeStandardView: StandardView? = .isometric
    var showsSidebar = true
    var showInspector = true
    var isViewDockExpanded = false
    var enableCameraAnimations: Bool

    var dimensionX: Double = 0
    var dimensionY: Double = 0
    var dimensionZ: Double = 0
    var dimensionUnit = ""
    var formattedDimensions = ""
    var showsDimensions = false {
        didSet {
            if !showsDimensions { isMeasuring = false }
        }
    }
    var isMeasuring = false
    var importedDimensions: [ImportedDimension] = []
    var triangleCount = 0
    var pointCount = 0
    var edgeSegmentCount = 0
    var lineSegmentCount = 0
    var copiedFeedback = false

    @ObservationIgnored private var copyFeedbackTask: Task<Void, Never>?

    private struct LoadKey: Hashable {
        let url: URL
        let showsReferences: Bool
    }

    private enum LoadedFile {
        case mesh(RenderMesh)
        case drawing([SolidWorksSheet])
    }

    @ObservationIgnored private var loadedFiles: [LoadKey: LoadedFile] = [:]
    @ObservationIgnored private var reading: LoadKey?
    @ObservationIgnored private var discardCurrentRead = false


    init() {
        let defaults = UserDefaults.standard
        let defaultEdges = defaults.object(forKey: AppPreferenceKey.defaultShowsEdges) as? Bool ?? true
        let defaultRefs = defaults.object(forKey: AppPreferenceKey.defaultShowReferences) as? Bool ?? false
        let defaultAnim = defaults.object(forKey: AppPreferenceKey.enableCameraAnimations) as? Bool ?? true

        self.showsEdges = defaultEdges
        self.showsReferenceGeometry = defaultRefs
        self.enableCameraAnimations = defaultAnim

        self.viewportBridge.onViewportAttached = { [weak self] in
            self?.startReadingIfNeeded()
        }
    }

    static func isSupportedModel(_ url: URL) -> Bool {
        url.isFileURL && !url.hasDirectoryPath && supportedExtensions.contains(url.pathExtension.lowercased())
    }

    var filteredItems: [ModelItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        return items.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.format.badgeText.localizedCaseInsensitiveContains(query)
        }
    }

    var selectedItem: ModelItem? {
        guard let selectedID else { return nil }
        return items.first { $0.id == selectedID }
    }

    var windowTitle: String {
        selectedItem?.name ?? "3Dview"
    }

    var isLoading: Bool {
        selectedID != nil && !hasModel && drawingSheets.isEmpty && loadError == nil
    }

    var visibleNotice: String? {
        guard !isNoticeDismissed, !isLoading else { return nil }
        return renderNotice
    }

    var assemblyReferenceFolder: URL? {
        selectedID.flatMap { assemblyReferenceFolders[$0] }
    }

    func chooseAssemblyReferenceFolder() {
        guard let item = selectedItem, item.format == .sldasm else { return }
        let panel = NSOpenPanel()
        panel.title = "指定装配体引用文件夹"
        panel.prompt = "查找零件"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = assemblyReferenceFolder ?? item.url.deletingLastPathComponent()

        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            self?.setAssemblyReferenceFolder(folder.standardizedFileURL, for: item.url)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    func clearAssemblyReferenceFolder() {
        guard let url = selectedID else { return }
        setAssemblyReferenceFolder(nil, for: url)
    }

    private func setAssemblyReferenceFolder(_ folder: URL?, for url: URL) {
        assemblyReferenceFolders[url] = folder
        removeCachedFiles(for: [url])
        if selectedID == url { displaySelectedFile() }
    }

    func chooseFiles(window: NSWindow? = nil) {
        let panel = NSOpenPanel()
        panel.title = "打开三维模型"
        panel.prompt = "打开"
        panel.allowedContentTypes = Self.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false

        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.openFiles(panel.urls)
        }

        if let hostWindow = window ?? NSApp.keyWindow {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    func openFiles(_ urls: [URL]) {
        let requested = urls.filter(Self.isSupportedModel).map(\.standardizedFileURL)
        guard let first = requested.first else { return }
        var known = Set(items.map(\.url))
        let added = requested.filter { known.insert($0).inserted }.map(ModelItem.init(url:))
        if !added.isEmpty {
            items.append(contentsOf: added)
        }
        ExternalFileRouter.shared.recordRecent(requested)
        selectFile(added.first?.url ?? first, retryFailed: true)
    }

    func selectFile(_ url: URL?, retryFailed: Bool = false) {
        guard let url else {
            selectedID = nil
            clearViewportState()
            return
        }
        let standardized = url.standardizedFileURL
        guard standardized != selectedID || (retryFailed && loadError != nil) else { return }
        selectedID = standardized
        showsReferenceGeometry = UserDefaults.standard.object(forKey: AppPreferenceKey.defaultShowReferences) as? Bool ?? false
        displaySelectedFile()
    }

    func reloadSelectedFile() {
        if let selectedID { reloadFile(selectedID) }
    }

    func reloadFile(_ url: URL) {
        let standardized = url.standardizedFileURL
        removeCachedFiles(for: [standardized])
        if standardized == selectedID {
            displaySelectedFile()
        } else {
            selectFile(standardized)
        }
    }

    private func removeCachedFiles(for urls: Set<URL>) {
        loadedFiles = loadedFiles.filter { !urls.contains($0.key.url) }
        if let reading, urls.contains(reading.url) { discardCurrentRead = true }
    }

    private func displaySelectedFile() {
        guard let selectedID else { return }
        let key = LoadKey(url: selectedID, showsReferences: showsReferenceGeometry)
        if let file = loadedFiles[key] {
            display(file, from: selectedID)
        } else {
            clearViewportState()
            startReadingIfNeeded()
        }
    }

    private func clearViewportState() {
        hasModel = false
        drawingSheets = []
        hasReferenceGeometry = false
        hasEdges = false
        loadError = nil
        renderNotice = nil
        missingAssemblyParts = []
        isNoticeDismissed = false
        formattedDimensions = ""
        importedDimensions = []
        isMeasuring = false
        dimensionX = 0
        dimensionY = 0
        dimensionZ = 0
        dimensionUnit = ""
        triangleCount = 0
        pointCount = 0
        edgeSegmentCount = 0
        lineSegmentCount = 0
        viewportBridge.viewport?.clear()
        viewportBridge.refreshAxis()
    }

    func startReadingIfNeeded() {
        guard !hasModel, drawingSheets.isEmpty, loadError == nil, let url = selectedID,
              let device = viewportBridge.viewport?.device else { return }
        let drawing = ModelFormat.from(url: url) == .slddrw

        let key = LoadKey(url: url, showsReferences: showsReferenceGeometry)
        if let file = loadedFiles[key] {
            display(file, from: url)
            return
        }
        guard reading == nil else { return }

        reading = key
        discardCurrentRead = false
        let assemblyReferenceFolder = assemblyReferenceFolders[url]
        Task {
            let result: Result<LoadedFile, any Error>
            do {
                if drawing {
                    let sheets = try await SolidWorksImport.loadDrawing(url)
                    guard !sheets.isEmpty else { throw ModelError(message: "工程图没有可显示的图页。") }
                    result = .success(.drawing(sheets))
                } else {
                    let mesh = try await RenderMesh.load(url, device: device, showReferences: key.showsReferences,
                                                         assemblyReferenceFolder: assemblyReferenceFolder)
                    result = .success(.mesh(mesh))
                }
            } catch {
                result = .failure(error)
            }
            reading = nil
            guard !discardCurrentRead else {
                startReadingIfNeeded()
                return
            }
            if case .success(let file) = result { loadedFiles[key] = file }
            guard selectedID == url, showsReferenceGeometry == key.showsReferences else {
                startReadingIfNeeded()
                return
            }
            switch result {
            case .success(let file):
                display(file, from: url)
            case .failure(let error):
                loadError = error.localizedDescription
            }
        }
    }

    private func display(_ file: LoadedFile, from url: URL) {
        switch file {
        case .mesh(let mesh):
            drawingSheets = []
            display(mesh, from: url)
        case .drawing(let sheets):
            clearViewportState()
            drawingSheets = sheets
        }
    }

    private func display(_ mesh: RenderMesh, from url: URL) {
        hasModel = true
        loadError = nil
        isMeasuring = false
        renderNotice = mesh.notice
        missingAssemblyParts = mesh.missingAssemblyParts
        isNoticeDismissed = false
        hasReferenceGeometry = mesh.hasReferenceGeometry
        hasEdges = mesh.edges != nil
        triangleCount = mesh.triangleCount
        pointCount = mesh.pointCount
        edgeSegmentCount = mesh.edgeSegmentCount
        lineSegmentCount = mesh.lineSegmentCount
        importedDimensions = mesh.importedDimensions

        let planarDWG = url.pathExtension.lowercased() == "dwg" && mesh.halfExtents.z < 0.000001
        let initialView: StandardView = planarDWG ? .top : .isometric
        activeStandardView = initialView
        if let viewport = viewportBridge.viewport {
            viewport.showsEdges = showsEdges
            viewport.show(mesh, from: initialView, animated: false)
            viewportBridge.refreshAxis()
        }

        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...3))
        let d = mesh.dimensions
        dimensionX = d.x
        dimensionY = d.y
        dimensionZ = d.z
        dimensionUnit = mesh.dimensionUnit
        formattedDimensions = "\(d.x.formatted(format)) × \(d.y.formatted(format)) × \(d.z.formatted(format)) \(mesh.dimensionUnit)"
    }

    func removeItem(_ id: URL, undoManager: UndoManager?) {
        removeItems([id], undoManager: undoManager)
    }

    func removeItems(_ ids: Set<URL>, undoManager: UndoManager?) {
        guard !ids.isEmpty else { return }
        let snapshotItems = items
        let snapshotSelection = selectedID
        let removedIndices = items.indices.filter { ids.contains(items[$0].id) }
        guard !removedIndices.isEmpty else { return }

        let nextSelection: URL?
        if let selectedID, ids.contains(selectedID) {
            let remaining = items.filter { !ids.contains($0.id) }
            if let firstRemoved = removedIndices.first, !remaining.isEmpty {
                let targetIndex = min(firstRemoved, remaining.count - 1)
                nextSelection = remaining[targetIndex].id
            } else {
                nextSelection = nil
            }
        } else {
            nextSelection = selectedID
        }

        items.removeAll { ids.contains($0.id) }
        removeCachedFiles(for: ids)
        if nextSelection != selectedID {
            selectFile(nextSelection)
        }

        registerSnapshotUndo(
            previousItems: snapshotItems,
            previousSelection: snapshotSelection,
            actionName: removedIndices.count > 1 ? "移除 \(removedIndices.count) 个模型" : "移除模型",
            undoManager: undoManager
        )
    }

    func moveItems(from offsets: IndexSet, to destination: Int, undoManager: UndoManager?) {
        let snapshotItems = items
        let snapshotSelection = selectedID
        items.move(fromOffsets: offsets, toOffset: destination)
        registerSnapshotUndo(
            previousItems: snapshotItems,
            previousSelection: snapshotSelection,
            actionName: "调整模型顺序",
            undoManager: undoManager
        )
    }

    func clearAll(undoManager: UndoManager?) {
        guard !items.isEmpty else { return }
        let snapshotItems = items
        let snapshotSelection = selectedID
        items.removeAll()
        removeCachedFiles(for: Set(snapshotItems.map(\.id)))
        selectFile(nil)
        registerSnapshotUndo(
            previousItems: snapshotItems,
            previousSelection: snapshotSelection,
            actionName: "清空模型列表",
            undoManager: undoManager
        )
    }

    private func registerSnapshotUndo(previousItems: [ModelItem],
                                      previousSelection: URL?,
                                      actionName: String,
                                      undoManager: UndoManager?) {
        undoManager?.registerUndo(withTarget: self) { target in
            let currentItems = target.items
            let currentSelection = target.selectedID
            target.items = previousItems
            target.removeCachedFiles(for: Set(currentItems.map(\.id)).subtracting(previousItems.map(\.id)))
            if currentSelection != previousSelection {
                target.selectFile(previousSelection)
            }
            target.registerSnapshotUndo(
                previousItems: currentItems,
                previousSelection: currentSelection,
                actionName: actionName,
                undoManager: undoManager
            )
        }
        undoManager?.setActionName(actionName)
    }

    func setStandardView(_ view: StandardView, animated: Bool = true) {
        guard hasModel else { return }
        activeStandardView = view
        viewportBridge.viewport?.setView(view, animated: animated && enableCameraAnimations)
    }

    func fit(animated: Bool = true) {
        guard hasModel else { return }
        viewportBridge.viewport?.fit(animated: animated && enableCameraAnimations)
    }

    func zoomIn() {
        guard hasModel else { return }
        viewportBridge.viewport?.zoomBy(0.78, animated: enableCameraAnimations)
    }

    func zoomOut() {
        guard hasModel else { return }
        viewportBridge.viewport?.zoomBy(1.28, animated: enableCameraAnimations)
    }

    func toggleEdges() {
        showsEdges.toggle()
        viewportBridge.viewport?.showsEdges = showsEdges
    }

    func toggleReferenceGeometry() {
        guard hasReferenceGeometry else { return }
        showsReferenceGeometry.toggle()
        displaySelectedFile()
    }

    func toggleSidebar() {
        showsSidebar.toggle()
    }

    func toggleInspector() {
        showInspector.toggle()
    }

    func copyDimensions() {
        guard !formattedDimensions.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(formattedDimensions, forType: .string)
        copiedFeedback = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedFeedback = false
        }
    }

    func copyFilePath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func triggerQuickLook() {
        guard let url = selectedItem?.url else { return }
        quickLookURL = url
    }
}

enum ViewerAppearance: String {
    case automatic
    case light = "galleryLight"
    case dark = "slate"

    init(storedValue: String) {
        self = storedValue == "studioDark" ? .dark : Self(rawValue: storedValue) ?? .automatic
    }

    var next: Self {
        switch self {
        case .automatic: .light
        case .light: .dark
        case .dark: .automatic
        }
    }

    var displayName: String {
        switch self {
        case .automatic: "跟随系统"
        case .light: "浅色展台"
        case .dark: "工业灰蓝"
        }
    }

    var symbolName: String {
        switch self {
        case .automatic: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .automatic: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// 处理来自 Finder 双击、Dock 拖放、Dock 菜单以及多窗口间的外部文件打开路由。
@MainActor
final class ExternalFileRouter {
    static let shared = ExternalFileRouter()

    private struct WindowSlot {
        weak var model: WorkspaceModel?
    }

    private var slots: [UUID: WindowSlot] = [:]
    private var lastActiveWindowID: UUID?
    private var pendingURLs: [URL] = []

    var recentURLs: [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: AppPreferenceKey.recentFilePaths) ?? []
        return paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) && WorkspaceModel.isSupportedModel($0) }
    }

    func register(model: WorkspaceModel) {
        slots[model.id] = WindowSlot(model: model)
        lastActiveWindowID = model.id
        pruneDeadSlots()
        if !pendingURLs.isEmpty {
            let urls = pendingURLs
            pendingURLs.removeAll()
            model.openFiles(urls)
        }
    }

    func markActive(model: WorkspaceModel) {
        slots[model.id] = WindowSlot(model: model)
        lastActiveWindowID = model.id
    }

    func unregister(id: UUID) {
        slots.removeValue(forKey: id)
        if lastActiveWindowID == id {
            lastActiveWindowID = slots.keys.first
        }
    }

    func handleIncoming(_ urls: [URL]) {
        let supported = urls.filter(WorkspaceModel.isSupportedModel).map(\.standardizedFileURL)
        guard !supported.isEmpty else { return }
        pruneDeadSlots()

        if let activeID = lastActiveWindowID, let target = slots[activeID]?.model {
            target.openFiles(supported)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let fallback = slots.values.compactMap(\.model).first {
            fallback.openFiles(supported)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        pendingURLs.append(contentsOf: supported)
    }

    func openFromDockOrMenu() {
        pruneDeadSlots()
        if let activeID = lastActiveWindowID, let target = slots[activeID]?.model {
            target.chooseFiles()
        } else if let fallback = slots.values.compactMap(\.model).first {
            fallback.chooseFiles()
        }
    }

    func recordRecent(_ urls: [URL]) {
        var current = recentURLs.map(\.path)
        for url in urls.reversed() {
            let path = url.standardizedFileURL.path
            current.removeAll { $0 == path }
            current.insert(path, at: 0)
        }
        if current.count > 5 {
            current = Array(current.prefix(5))
        }
        UserDefaults.standard.set(current, forKey: AppPreferenceKey.recentFilePaths)
    }

    private func pruneDeadSlots() {
        slots = slots.filter { $0.value.model != nil }
    }
}

private struct WorkspaceModelFocusedKey: FocusedValueKey {
    typealias Value = WorkspaceModel
}

extension FocusedValues {
    var workspaceModel: WorkspaceModel? {
        get { self[WorkspaceModelFocusedKey.self] }
        set { self[WorkspaceModelFocusedKey.self] = newValue }
    }
}
