import AppKit
import SwiftUI

/// 液态玻璃材质风格。
enum AdaptiveGlassKind {
    case regular
    case clear
}

/// 遵循 macOS 26 原生 Liquid Glass 与无障碍规范（减弱透明度 / 增强对比度）的通用材质修饰器。
struct AdaptiveLiquidGlassModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    let tint: Color?
    let interactive: Bool
    let kind: AdaptiveGlassKind
    let shape: S

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background {
                    shape
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay {
                            if let tint {
                                shape.fill(tint.opacity(0.16))
                            }
                        }
                }
                .overlay {
                    shape.strokeBorder(
                        contrast == .increased ? Color.primary.opacity(0.55) : Color.primary.opacity(0.16),
                        lineWidth: contrast == .increased ? 1.25 : 0.8
                    )
                }
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        } else {
            let base: Glass = (kind == .clear ? .clear : .regular)
            let effectiveTint = tint ?? (colorScheme == .light ? Color.white.opacity(0.28) : nil)
            let configured = base.tint(effectiveTint).interactive(interactive)
            content
                .glassEffect(configured, in: shape)
                .overlay {
                    if contrast == .increased {
                        shape.strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
                    } else {
                        shape.strokeBorder(
                            colorScheme == .light ? Color.black.opacity(0.09) : Color.white.opacity(0.10),
                            lineWidth: colorScheme == .light ? 0.6 : 0.5
                        )
                    }
                }
        }
    }
}

extension View {
    func adaptiveLiquidGlass<S: InsettableShape>(
        tint: Color? = nil,
        interactive: Bool = false,
        kind: AdaptiveGlassKind = .regular,
        in shape: S
    ) -> some View {
        modifier(AdaptiveLiquidGlassModifier(tint: tint, interactive: interactive, kind: kind, shape: shape))
    }
}

/// 将交互式 AppKit 三维坐标方位球接入 SwiftUI。
struct AxisRepresentable: NSViewRepresentable {
    let bridge: ViewportBridge
    let onSelectView: (StandardView) -> Void

    func makeNSView(context: Context) -> AxisView {
        let view = AxisView()
        view.onSelectView = onSelectView
        bridge.attach(axisView: view)
        return view
    }

    func updateNSView(_ nsView: AxisView, context: Context) {
        nsView.onSelectView = onSelectView
        nsView.viewport = bridge.viewport
    }
}

/// 底部左侧悬浮的 3D 方位指示液态玻璃球。
struct LiquidGlassAxisOrb: View {
    let model: WorkspaceModel

    var body: some View {
        AxisRepresentable(bridge: model.viewportBridge) { view in
            model.setStandardView(view)
        }
        .frame(width: 52, height: 52)
        .adaptiveLiquidGlass(interactive: true, in: Circle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("三维方位球，当前\(model.activeStandardView?.rawValue ?? "自由视角")")
        .accessibilityHint("点击坐标轴端点可切换为右视、后视、俯视或等轴测视图")
    }
}

/// 底部中央悬浮的多功能液态玻璃控制岛：支持 7 视角流畅展开、适应窗口、边线切换与条件融合的参考几何开关。
struct LiquidGlassViewDock: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var dockNamespace
    @Bindable var model: WorkspaceModel

    private var springAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.42, bounce: 0.18)
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    viewSelector
                    quickToolsCluster
                }

                VStack(alignment: .trailing, spacing: 6) {
                    viewSelector
                    quickToolsCluster
                }
            }
            .padding(.horizontal, 4)
        }
        .animation(springAnimation, value: model.isViewDockExpanded)
        .animation(springAnimation, value: model.hasReferenceGeometry)
        .animation(springAnimation, value: model.activeStandardView)
    }

    private var viewSelector: some View {
        Group {
            if model.isViewDockExpanded {
                expandedViewsCluster
            } else {
                collapsedViewToggle
            }
        }
        .glassEffectTransition(.matchedGeometry)
    }

    private var collapsedViewToggle: some View {
        Button {
            withAnimation(springAnimation) {
                model.isViewDockExpanded = true
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: model.activeStandardView?.symbolName ?? "rotate.3d")
                    .font(.system(size: 13, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                Text(model.activeStandardView?.rawValue ?? "自由视角")
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .adaptiveLiquidGlass(
            tint: model.activeStandardView != nil ? .accentColor.opacity(0.18) : nil,
            interactive: true,
            in: Capsule()
        )
        .glassEffectID("viewSelector", in: dockNamespace)
        .help("展开 7 种标准工程视图（⇧⌘V）")
        .accessibilityLabel("切换标准视图，当前\(model.activeStandardView?.rawValue ?? "自由视角")")
    }

    private var expandedViewsCluster: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                standardViewButtons

                Divider()
                    .frame(height: 16)
                    .padding(.horizontal, 2)

                collapseViewToggle
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 4)], spacing: 4) {
                standardViewButtons
                collapseViewToggle
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .adaptiveLiquidGlass(interactive: true, in: RoundedRectangle(cornerRadius: 18))
        .glassEffectID("viewSelector", in: dockNamespace)
    }

    private var standardViewButtons: some View {
        ForEach(StandardView.allCases) { view in
            let isSelected = model.activeStandardView == view
            Button {
                model.setStandardView(view)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: view.symbolName)
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(view.shortTitle)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                .background {
                    if isSelected {
                        Capsule().fill(Color.accentColor.opacity(0.16))
                    }
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("\(view.rawValue)（⌘\(view.shortcutDigit)）")
            .accessibilityLabel("\(view.rawValue)视图")
        }
    }

    private var collapseViewToggle: some View {
        Button {
            withAnimation(springAnimation) {
                model.isViewDockExpanded = false
            }
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 11, weight: .bold))
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("收起标准视图栏（Esc）")
        .accessibilityLabel("收起标准视图栏")
    }

    private var quickToolsCluster: some View {
        HStack(spacing: 6) {
            Button {
                model.fit()
            } label: {
                Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .adaptiveLiquidGlass(interactive: true, in: Circle())
            .glassEffectID("fitAction", in: dockNamespace)
            .help("适应窗口（⌘0）")
            .accessibilityLabel("适应窗口")

            Button {
                model.toggleEdges()
            } label: {
                Image(systemName: model.showsEdges ? "square.dashed.inset.filled" : "square.dashed")
                    .font(.system(size: 13, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(model.showsEdges && model.hasEdges ? Color.accentColor : Color.primary)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!model.hasEdges)
            .opacity(model.hasEdges ? 1 : 0.45)
            .adaptiveLiquidGlass(
                tint: (model.showsEdges && model.hasEdges) ? .accentColor.opacity(0.20) : nil,
                interactive: true,
                in: Circle()
            )
            .glassEffectID("edgesToggle", in: dockNamespace)
            .help(model.hasEdges ? "切换模型边线（⌘E）" : "当前模型不包含几何边线")
            .accessibilityLabel(model.showsEdges ? "隐藏模型边线" : "显示模型边线")

            if model.hasReferenceGeometry {
                Button {
                    model.toggleReferenceGeometry()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: model.showsReferenceGeometry ? "cube.transparent.fill" : "cube.transparent")
                            .font(.system(size: 12.5, weight: .medium))
                            .contentTransition(.symbolEffect(.replace))
                        Text("参考几何")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(model.showsReferenceGeometry ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .adaptiveLiquidGlass(
                    tint: model.showsReferenceGeometry ? .accentColor.opacity(0.22) : nil,
                    interactive: true,
                    in: Capsule()
                )
                .glassEffectID("referenceGeometry", in: dockNamespace)
                .glassEffectTransition(.matchedGeometry)
                .help("切换显示运动范围参考几何（⌥⌘R）")
                .accessibilityLabel(model.showsReferenceGeometry ? "隐藏运动范围参考几何" : "显示运动范围参考几何")
            }
        }
    }
}

/// 顶部中央悬浮的液态玻璃状态提示胶囊（用于加载进度与参考几何 / DWG 提示）。
struct LiquidGlassStatusPill: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: WorkspaceModel

    var body: some View {
        Group {
            if model.isLoading {
                HStack(spacing: 9) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在解析 \(model.selectedItem?.name ?? "模型")…")
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 9)
                .adaptiveLiquidGlass(in: Capsule())
                .glassEffectTransition(.materialize)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            } else if let notice = model.visibleNotice {
                HStack(spacing: 9) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 13))
                    Text(notice)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)

                    if model.hasReferenceGeometry && !model.showsReferenceGeometry {
                        Button("显示参考几何") {
                            model.toggleReferenceGeometry()
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }

                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            model.isNoticeDismissed = true
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("关闭提示")
                    .accessibilityLabel("关闭提示")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .adaptiveLiquidGlass(in: Capsule())
                .glassEffectTransition(.materialize)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.36, bounce: 0.14), value: model.isLoading)
        .animation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.36, bounce: 0.14), value: model.visibleNotice)
    }
}

/// 底部右侧尺寸液态玻璃徽章，支持点击一键复制包围盒尺寸。
struct LiquidGlassDimensionsBadge: View {
    let model: WorkspaceModel

    var body: some View {
        if model.hasModel, !model.formattedDimensions.isEmpty {
            Button {
                model.copyDimensions()
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        badgeIcon
                        Text(model.copiedFeedback ? "已复制" : model.formattedDimensions)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    badgeIcon
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6.5)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .adaptiveLiquidGlass(
                tint: model.copiedFeedback ? .green.opacity(0.18) : nil,
                interactive: true,
                in: Capsule()
            )
            .help("\(model.formattedDimensions)（点击复制，⇧⌘C）")
            .accessibilityLabel("模型整体尺寸 \(model.formattedDimensions)，点击可复制")
        }
    }

    private var badgeIcon: some View {
        Image(systemName: model.copiedFeedback ? "checkmark.circle.fill" : "ruler")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(model.copiedFeedback ? Color.green : Color.secondary)
            .contentTransition(.symbolEffect(.replace))
    }
}

/// 视口中央空状态或加载失败状态的液态玻璃舞台卡片。
struct LiquidGlassEmptyStage: View {
    @Environment(\.colorScheme) private var colorScheme
    let model: WorkspaceModel

    private var isError: Bool { model.loadError != nil }

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill((isError ? Color.orange : Color.accentColor).opacity(0.14))
                    .frame(width: 68, height: 68)
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "cube.transparent")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(isError ? Color.orange : Color.accentColor)
                    .symbolRenderingMode(.hierarchical)
            }
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(isError ? "无法打开模型" : "打开三维模型")
                    .font(.title2.weight(.semibold))
                Text(model.loadError ?? "将 STEP、IGES、GLB、OBJ、STL、PLY、BREP、DWG、SLDPRT、SLDASM 或 SLDDRW 文件拖入窗口，或点击下方按钮多选打开。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }

            if !isError {
                HStack(spacing: 6) {
                    ForEach(["STEP", "IGES", "GLB", "OBJ", "STL", "PLY", "DWG"], id: \.self) { label in
                        Text(label)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Color.primary.opacity(colorScheme == .light ? 0.065 : 0.10),
                                in: Capsule()
                            )
                    }
                }
            }

            HStack(spacing: 10) {
                if isError {
                    Button {
                        model.reloadSelectedFile()
                    } label: {
                        Label("重试加载", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }

                Button {
                    model.chooseFiles()
                } label: {
                    Label("选择文件…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 30)
        .adaptiveLiquidGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(
            color: .black.opacity(colorScheme == .light ? 0.08 : 0.22),
            radius: colorScheme == .light ? 18 : 26,
            y: colorScheme == .light ? 8 : 12
        )
        .padding(24)
    }
}

/// 文件拖入窗口时的全画布液态玻璃高亮感应层。
struct LiquidGlassDropOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isTargeted: Bool

    var body: some View {
        ZStack {
            if isTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 2.5)
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.accentColor.opacity(0.08))
                    }
                    .padding(10)

                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.doc.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("释放以导入三维模型")
                        .font(.headline)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .adaptiveLiquidGlass(tint: .accentColor.opacity(0.2), in: Capsule())
                .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? .easeInOut(duration: 0.14) : .spring(duration: 0.28, bounce: 0.2), value: isTargeted)
    }
}
