import AppKit
import Combine
import Metal
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// 在不触发 SwiftUIMacros 插件的前提下提供标准 SwiftUI.State 动态存储。
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private var storage: SwiftUI.State<Value>

    init(wrappedValue: Value) {
        self.storage = SwiftUI.State(initialValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> {
        storage.projectedValue
    }
}

@MainActor
private final class WorkspaceModelBox: ObservableObject {
    let model = WorkspaceModel()
}

/// 将原生 Metal 三维视口桥接到 SwiftUI 画布层，支持全出血渲染与自适应背景风格。
struct MetalViewportRepresentable: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    let model: WorkspaceModel

    func makeNSView(context: Context) -> NSView {
        guard let device = MTLCreateSystemDefaultDevice(),
              let viewport = try? Viewport(device: device) else {
            model.loadError = "此 Mac 的 Metal 图形设备无法使用。"
            return NSView()
        }

        let bridge = model.viewportBridge
        viewport.onCameraChange = { [weak bridge] in
            bridge?.refreshAxis()
        }
        viewport.onManualOrbit = { [weak model] in
            model?.activeStandardView = nil
        }
        viewport.onContextMenuRequest = { [weak model] event, view in
            guard let model else { return nil }
            return model.viewportBridge.presentContextMenu(event: event, in: view, model: model)
        }
        syncState(to: viewport)
        bridge.attach(viewport: viewport)
        viewport.requestRedraw()
        return viewport
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let viewport = nsView as? Viewport else { return }
        syncState(to: viewport)
    }

    private func syncState(to viewport: Viewport) {
        viewport.usesDarkAppearance = colorScheme == .dark
        viewport.showsEdges = model.showsEdges
        viewport.showsDimensions = model.showsDimensions
        viewport.isMeasuring = model.isMeasuring
        viewport.prefersReducedMotion = reduceMotion || !model.enableCameraAnimations
        viewport.prefersReducedTransparency = reduceTransparency
        viewport.prefersIncreasedContrast = contrast == .increased
    }
}

/// 配置原生 NSWindow 透明标题栏与全尺寸内容视图，保留左上角标准红黄绿交通灯。
private struct WindowConfigurator: NSViewRepresentable {
    let title: String
    let representedURL: URL?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            apply(to: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            apply(to: nsView.window)
        }
    }

    @MainActor
    private func apply(to window: NSWindow?) {
        guard let window else { return }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if window.isMovableByWindowBackground {
            window.isMovableByWindowBackground = false
        }
        if window.title != title {
            window.title = title
        }
        if window.representedURL != representedURL {
            window.representedURL = representedURL
        }
    }
}

private extension ColorScheme {
    var surfaceControlFill: Color {
        Color.primary.opacity(self == .light ? 0.065 : 0.09)
    }

    var surfaceControlStroke: Color {
        Color.primary.opacity(self == .light ? 0.07 : 0.06)
    }

    var panelShadowOpacity: Double {
        self == .light ? 0.08 : 0.22
    }

    var panelShadowRadius: CGFloat {
        self == .light ? 18 : 22
    }

    var panelShadowY: CGFloat {
        self == .light ? 6 : 8
    }

    var disabledToolOpacity: Double {
        self == .light ? 0.38 : 0.45
    }
}

/// 顶部栏中间空白处用于拖动窗口与双击缩放窗口，避免干扰下方 3D 画布操作。
private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragHandlerView {
        DragHandlerView()
    }

    func updateNSView(_ nsView: DragHandlerView, context: Context) {}

    final class DragHandlerView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

/// 主工作区视图：全出血 3D 视口 + 顶部悬浮液态玻璃胶囊栏 + 左右双大圆角悬浮液态玻璃面板。
struct WorkspaceView: View {
    @StateObject private var modelBox = WorkspaceModelBox()

    var body: some View {
        WorkspaceContentView(model: modelBox.model)
    }
}

private struct WorkspaceContentView: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive

    @Bindable var model: WorkspaceModel
    @ViewState private var isDropTargeted = false
    @AppStorage(AppPreferenceKey.defaultBackdropStyle) private var appearanceRaw = ViewerAppearance.automatic.rawValue

    private var appearance: ViewerAppearance { ViewerAppearance(storedValue: appearanceRaw) }

    private var panelAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.38, bounce: 0.14)
    }

    var body: some View {
        ZStack {
            MetalViewportRepresentable(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .background {
                    WindowConfigurator(
                        title: model.windowTitle,
                        representedURL: model.selectedItem?.url
                    )
                }

            VStack(spacing: 0) {
                FloatingTopBar(model: model, appearance: Binding(
                    get: { appearance },
                    set: { appearanceRaw = $0.rawValue }
                ))

                HStack(alignment: .top, spacing: 12) {
                    if model.showsSidebar {
                        FloatingSidebarGlassPanel(model: model, undoManager: undoManager)
                            .frame(width: 234)
                            .frame(maxHeight: .infinity)
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .move(edge: .leading).combined(with: .opacity)
                            )
                    }

                    CenterViewportOverlay(model: model)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

                    if model.showInspector {
                        FloatingInspectorGlassPanel(model: model)
                            .frame(width: 252)
                            .frame(maxHeight: .infinity)
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .move(edge: .trailing).combined(with: .opacity)
                            )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .padding(.top, 8)
            }
            .animation(panelAnimation, value: model.showsSidebar)
            .animation(panelAnimation, value: model.showInspector)

            LiquidGlassDropOverlay(isTargeted: isDropTargeted)
        }
        .environment(\.colorScheme, appearance.colorScheme ?? systemColorScheme)
        .ignoresSafeArea(.container, edges: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .quickLookPreview($model.quickLookURL, in: model.items.map(\.url))
        .focusedSceneValue(\.workspaceModel, model)
        .onKeyPress(.escape) {
            if model.isMeasuring {
                model.isMeasuring = false
                return .handled
            }
            guard model.isViewDockExpanded else { return .ignored }
            withAnimation(panelAnimation) {
                model.isViewDockExpanded = false
            }
            return .handled
        }
        .onAppear {
            ExternalFileRouter.shared.register(model: model)
        }
        .onDisappear {
            ExternalFileRouter.shared.unregister(id: model.id)
        }
        .onChange(of: appearsActive) { _, active in
            if active {
                ExternalFileRouter.shared.markActive(model: model)
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let typeID = UTType.fileURL.identifier
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(typeID) }
        guard !matching.isEmpty else { return false }

        Task { @MainActor in
            var collected: [URL] = []
            for provider in matching {
                if let url = await loadFileURL(from: provider, typeIdentifier: typeID) {
                    collected.append(url)
                }
            }
            if !collected.isEmpty {
                model.openFiles(collected)
            }
        }
        return true
    }

    private func loadFileURL(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let string = item as? String,
                          let url = URL(string: string) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

/// 顶部悬浮液态玻璃胶囊栏：安全避让左上角红黄绿交通灯，无任何黑底或硬边框。
private struct FloatingTopBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var model: WorkspaceModel

    @Binding var appearance: ViewerAppearance

    var body: some View {
        HStack(spacing: 10) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.36, bounce: 0.14)) {
                            model.toggleSidebar()
                        }
                    } label: {
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(model.showsSidebar ? Color.accentColor : Color.primary)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .adaptiveLiquidGlass(
                        tint: model.showsSidebar ? .accentColor.opacity(0.16) : nil,
                        interactive: true,
                        in: Circle()
                    )
                    .help(model.showsSidebar ? "隐藏模型文件栏（⌃⌘S）" : "显示模型文件栏（⌃⌘S）")
                    .accessibilityLabel(model.showsSidebar ? "隐藏模型文件栏" : "显示模型文件栏")

                    HStack(spacing: 8) {
                        Button {
                            model.chooseFiles()
                        } label: {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("打开三维模型（⌘O）")
                        .accessibilityLabel("打开模型文件")

                        Divider()
                            .frame(height: 14)

                        Text(model.windowTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 240, alignment: .leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .adaptiveLiquidGlass(interactive: true, in: Capsule())
                    .help(model.selectedItem?.url.path ?? "3Dview")
                }
            }

            WindowDragArea()
                .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 38)

            HStack(spacing: 4) {
                Menu {
                    ForEach(StandardView.allCases) { view in
                        Button {
                            model.setStandardView(view)
                        } label: {
                            HStack {
                                Label(view.rawValue, systemImage: view.symbolName)
                                if model.activeStandardView == view {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    Divider()

                    Toggle("显示参考几何", isOn: Binding(
                        get: { model.showsReferenceGeometry },
                        set: { _ in model.toggleReferenceGeometry() }
                    ))
                    .disabled(!model.hasReferenceGeometry)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: model.activeStandardView?.symbolName ?? "rotate.3d")
                            .font(.system(size: 12.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .contentShape(Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!model.hasModel)
                .opacity(model.hasModel ? 1 : colorScheme.disabledToolOpacity)
                .help("切换标准工程视图（⌘1–7）或参考几何")
                .accessibilityLabel("切换标准工程视图")

                Button {
                    model.fit()
                } label: {
                    Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!model.hasModel)
                .opacity(model.hasModel ? 1 : colorScheme.disabledToolOpacity)
                .help("适应窗口（⌘0）")
                .accessibilityLabel("适应窗口")

                Button {
                    model.toggleEdges()
                } label: {
                    Image(systemName: model.showsEdges ? "square.dashed.inset.filled" : "square.dashed")
                        .font(.system(size: 12.5, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                        .foregroundStyle(model.showsEdges && model.hasEdges ? Color.accentColor : Color.primary)
                        .frame(width: 28, height: 28)
                        .background {
                            if model.showsEdges && model.hasEdges {
                                Circle().fill(Color.accentColor.opacity(0.18))
                            }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!model.hasEdges)
                .opacity(model.hasEdges ? 1 : colorScheme.disabledToolOpacity)
                .help(model.hasEdges ? "切换模型边线（⌘E）" : "当前模型不包含几何边线")
                .accessibilityLabel(model.showsEdges ? "隐藏模型边线" : "显示模型边线")

                if let url = model.selectedItem?.url {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("共享当前模型文件")
                    .accessibilityLabel("共享当前模型文件")
                } else {
                    Button {} label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .disabled(true)
                    .opacity(colorScheme.disabledToolOpacity)
                    .accessibilityLabel("共享当前模型文件")
                }

                Button {
                    model.showsDimensions.toggle()
                } label: {
                    Image(systemName: "ruler")
                        .foregroundStyle(model.showsDimensions ? Color.accentColor : Color.primary)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!model.hasModel)
                .opacity(model.hasModel ? 1 : colorScheme.disabledToolOpacity)
                .help(model.showsDimensions ? "隐藏尺寸标注" : "显示尺寸标注")
                .accessibilityLabel(model.showsDimensions ? "隐藏尺寸标注" : "显示尺寸标注")

                if model.hasModel && model.showsDimensions {
                    Button {
                        model.isMeasuring.toggle()
                    } label: {
                        Image(systemName: "scope")
                            .foregroundStyle(model.isMeasuring ? Color.accentColor : Color.primary)
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(model.isMeasuring ? "退出两点测距（Esc）" : "两点测距")
                    .accessibilityLabel(model.isMeasuring ? "退出两点测距" : "两点测距")
                }

                Button {
                    appearance = appearance.next
                } label: {
                    Image(systemName: appearance.symbolName)
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("当前：\(appearance.displayName)，点击切换到\(appearance.next.displayName)")
                .accessibilityLabel("切换外观")
                .accessibilityValue(appearance.displayName)

                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.36, bounce: 0.14)) {
                        model.toggleInspector()
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(model.showInspector ? .white : .primary)
                        .frame(width: 30, height: 28)
                        .background {
                            if model.showInspector {
                                Capsule().fill(Color.accentColor)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(model.showInspector ? "隐藏模型检视器（⌥⌘I）" : "显示模型检视器（⌥⌘I）")
                .accessibilityLabel(model.showInspector ? "隐藏模型检视器" : "显示模型检视器")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .adaptiveLiquidGlass(interactive: true, in: Capsule())
        }
        .padding(.leading, 82)
        .padding(.trailing, 14)
        .padding(.top, 8)
        .frame(height: 46)
    }
}

/// 左侧悬浮大圆角液态玻璃文件面板。
private struct FloatingSidebarGlassPanel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var model: WorkspaceModel
    let undoManager: UndoManager?

    private let panelShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text("模型文件")
                    .font(.system(size: 14, weight: .semibold))

                Text("\(model.items.count)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(colorScheme.surfaceControlFill, in: Capsule())

                Spacer()

                Button {
                    model.chooseFiles()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("添加模型文件（⌘O）")
                .accessibilityLabel("添加模型文件")
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("筛选文件名或格式", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))

                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除筛选")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(colorScheme.surfaceControlFill)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(colorScheme.surfaceControlStroke, lineWidth: 0.6)
                    }
            }
            .padding(.horizontal, 12)

            Divider()
                .opacity(0.35)
                .padding(.horizontal, 12)

            if model.items.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("暂无模型文件")
                        .font(.subheadline.weight(.medium))
                    Text("拖入模型文件或按 ⌘O 导入")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding(.horizontal, 16)
            } else if model.filteredItems.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("无匹配文件")
                        .font(.subheadline.weight(.medium))
                    Text("没有与“\(model.searchText)”匹配的模型")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding(.horizontal, 16)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(model.filteredItems) { item in
                            FloatingSidebarFileRow(
                                item: item,
                                isSelected: model.selectedID == item.id,
                                onSelect: { model.selectFile(item.id) },
                                onReload: { model.reloadFile(item.id) },
                                onQuickLook: { model.quickLookURL = item.url },
                                onReveal: { model.revealInFinder(item.url) },
                                onCopyPath: { model.copyFilePath(item.url) },
                                onRemove: { model.removeItem(item.id, undoManager: undoManager) }
                            )
                            .draggable(item.url)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
                .scrollEdgeEffectStyle(.soft, for: .vertical)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .adaptiveLiquidGlass(in: panelShape)
        .shadow(
            color: .black.opacity(colorScheme.panelShadowOpacity),
            radius: colorScheme.panelShadowRadius,
            y: colorScheme.panelShadowY
        )
    }
}

private struct FloatingSidebarFileRow: View {
    let item: ModelItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onReload: () -> Void
    let onQuickLook: () -> Void
    let onReveal: () -> Void
    let onCopyPath: () -> Void
    let onRemove: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(item.format.accentColor.opacity(isSelected ? 0.24 : 0.14))
                    .frame(width: 28, height: 28)
                Image(systemName: item.format.symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(item.format.accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 5) {
                    Text(item.format.badgeText)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(item.format.accentColor)
                    Text("·")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Text(item.fileSizeText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 4)

            if isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("从列表移除（⌘⌫）")
                .accessibilityLabel("移除 \(item.name)")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.20))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.8)
                    }
            } else if isHovered {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture(perform: onSelect)
        .help(item.url.path)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            Button("重新加载", systemImage: "arrow.clockwise", action: onReload)
            Button("快速查看", systemImage: "eye", action: onQuickLook)
            Divider()
            Button("在 Finder 中显示", systemImage: "finder", action: onReveal)
            Button("复制文件路径", systemImage: "doc.on.doc", action: onCopyPath)
            Divider()
            Button("从列表移除", systemImage: "trash", role: .destructive, action: onRemove)
        }
    }
}

private struct CanvasCursorRegion: NSViewRepresentable {
    let bridge: ViewportBridge

    func makeNSView(context: Context) -> RegionView {
        let view = RegionView()
        view.bridge = bridge
        bridge.attach(cursorRegion: view)
        return view
    }

    func updateNSView(_ nsView: RegionView, context: Context) {}

    final class RegionView: NSView {
        weak var bridge: ViewportBridge?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            bridge?.viewport?.refreshPointerCursor()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            bridge?.viewport?.refreshPointerCursor()
        }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            bridge?.viewport?.refreshPointerCursor()
        }
    }
}

/// 中间开放视口覆盖层：空白处完全透传事件至底层 Metal 视口，仅在顶部与底部放置悬浮液态玻璃微件。
private struct CenterViewportOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: WorkspaceModel

    var body: some View {
        VStack(spacing: 0) {
            LiquidGlassStatusPill(model: model)
                .padding(.top, 4)

            if model.isMeasuring {
                Text("点击模型上的两点 · Esc 退出")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .adaptiveLiquidGlass(in: Capsule())
                    .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                if !model.drawingSheets.isEmpty {
                    SolidWorksDrawingView(sheets: model.drawingSheets)
                        .id(model.selectedID)
                } else {
                    Spacer()
                    if !model.hasModel && !model.isLoading {
                        LiquidGlassEmptyStage(model: model)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
                    }
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity)
            .background { CanvasCursorRegion(bridge: model.viewportBridge) }

            if model.hasModel {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        LiquidGlassAxisOrb(model: model)
                        Spacer(minLength: 6)
                        LiquidGlassViewDock(model: model)
                        Spacer(minLength: 6)
                        LiquidGlassDimensionsBadge(model: model)
                    }

                    VStack(alignment: .trailing, spacing: 6) {
                        LiquidGlassViewDock(model: model)

                        HStack(spacing: 8) {
                            LiquidGlassAxisOrb(model: model)
                            Spacer(minLength: 6)
                            LiquidGlassDimensionsBadge(model: model)
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 2)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.36, bounce: 0.14), value: model.hasModel)
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.36, bounce: 0.14), value: model.isLoading)
    }
}

/// 右侧悬浮大圆角液态玻璃检视器面板。
private struct FloatingInspectorGlassPanel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var model: WorkspaceModel

    private let panelShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("模型检视器")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.36, bounce: 0.14)) {
                        model.showInspector = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(colorScheme.surfaceControlFill, in: Circle())
                }
                .buttonStyle(.plain)
                .help("隐藏模型检视器（⌥⌘I）")
                .accessibilityLabel("隐藏模型检视器")
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()
                .opacity(0.35)
                .padding(.horizontal, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.selectedItem?.format == .sldasm {
                        inspectorSection("装配体引用") {
                            VStack(alignment: .leading, spacing: 6) {
                                Button("指定引用文件夹…", systemImage: "folder.badge.plus") {
                                    model.chooseAssemblyReferenceFolder()
                                }
                                if let folder = model.assemblyReferenceFolder {
                                    Text(folder.path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .truncationMode(.middle)
                                    Button("恢复自动查找") { model.clearAssemblyReferenceFolder() }
                                }
                                if !model.missingAssemblyParts.isEmpty {
                                    DisclosureGroup("缺失的零件文件") {
                                        ForEach(model.missingAssemblyParts, id: \.self) { part in
                                            Text(part).textSelection(.enabled)
                                        }
                                    }
                                    .font(.caption)
                                }
                            }
                        }
                    }
                    if model.hasModel {
                        inspectorSection("包围盒尺寸（\(model.dimensionUnit)）") {
                            VStack(spacing: 6) {
                                DimensionAxisRow(axis: "X", value: model.dimensionX, color: .red)
                                DimensionAxisRow(axis: "Y", value: model.dimensionY, color: .green)
                                DimensionAxisRow(axis: "Z", value: model.dimensionZ, color: .blue)

                                Button {
                                    model.copyDimensions()
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: model.copiedFeedback ? "checkmark.circle.fill" : "doc.on.doc")
                                            .foregroundStyle(model.copiedFeedback ? .green : .primary)
                                        Text(model.copiedFeedback ? "已复制尺寸" : "复制尺寸")
                                    }
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background {
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(colorScheme.surfaceControlFill)
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .strokeBorder(colorScheme.surfaceControlStroke, lineWidth: 0.6)
                                            }
                                    }
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 4)
                            }
                        }
                    }

                    if model.showsDimensions && !model.importedDimensions.isEmpty {
                        inspectorSection("STEP 工程尺寸") {
                            LazyVStack(alignment: .leading, spacing: 5) {
                                ForEach(model.importedDimensions.indices, id: \.self) { index in
                                    Text(model.importedDimensions[index].text)
                                        .font(.system(size: 12, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }

                    inspectorSection("显示与环境") {
                        VStack(spacing: 9) {
                            inspectorToggleRow("显示模型边线", isOn: Binding(
                                get: { model.showsEdges },
                                set: { newValue in
                                    if newValue != model.showsEdges {
                                        model.toggleEdges()
                                    }
                                }
                            ))
                            .disabled(!model.hasEdges)

                            inspectorToggleRow("参考几何", isOn: Binding(
                                get: { model.showsReferenceGeometry },
                                set: { newValue in
                                    if newValue != model.showsReferenceGeometry {
                                        model.toggleReferenceGeometry()
                                    }
                                }
                            ))
                            .disabled(!model.hasReferenceGeometry)

                            inspectorToggleRow("相机平滑过渡", isOn: $model.enableCameraAnimations)
                        }
                        .font(.system(size: 12.5))
                    }

                    if model.hasModel {
                        inspectorSection("快捷视角") {
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                                ForEach(StandardView.allCases) { view in
                                    let selected = model.activeStandardView == view
                                    Button {
                                        model.setStandardView(view)
                                    } label: {
                                        Text(view.rawValue)
                                            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                            .foregroundStyle(selected ? .white : .primary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 6)
                                            .background(
                                                selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(colorScheme.surfaceControlFill),
                                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .help("\(view.rawValue)视图（⌘\(view.shortcutDigit)）")
                                }

                                Button {
                                    model.fit()
                                } label: {
                                    Text("适应窗口")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                        .background(colorScheme.surfaceControlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .help("适应窗口（⌘0）")
                            }
                        }

                        inspectorSection("几何统计") {
                            VStack(spacing: 6) {
                                if model.pointCount > 0 {
                                    statRow("点云点数", value: model.pointCount.formatted())
                                } else {
                                    statRow("三角面片", value: model.triangleCount.formatted())
                                }
                                if model.edgeSegmentCount > 0 {
                                    statRow("模型边线", value: model.edgeSegmentCount.formatted())
                                }
                                if model.lineSegmentCount > 0 {
                                    statRow("线框线段", value: model.lineSegmentCount.formatted())
                                }
                            }
                        }
                    }

                    if let item = model.selectedItem {
                        inspectorSection("文件信息") {
                            VStack(alignment: .leading, spacing: 6) {
                                statRow("格式", value: item.format.displayName)
                                statRow("大小", value: item.fileSizeText)

                                Text(item.url.path)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                    .padding(.top, 2)

                                HStack(spacing: 8) {
                                    Button("在 Finder 中显示") {
                                        model.revealInFinder(item.url)
                                    }
                                    .font(.system(size: 11.5, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 5)
                                    .background(colorScheme.surfaceControlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .buttonStyle(.plain)

                                    Button("复制路径") {
                                        model.copyFilePath(item.url)
                                    }
                                    .font(.system(size: 11.5, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(colorScheme.surfaceControlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .buttonStyle(.plain)
                                }
                                .padding(.top, 2)
                            }
                        }
                    }
                }
                .padding(14)
            }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .adaptiveLiquidGlass(in: panelShape)
        .shadow(
            color: .black.opacity(colorScheme.panelShadowOpacity),
            radius: colorScheme.panelShadowRadius,
            y: colorScheme.panelShadowY
        )
    }

    @ViewBuilder
    private func inspectorSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func statRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
        }
    }

    private func inspectorToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5))
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

private struct DimensionAxisRow: View {
    let axis: String
    let value: Double
    let color: Color

    var body: some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                Text(axis)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(value.formatted(.number.precision(.fractionLength(0...3))))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
        }
    }
}
