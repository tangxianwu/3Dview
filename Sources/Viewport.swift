import AppKit
import MetalKit
import QuartzCore
import simd

/// 预设的标准工程视角。
enum StandardView: String, CaseIterable, Identifiable, Hashable, Sendable {
    case isometric = "等轴测"
    case front = "前视"
    case back = "后视"
    case left = "左视"
    case right = "右视"
    case top = "俯视"
    case bottom = "仰视"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .isometric: "等轴"
        case .front: "前"
        case .back: "后"
        case .left: "左"
        case .right: "右"
        case .top: "俯"
        case .bottom: "仰"
        }
    }

    var symbolName: String {
        switch self {
        case .isometric: "cube"
        case .front: "square.inset.filled"
        case .back: "square.dashed.inset.filled"
        case .left: "arrow.left.square"
        case .right: "arrow.right.square"
        case .top: "arrow.down.square"
        case .bottom: "arrow.up.square"
        }
    }

    var shortcutDigit: String {
        switch self {
        case .isometric: "1"
        case .front: "2"
        case .back: "3"
        case .left: "4"
        case .right: "5"
        case .top: "6"
        case .bottom: "7"
        }
    }

    var rotation: simd_quatf {
        let back: SIMD3<Float> = switch self {
        case .isometric: SIMD3(1.0, -1.4, 0.94)
        case .front: SIMD3(0, -1, 0)
        case .back: SIMD3(0, 1, 0)
        case .left: SIMD3(-1, 0, 0)
        case .right: SIMD3(1, 0, 0)
        case .top: SIMD3(0, 0, 1)
        case .bottom: SIMD3(0, 0, -1)
        }
        let referenceUp: SIMD3<Float> = switch self {
        case .top: SIMD3(0, 1, 0)
        case .bottom: SIMD3(0, -1, 0)
        default: SIMD3(0, 0, 1)
        }
        let z = simd_normalize(back)
        let x = simd_normalize(simd_cross(referenceUp, z))
        let y = simd_cross(z, x)
        return simd_quatf(simd_float3x3(columns: (x, y, z)))
    }
}

struct ModelError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ImportedDimension {
    let text: String
    let anchor: SIMD3<Float>?

    init(_ dimension: STEPDimension) {
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...6))
        let prefix: String = switch dimension.kind {
        case STEPDimensionDiameter: "⌀"
        case STEPDimensionRadius: "R"
        case STEPDimensionThickness: "厚度 "
        default: ""
        }
        let unit = dimension.kind == STEPDimensionAngle ? "°" : " mm"
        let nominal = dimension.value.formatted(format)
        let value: String
        if dimension.hasRange {
            value = "\(dimension.lower.formatted(format))–\(dimension.upper.formatted(format))"
        } else if dimension.hasTolerance {
            value = "\(nominal) +\(abs(dimension.upper).formatted(format))/−\(abs(dimension.lower).formatted(format))"
        } else {
            value = nominal
        }
        text = prefix + value + unit
        anchor = dimension.hasAnchor ? SIMD3(dimension.anchor.x, dimension.anchor.y, dimension.anchor.z) : nil
    }
}

struct RenderMesh {
    let vertices: (any MTLBuffer)?
    let indices: (any MTLBuffer)?
    let indexCount: Int
    let edges: (any MTLBuffer)?
    let edgeVertexCount: Int
    var lines: (any MTLBuffer)? = nil
    var lineVertexCount = 0
    let dimensions: SIMD3<Double>
    let halfExtents: SIMD3<Float>
    var dimensionUnit: String
    var notice: String? = nil
    var missingAssemblyParts: [String] = []
    var hasReferenceGeometry = false
    var importedDimensions: [ImportedDimension] = []
    var pointCount = 0

    var triangleCount: Int { indexCount / 3 }
    var edgeSegmentCount: Int { edgeVertexCount / 2 }
    var lineSegmentCount: Int { lineVertexCount / 2 }

    @concurrent static func load(_ url: URL, device: any MTLDevice,
                                 showReferences: Bool = false,
                                 assemblyReferenceFolder: URL? = nil) async throws -> sending RenderMesh {
        let type = url.pathExtension.lowercased()
        if type == "dwg" { return try DWGImport.load(url, device: device) }
        if type == "sldasm" {
            let directory = try SolidWorksImport.makeWorkingDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let assembly = try SolidWorksImport.prepareAssembly(url, in: directory,
                                                                referenceFolder: assemblyReferenceFolder)
            var mesh = try await load(assembly.file, device: device)
            mesh.dimensionUnit = "mm"
            mesh.notice = assembly.missing > 0
                ? "装配体中有 \(assembly.missing) 个可见零部件缺少可读取的几何。"
                : "装配体显示为三维网格。"
            mesh.missingAssemblyParts = assembly.missingParts
            return mesh
        }
        if type == "sldprt" {
            let directory = try SolidWorksImport.makeWorkingDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let converted = try SolidWorksImport.preparePart(url, in: directory)
            var mesh = try await load(converted, device: device, showReferences: showReferences)
            mesh.notice = "SOLIDWORKS 转换预览。部分特征或曲面可能缺失。"
            return mesh
        }
        var message = [CChar](repeating: 0, count: 512)
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.flatMap {
                if type == "ply" { return ply_read($0, &message, message.count) }
                return step_read($0, showReferences, &message, message.count)
            }
        }
        guard let result else {
            let description = message.withUnsafeBufferPointer { buffer in
                buffer.baseAddress.map { String(cString: $0) } ?? ""
            }
            throw ModelError(message: description.isEmpty ? "无法访问该文件。" : description)
        }
        defer { step_free(result) }

        let geometry = step_geometry(result)
        let verticesSize = geometry.vertexCount * MemoryLayout<STEPVertex>.stride
        let indicesSize = geometry.indexCount * MemoryLayout<UInt32>.stride
        let edgesSize = geometry.edgeVertexCount * MemoryLayout<STEPPoint>.stride

        guard max(verticesSize, indicesSize, edgesSize) <= device.maxBufferLength,
              let vertexData = geometry.vertices,
              let vertices = device.makeBuffer(bytes: vertexData, length: verticesSize, options: .storageModeShared)
        else { throw ModelError(message: "模型超出当前设备可用的图形内存。") }

        var indices: (any MTLBuffer)?
        if indicesSize > 0, let indexData = geometry.indices {
            guard let buffer = device.makeBuffer(bytes: indexData, length: indicesSize, options: .storageModeShared)
            else { throw ModelError(message: "图形内存不足，无法加载模型面片。") }
            indices = buffer
        }

        var edges: (any MTLBuffer)?
        if edgesSize > 0, let edgeData = geometry.edges {
            guard let buffer = device.makeBuffer(bytes: edgeData, length: edgesSize, options: .storageModeShared)
            else { throw ModelError(message: "图形内存不足，无法加载模型边线。") }
            edges = buffer
        }
        let importedDimensions = UnsafeBufferPointer(start: geometry.dimensions, count: geometry.dimensionCount)
            .map(ImportedDimension.init)
        return RenderMesh(
            vertices: vertices, indices: indices, indexCount: geometry.indexCount,
            edges: edges, edgeVertexCount: geometry.edgeVertexCount,
            dimensions: SIMD3(geometry.width, geometry.depth, geometry.height),
            halfExtents: SIMD3(geometry.halfExtents.x, geometry.halfExtents.y, geometry.halfExtents.z),
            dimensionUnit: ["obj", "stl", "brep", "ply"].contains(type) ? "文件单位" : "mm",
            notice: geometry.hasReferenceGeometry && !showReferences ? "已隐藏运动范围参考几何，可在视图控制中恢复显示。" : nil,
            hasReferenceGeometry: geometry.hasReferenceGeometry, importedDimensions: importedDimensions,
            pointCount: type == "ply" && geometry.indexCount == 0 ? geometry.vertexCount : 0
        )
    }
}

private struct BackgroundUniforms {
    var topColor: SIMD4<Float>
    var bottomColor: SIMD4<Float>
    var glowColor: SIMD4<Float>
    var params: SIMD4<Float>
}

private struct CameraUniforms {
    var right: SIMD4<Float>
    var up: SIMD4<Float>
    var back: SIMD4<Float>
    var projection: SIMD4<Float>
}

private struct CameraTransition {
    let startRotation: simd_quatf
    let targetRotation: simd_quatf
    let startPan: SIMD2<Float>
    let targetPan: SIMD2<Float>
    let startHalfHeight: Float
    let targetHalfHeight: Float
    let startTime: CFTimeInterval
    let duration: CFTimeInterval
}

final class Viewport: MTKView, MTKViewDelegate {
    private let queue: any MTLCommandQueue
    private let backgroundPipeline: any MTLRenderPipelineState
    private let surfacePipeline: any MTLRenderPipelineState
    private let pointPipeline: any MTLRenderPipelineState
    private let edgePipeline: any MTLRenderPipelineState
    private let backgroundDepth: any MTLDepthStencilState
    private let surfaceDepth: any MTLDepthStencilState
    private let edgeDepth: any MTLDepthStencilState

    private var mesh: RenderMesh?
    private var rotation = StandardView.isometric.rotation
    private var pan = SIMD2<Float>.zero
    private var halfHeight: Float = 1.25
    private var dragPoint: NSPoint?
    private var isDragging = false
    private var pointerStart: NSPoint?
    private var pointerButton: Int?
    weak var cursorRegion: NSView?
    private var needsInitialFit = false
    private var redrawScheduled = false
    private var drawRetryCount = 0
    private var activeTransition: CameraTransition?

    private lazy var dimensionOverlay = DimensionOverlay(viewport: self)
    private var measurementPoints: [SIMD3<Float>] = []

    var showsDimensions = false {
        didSet {
            guard showsDimensions != oldValue else { return }
            dimensionOverlay.isHidden = !showsDimensions
            dimensionOverlay.needsDisplay = true
        }
    }
    var isMeasuring = false {
        didSet {
            guard isMeasuring != oldValue else { return }
            cancelPointerInteraction()
            if isMeasuring { measurementPoints.removeAll() }
            dimensionOverlay.needsDisplay = true
            refreshPointerCursor()
        }
    }

    var orientation: simd_quatf { rotation }
    var onCameraChange: (() -> Void)?
    var onManualOrbit: (() -> Void)?
    var onContextMenuRequest: ((NSEvent, NSView) -> NSMenu?)?

    var showsEdges = true { didSet { requestRedraw() } }
    var prefersReducedMotion = false
    var prefersReducedTransparency = false { didSet { requestRedraw() } }
    var prefersIncreasedContrast = false { didSet { requestRedraw() } }
    var hasEdges: Bool { mesh?.edges != nil }

    init(device: any MTLDevice) throws {
        let samples = device.supportsTextureSampleCount(4) ? 4 : 1
        let format = MTLPixelFormat.bgra8Unorm_srgb
        guard let queue = device.makeCommandQueue(),
              let shaderURL = Bundle.main.url(forResource: "Viewport", withExtension: "metal")
        else { throw ModelError(message: "无法初始化 Metal 渲染器。") }
        self.queue = queue

        let source = try String(contentsOf: shaderURL, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.colorAttachments[0].pixelFormat = format
        pipeline.depthAttachmentPixelFormat = .depth32Float
        pipeline.rasterSampleCount = samples

        pipeline.vertexFunction = library.makeFunction(name: "backgroundVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "backgroundFragment")
        backgroundPipeline = try device.makeRenderPipelineState(descriptor: pipeline)

        pipeline.vertexFunction = library.makeFunction(name: "surfaceVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "surfaceFragment")
        surfacePipeline = try device.makeRenderPipelineState(descriptor: pipeline)

        pipeline.vertexFunction = library.makeFunction(name: "pointVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "pointFragment")
        pointPipeline = try device.makeRenderPipelineState(descriptor: pipeline)

        pipeline.vertexFunction = library.makeFunction(name: "edgeVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "edgeFragment")
        edgePipeline = try device.makeRenderPipelineState(descriptor: pipeline)

        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .always
        depth.isDepthWriteEnabled = false
        guard let backgroundDepth = device.makeDepthStencilState(descriptor: depth)
        else { throw ModelError(message: "无法创建背景深度状态。") }
        self.backgroundDepth = backgroundDepth

        depth.depthCompareFunction = .less
        depth.isDepthWriteEnabled = true
        guard let surfaceDepth = device.makeDepthStencilState(descriptor: depth)
        else { throw ModelError(message: "无法创建深度缓冲。") }
        self.surfaceDepth = surfaceDepth

        depth.depthCompareFunction = .lessEqual
        depth.isDepthWriteEnabled = false
        guard let edgeDepth = device.makeDepthStencilState(descriptor: depth)
        else { throw ModelError(message: "无法创建边线深度缓冲。") }
        self.edgeDepth = edgeDepth

        super.init(frame: .zero, device: device)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        delegate = self
        colorPixelFormat = format
        depthStencilPixelFormat = .depth32Float
        sampleCount = samples
        clearDepth = 1
        framebufferOnly = true
        (layer as? CAMetalLayer)?.isOpaque = true
        isPaused = true
        enableSetNeedsDisplay = true
        setAccessibilityLabel("三维模型视口")
        setAccessibilityHelp("拖动旋转，按住 Shift 或右键拖动平移，双指捏合或滚动缩放，双击适应窗口，右键轻点打开快捷菜单。")
        dimensionOverlay.frame = bounds
        dimensionOverlay.autoresizingMask = [.width, .height]
        dimensionOverlay.isHidden = true
        addSubview(dimensionOverlay)
        updateClearColor()
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var usesDarkAppearance = false {
        didSet {
            guard usesDarkAppearance != oldValue else { return }
            updateClearColor()
        }
    }

    private func updateClearColor() {
        appearance = NSAppearance(named: usesDarkAppearance ? .darkAqua : .aqua)
        clearColor = usesDarkAppearance ? MTLClearColorMake(0.032, 0.044, 0.065, 1)
                                  : MTLClearColorMake(0.66, 0.71, 0.78, 1)
        dimensionOverlay.needsDisplay = true
        requestRedraw()
    }

    private func currentBackgroundUniforms() -> BackgroundUniforms {
        let reduceTrans = prefersReducedTransparency || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let highContrast = prefersIncreasedContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let dark = usesDarkAppearance
        var top = dark ? SIMD3<Float>(0.066, 0.098, 0.142) : SIMD3<Float>(0.73, 0.78, 0.84)
        var bottom = dark ? SIMD3<Float>(0.034, 0.052, 0.080) : SIMD3<Float>(0.55, 0.61, 0.69)
        let glow = dark ? SIMD3<Float>(0.12, 0.22, 0.34) : SIMD3<Float>(0.20, 0.22, 0.25)
        let glowStrength: Float = reduceTrans ? 0.0 : (dark ? 0.22 : 0.20)
        let vignetteStrength: Float = dark
            ? (reduceTrans || highContrast ? 0.02 : 0.12)
            : (reduceTrans || highContrast ? 0.0 : 0.08)

        if reduceTrans {
            let flat = (top + bottom) * 0.5
            top = flat
            bottom = flat
        }

        return BackgroundUniforms(
            topColor: SIMD4(top, 1),
            bottomColor: SIMD4(bottom, 1),
            glowColor: SIMD4(glow, 1),
            params: SIMD4(glowStrength, vignetteStrength, 0, 0)
        )
    }

    func show(_ mesh: RenderMesh, from view: StandardView = .isometric, animated: Bool = false) {
        self.mesh = mesh
        measurementPoints.removeAll()
        cancelPointerInteraction()
        refreshPointerCursor()
        dimensionOverlay.needsDisplay = true
        if bounds.width < 40 || bounds.height < 40 {
            cancelCameraAnimation()
            rotation = view.rotation.normalized
            pan = .zero
            halfHeight = 1.25
            needsInitialFit = true
            changed()
        } else {
            needsInitialFit = false
            setView(view, animated: animated)
        }
    }

    func clear() {
        cancelCameraAnimation()
        needsInitialFit = false
        mesh = nil
        measurementPoints.removeAll()
        cancelPointerInteraction()
        refreshPointerCursor()
        dimensionOverlay.needsDisplay = true
        requestRedraw()
    }

    func setView(_ view: StandardView, animated: Bool = true) {
        let targetRotation = view.rotation
        let targetHalfHeight = fittedHalfHeight(for: targetRotation) ?? halfHeight
        animateCamera(toRotation: targetRotation, pan: .zero, halfHeight: targetHalfHeight, animated: animated)
    }

    private var aspect: Float { Float(max(bounds.width, 1) / max(bounds.height, 1)) }

    private func fittedHalfHeight(for targetRotation: simd_quatf) -> Float? {
        guard let mesh, bounds.width >= 40, bounds.height >= 40 else { return nil }
        let right = targetRotation.act(SIMD3(1, 0, 0))
        let up = targetRotation.act(SIMD3(0, 1, 0))
        let horizontal = simd_dot(abs(right), mesh.halfExtents)
        let vertical = simd_dot(abs(up), mesh.halfExtents)
        return max(vertical, horizontal / aspect, 0.001) * 1.24
    }

    func fit(animated: Bool = true) {
        guard let targetHalfHeight = fittedHalfHeight(for: rotation) else { return }
        animateCamera(toRotation: rotation, pan: .zero, halfHeight: targetHalfHeight, animated: animated)
    }

    func zoomBy(_ factor: Float, animated: Bool = true) {
        guard mesh != nil else { return }
        let targetHalfHeight = min(max(halfHeight * factor, 0.00005), 500)
        animateCamera(toRotation: rotation, pan: pan, halfHeight: targetHalfHeight, duration: 0.24, animated: animated)
    }

    private func animateCamera(toRotation targetRotation: simd_quatf,
                               pan targetPan: SIMD2<Float>,
                               halfHeight targetHalfHeight: Float,
                               duration: CFTimeInterval = 0.38,
                               animated: Bool) {
        let reduceMotion = prefersReducedMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animated || reduceMotion {
            cancelCameraAnimation()
            rotation = targetRotation.normalized
            pan = targetPan
            halfHeight = targetHalfHeight
            changed()
            return
        }
        activeTransition = CameraTransition(
            startRotation: rotation,
            targetRotation: targetRotation.normalized,
            startPan: pan,
            targetPan: targetPan,
            startHalfHeight: halfHeight,
            targetHalfHeight: targetHalfHeight,
            startTime: CACurrentMediaTime(),
            duration: duration
        )
        isPaused = false
    }

    private func cancelCameraAnimation() {
        guard activeTransition != nil else { return }
        activeTransition = nil
        isPaused = true
    }

    private func advanceCameraAnimationIfNeeded() {
        guard let transition = activeTransition else { return }
        let elapsed = CACurrentMediaTime() - transition.startTime
        let progress = min(max(elapsed / transition.duration, 0), 1)
        // 临界阻尼弹簧归一化响应曲线（无过冲、顺滑收尾）
        let omega = 9.0
        let rawMax = 1.0 - (1.0 + omega) * exp(-omega)
        let raw = 1.0 - (1.0 + omega * progress) * exp(-omega * progress)
        let eased = Float(min(max(raw / rawMax, 0), 1))

        let startVec = transition.startRotation.vector
        let targetVec = transition.targetRotation.vector
        let shortestTarget = simd_dot(startVec, targetVec) < 0
            ? simd_quatf(vector: -targetVec)
            : transition.targetRotation
        rotation = simd_slerp(transition.startRotation, shortestTarget, eased).normalized
        pan = simd_mix(transition.startPan, transition.targetPan, SIMD2(repeating: eased))
        let logStart = log(max(transition.startHalfHeight, 0.00005))
        let logTarget = log(max(transition.targetHalfHeight, 0.00005))
        halfHeight = exp(logStart + (logTarget - logStart) * eased)
        if showsDimensions { dimensionOverlay.needsDisplay = true }
        onCameraChange?()

        if progress >= 1 {
            rotation = transition.targetRotation
            pan = transition.targetPan
            halfHeight = transition.targetHalfHeight
            activeTransition = nil
            isPaused = true
            if showsDimensions { dimensionOverlay.needsDisplay = true }
        onCameraChange?()
            requestRedraw()
        }
    }

    func requestRedraw() {
        needsDisplay = true
        layer?.setNeedsDisplay()
        guard isPaused, !redrawScheduled else { return }
        redrawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.redrawScheduled = false
            guard self.isPaused,
                  self.window != nil,
                  self.bounds.width >= 2,
                  self.bounds.height >= 2 else { return }
            self.draw()
        }
    }

    private func changed() {
        requestRedraw()
        if showsDimensions { dimensionOverlay.needsDisplay = true }
        onCameraChange?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cancelPointerInteraction()
        let center = NotificationCenter.default
        let observedNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didExposeNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didChangeScreenNotification
        ]
        for name in observedNames {
            center.removeObserver(self, name: name, object: nil)
        }
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(windowDidResignKey(_:)),
                               name: NSWindow.didResignKeyNotification, object: window)
            for name in observedNames {
                center.addObserver(self, selector: #selector(handleWindowRedrawNotification(_:)), name: name, object: window)
            }
            requestRedraw()
        }
    }

    @objc private func handleWindowRedrawNotification(_ notification: Notification) {
        requestRedraw()
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        cancelPointerInteraction()
    }

    override func layout() {
        super.layout()
        applyInitialFitIfReady()
        requestRedraw()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        applyInitialFitIfReady()
        requestRedraw()
    }

    private func applyInitialFitIfReady() {
        guard needsInitialFit, mesh != nil, bounds.width >= 40, bounds.height >= 40 else { return }
        needsInitialFit = false
        fit(animated: false)
    }

    func draw(in view: MTKView) {
        advanceCameraAnimationIfNeeded()
        guard let descriptor = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
            if window != nil, bounds.width >= 2, bounds.height >= 2, drawRetryCount < 8 {
                drawRetryCount += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.requestRedraw()
                }
            }
            return
        }
        drawRetryCount = 0

        var bgUniforms = currentBackgroundUniforms()
        encoder.setRenderPipelineState(backgroundPipeline)
        encoder.setDepthStencilState(backgroundDepth)
        encoder.setFragmentBytes(&bgUniforms, length: MemoryLayout<BackgroundUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        if let mesh {
            let right = rotation.act(SIMD3(1, 0, 0))
            let up = rotation.act(SIMD3(0, 1, 0))
            let back = rotation.act(SIMD3(0, 0, 1))
            var camera = CameraUniforms(
                right: SIMD4(right.x, right.y, right.z, pan.x),
                up: SIMD4(up.x, up.y, up.z, pan.y),
                back: SIMD4(back.x, back.y, back.z, 0),
                projection: SIMD4(1 / (halfHeight * aspect), 1 / halfHeight, 0, 0)
            )
            encoder.setVertexBytes(&camera, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            if let vertices = mesh.vertices, let indices = mesh.indices {
                encoder.setFrontFacing(.counterClockwise)
                encoder.setRenderPipelineState(surfacePipeline)
                encoder.setDepthStencilState(surfaceDepth)
                encoder.setVertexBuffer(vertices, offset: 0, index: 0)
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount,
                                              indexType: .uint32, indexBuffer: indices, indexBufferOffset: 0)
            } else if let vertices = mesh.vertices, mesh.pointCount > 0 {
                encoder.setRenderPipelineState(pointPipeline)
                encoder.setDepthStencilState(surfaceDepth)
                encoder.setVertexBuffer(vertices, offset: 0, index: 0)
                encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: mesh.pointCount)
            }
            if mesh.lines != nil || (showsEdges && mesh.edges != nil) {
                encoder.setRenderPipelineState(edgePipeline)
                encoder.setDepthStencilState(edgeDepth)
                encoder.setDepthBias(-0.00008, slopeScale: 0, clamp: 0)
                if let lines = mesh.lines {
                    var color: SIMD4<Float> = usesDarkAppearance ? SIMD4(0.55, 0.73, 0.92, 1) : SIMD4(0.046, 0.11, 0.19, 1)
                    encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    encoder.setVertexBuffer(lines, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: mesh.lineVertexCount)
                }
                if showsEdges, let edges = mesh.edges {
                    var color = SIMD4<Float>(0.034, 0.062, 0.098, 1)
                    encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    encoder.setVertexBuffer(edges, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: mesh.edgeVertexCount)
                }
            }
        }
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    override var acceptsFirstResponder: Bool { true }

    private var interactionCursor: NSCursor {
        if isDragging { return .closedHand }
        return isMeasuring ? .crosshair : .openHand
    }

    private var canvasCursorRect: NSRect {
        guard mesh != nil, let window, let cursorRegion,
              cursorRegion.window === window else { return .zero }
        return visibleRect
            .intersection(convert(window.contentLayoutRect, from: nil))
            .intersection(convert(cursorRegion.bounds, from: cursorRegion))
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let rect = canvasCursorRect
        if !rect.isEmpty { addCursorRect(rect, cursor: interactionCursor) }
    }

    func refreshPointerCursor() {
        guard let window else { return }
        window.invalidateCursorRects(for: self)
        let pointer = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if window.isKeyWindow, canvasCursorRect.contains(pointer) { interactionCursor.set() }
    }

    private func beginPointerInteraction(_ event: NSEvent) {
        guard mesh != nil, pointerButton == nil else { return }
        cancelCameraAnimation()
        let point = convert(event.locationInWindow, from: nil)
        pointerStart = point
        dragPoint = point
        pointerButton = event.buttonNumber
    }

    private func cancelPointerInteraction() {
        let didDrag = isDragging
        pointerButton = nil
        pointerStart = nil
        dragPoint = nil
        isDragging = false
        if didDrag { refreshPointerCursor() }
    }

    override func mouseDown(with event: NSEvent) {
        guard mesh != nil, pointerButton == nil else { return }
        if !isMeasuring, event.clickCount == 2 {
            fit(animated: true)
        } else {
            beginPointerInteraction(event)
        }
    }

    override func rightMouseDown(with event: NSEvent) { beginPointerInteraction(event) }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { beginPointerInteraction(event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard pointerButton == event.buttonNumber else { return }
        if isMeasuring, !isDragging, let pointerStart {
            let point = convert(event.locationInWindow, from: nil)
            if hypot(point.x - pointerStart.x, point.y - pointerStart.y) <= 4 { measure(at: point) }
        }
        cancelPointerInteraction()
    }

    override func rightMouseUp(with event: NSEvent) {
        guard pointerButton == event.buttonNumber, let pointerStart else { return }
        let point = convert(event.locationInWindow, from: nil)
        let wasClick = !isDragging && hypot(point.x - pointerStart.x, point.y - pointerStart.y) <= 4
        cancelPointerInteraction()
        if wasClick, let menu = onContextMenuRequest?(event, self) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        if pointerButton == event.buttonNumber { cancelPointerInteraction() }
    }

    override func mouseDragged(with event: NSEvent) {
        continuePointerInteraction(event, panning: event.modifierFlags.contains(.shift))
    }

    override func rightMouseDragged(with event: NSEvent) { continuePointerInteraction(event, panning: true) }

    override func otherMouseDragged(with event: NSEvent) { continuePointerInteraction(event, panning: true) }

    private func continuePointerInteraction(_ event: NSEvent, panning: Bool) {
        guard pointerButton == event.buttonNumber, let pointerStart else { return }
        if !isDragging {
            let point = convert(event.locationInWindow, from: nil)
            guard hypot(point.x - pointerStart.x, point.y - pointerStart.y) > 4 else { return }
            isDragging = true
            refreshPointerCursor()
        }
        drag(event, panning: panning)
    }

    private func drag(_ event: NSEvent, panning: Bool) {
        guard let previous = dragPoint else { return }
        let next = convert(event.locationInWindow, from: nil)
        dragPoint = next
        if panning {
            shift(x: next.x - previous.x, y: next.y - previous.y)
        } else {
            let delta = simd_quatf(from: arcball(next), to: arcball(previous))
            rotation = (rotation * delta).normalized
            onManualOrbit?()
            changed()
        }
    }

    private func measure(at point: NSPoint) {
        guard let picked = pickMeasurementPoint(at: point) else { return }
        if measurementPoints.count == 2 { measurementPoints.removeAll() }
        measurementPoints.append(picked)
        dimensionOverlay.needsDisplay = true
    }

    var measurementDistance: Double? {
        guard let mesh, measurementPoints.count == 2 else { return nil }
        let delta = SIMD3<Double>(measurementPoints[1] - measurementPoints[0])
        return simd_length(delta) * simd_length(mesh.dimensions) / 2
    }

    func projectMeasurementPoint(_ point: SIMD3<Float>) -> NSPoint {
        let p = rotation.inverse.act(point)
        let scale = CGFloat(Float(bounds.height) / (2 * halfHeight))
        return NSPoint(x: bounds.midX + CGFloat(p.x + pan.x) * scale,
                       y: bounds.midY + CGFloat(p.y + pan.y) * scale)
    }

    func pickMeasurementPoint(at point: NSPoint) -> SIMD3<Float>? {
        guard let mesh, bounds.height > 0 else { return nil }
        let unitsPerPoint = 2 * halfHeight / Float(bounds.height)
        let x = Float(point.x - bounds.midX) * unitsPerPoint - pan.x
        let y = Float(point.y - bounds.midY) * unitsPerPoint - pan.y
        let origin = rotation.act(SIMD3(x, y, 2))
        let direction = rotation.act(SIMD3(0, 0, -1))
        if let buffer = mesh.vertices, mesh.pointCount > 0 {
            let vertices = buffer.contents().assumingMemoryBound(to: STEPVertex.self)
            var bestOffset = (6 * unitsPerPoint) * (6 * unitsPerPoint)
            var bestDepth = Float.infinity
            var nearest: SIMD3<Float>?
            for i in 0..<mesh.pointCount {
                let vertex = vector(vertices[i].position)
                let delta = vertex - origin
                let depth = simd_dot(delta, direction)
                let offset = simd_length_squared(delta - depth * direction)
                if offset < bestOffset || (offset == bestOffset && depth < bestDepth) {
                    bestOffset = offset
                    bestDepth = depth
                    nearest = vertex
                }
            }
            return nearest
        }

        var depth = Float.infinity
        var hit: SIMD3<Float>?
        var nearestCorner: SIMD3<Float>?
        if let vertexBuffer = mesh.vertices, let indexBuffer = mesh.indices {
            let vertices = vertexBuffer.contents().assumingMemoryBound(to: STEPVertex.self)
            let indices = indexBuffer.contents().assumingMemoryBound(to: UInt32.self)
            for i in stride(from: 0, to: mesh.indexCount, by: 3) {
                let a = vector(vertices[Int(indices[i])].position)
                let b = vector(vertices[Int(indices[i + 1])].position)
                let c = vector(vertices[Int(indices[i + 2])].position)
                guard let t = rayTriangleDepth(origin: origin, direction: direction, a: a, b: b, c: c),
                      t < depth else { continue }
                depth = t
                let intersection = origin + t * direction
                hit = intersection
                nearestCorner = [a, b, c].min { lhs, rhs in
                    simd_length_squared(lhs - intersection) < simd_length_squared(rhs - intersection)
                }
            }
        }

        if let wire = mesh.lines {
            let values = wire.contents().assumingMemoryBound(to: STEPPoint.self)
            var bestOffset: CGFloat = 7
            var lineHit: SIMD3<Float>?
            for i in stride(from: 0, to: mesh.lineVertexCount, by: 2) {
                let a = vector(values[i])
                let b = vector(values[i + 1])
                let start = projectMeasurementPoint(a)
                let end = projectMeasurementPoint(b)
                let dx = end.x - start.x, dy = end.y - start.y
                let length = dx * dx + dy * dy
                guard length > 0 else { continue }
                let t = min(1, max(0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / length))
                let offset = hypot(start.x + t * dx - point.x, start.y + t * dy - point.y)
                let candidate = a + Float(t) * (b - a)
                guard offset <= bestOffset, simd_dot(candidate - origin, direction) <= depth + unitsPerPoint else { continue }
                bestOffset = offset
                lineHit = candidate
            }
            if let lineHit { return lineHit }
        }
        if let nearestCorner {
            let projected = projectMeasurementPoint(nearestCorner)
            if hypot(projected.x - point.x, projected.y - point.y) <= 6 { return nearestCorner }
        }
        return hit
    }

    fileprivate var measurementAnnotations: [DimensionAnnotation] {
        guard showsDimensions, let mesh else { return [] }
        let h = mesh.halfExtents
        let axes = ["X", "Y", "Z"]
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...3))
        let viewDirection = rotation.act(SIMD3<Float>(0, 0, 1))
        let corner = SIMD3(viewDirection.x >= 0 ? h.x : -h.x,
                           viewDirection.y >= 0 ? h.y : -h.y,
                           viewDirection.z >= 0 ? h.z : -h.z)
        var annotations = [DimensionAnnotation]()
        for axis in 0..<3 where mesh.dimensions[axis] > 0 {
            var other = corner
            other[axis] = -corner[axis]
            let text = "\(axes[axis]) \(mesh.dimensions[axis].formatted(format)) \(mesh.dimensionUnit)"
            annotations.append(DimensionAnnotation(text: text, from: corner, to: other))
        }
        for dimension in mesh.importedDimensions {
            if let anchor = dimension.anchor {
                annotations.append(DimensionAnnotation(text: dimension.text, from: anchor))
            }
        }
        if let first = measurementPoints.first {
            if let length = measurementDistance {
                let second = measurementPoints[1]
                annotations.append(DimensionAnnotation(text: "\(length.formatted(format)) \(mesh.dimensionUnit)",
                                                       from: first, to: second, isMeasurement: true))
            } else {
                annotations.append(DimensionAnnotation(text: "点 1", from: first, isMeasurement: true))
            }
        }
        return annotations
    }

    private func arcball(_ point: NSPoint) -> SIMD3<Float> {
        let diameter = max(min(bounds.width, bounds.height), 1) * 0.85
        let x = Float(2 * (point.x - bounds.midX) / diameter)
        let y = Float(2 * (point.y - bounds.midY) / diameter)
        let radiusSquared = x * x + y * y
        let z = radiusSquared < 0.5 ? sqrt(1 - radiusSquared) : 0.5 / sqrt(radiusSquared)
        return simd_normalize(SIMD3(x, y, z))
    }

    private func shift(x: CGFloat, y: CGFloat) {
        pan += SIMD2(Float(x), Float(y)) * (2 * halfHeight / Float(max(bounds.height, 1)))
        changed()
    }

    private func zoom(_ multiplier: Float, around point: NSPoint) {
        guard mesh != nil else { return }
        cancelCameraAnimation()
        let nextHeight = min(max(halfHeight * multiplier, 0.00005), 500)
        let anchor = SIMD2(Float(point.x - bounds.midX), Float(point.y - bounds.midY))
        pan += anchor * (2 * (nextHeight - halfHeight) / Float(max(bounds.height, 1)))
        halfHeight = nextHeight
        changed()
    }

    override func scrollWheel(with event: NSEvent) {
        guard mesh != nil else { return }
        cancelCameraAnimation()
        if event.modifierFlags.contains(.shift) {
            shift(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        } else {
            let speed: Float = event.hasPreciseScrollingDeltas ? 0.006 : 0.065
            let exponent = max(-2, min(2, -Float(event.scrollingDeltaY) * speed))
            zoom(exp(exponent), around: convert(event.locationInWindow, from: nil))
        }
    }

    override func magnify(with event: NSEvent) {
        cancelCameraAnimation()
        zoom(exp(-Float(event.magnification)), around: convert(event.locationInWindow, from: nil))
    }
}

private func vector(_ point: STEPPoint) -> SIMD3<Float> {
    SIMD3(point.x, point.y, point.z)
}

func rayTriangleDepth(origin: SIMD3<Float>, direction: SIMD3<Float>,
                      a: SIMD3<Float>, b: SIMD3<Float>, c: SIMD3<Float>) -> Float? {
    let ab = b - a
    let ac = c - a
    let cross = simd_cross(direction, ac)
    let det = simd_dot(ab, cross)
    guard abs(det) > 1e-15 else { return nil }
    let delta = origin - a
    let u = simd_dot(delta, cross) / det
    guard u >= -1e-6, u <= 1 + 1e-6 else { return nil }
    let q = simd_cross(delta, ab)
    let v = simd_dot(direction, q) / det
    guard v >= -1e-6, u + v <= 1 + 1e-6 else { return nil }
    let distance = simd_dot(ac, q) / det
    return distance >= 0 ? distance : nil
}

private struct DimensionAnnotation {
    let text: String
    let from: SIMD3<Float>
    var to: SIMD3<Float>?
    var isMeasurement = false
}

private final class DimensionOverlay: NSView {
    private weak var viewport: Viewport?

    init(viewport: Viewport) {
        self.viewport = viewport
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let viewport else { return }
        let annotations = viewport.measurementAnnotations
        var occupied: [NSRect] = []
        for annotation in annotations.reversed() {
            let from = viewport.projectMeasurementPoint(annotation.from)
            let to = annotation.to.map(viewport.projectMeasurementPoint)
            let ink = annotation.isMeasurement ? NSColor.systemOrange : NSColor.controlAccentColor
            let text = NSAttributedString(string: annotation.text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ])
            let center = to.map { NSPoint(x: (from.x + $0.x) / 2, y: (from.y + $0.y) / 2) } ?? from
            guard bounds.insetBy(dx: 3, dy: 3).contains(center) else { continue }
            let size = text.size()
            var label = NSRect(x: center.x - size.width / 2 - 6, y: center.y + 7, width: size.width + 12, height: size.height + 6)
            label.origin.x = min(max(label.minX, 4), max(4, bounds.width - label.width - 4))
            for _ in 0..<4 where occupied.contains(where: { $0.intersects(label) }) {
                label.origin.y += label.height + 3
            }
            if label.maxY > bounds.maxY - 4 || occupied.contains(where: { $0.intersects(label) }) { continue }
            occupied.append(label.insetBy(dx: -3, dy: -2))
            ink.setStroke()
            ink.setFill()
            if let to {
                let line = NSBezierPath()
                line.move(to: from)
                line.line(to: to)
                line.lineWidth = 1.5
                line.stroke()
            }
            for point in [from, to].compactMap({ $0 }) {
                NSBezierPath(ovalIn: NSRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)).fill()
            }
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect: label, xRadius: 6, yRadius: 6).fill()
            text.draw(at: NSPoint(x: label.minX + 6, y: label.minY + 3))
        }
    }
}

/// 可交互三维坐标方位球（内嵌于液态玻璃球体中），点击轴端或原点即可平滑切换工程标准视角。
final class AxisView: NSView {
    weak var viewport: Viewport?
    var onSelectView: ((StandardView) -> Void)?

    private enum HitTarget: Equatable {
        case origin
        case axis(StandardView)
    }

    private var hoveredTarget: HitTarget? {
        didSet {
            if hoveredTarget != oldValue {
                needsDisplay = true
                toolTip = switch hoveredTarget {
                case .origin: "切换为等轴测视图（⌘1）"
                case .axis(let view): "切换为\(view.rawValue)视图（⌘\(view.shortcutDigit)）"
                case nil: "点击坐标轴或原点切换标准视图"
                }
            }
        }
    }

    private var trackingArea: NSTrackingArea?
    private var pressedTarget: HitTarget?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInActiveApp, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard visibleRect.contains(local), hitTarget(at: local) != nil else { return nil }
        return self
    }

    private enum AxisLetter {
        case x, y, z

        var strokes: [[NSPoint]] {
            switch self {
            case .x:
                [[NSPoint(x: -1, y: -1), NSPoint(x: 1, y: 1)],
                 [NSPoint(x: -1, y: 1), NSPoint(x: 1, y: -1)]]
            case .y:
                [[NSPoint(x: -1, y: 1), .zero, NSPoint(x: 1, y: 1)],
                 [.zero, NSPoint(x: 0, y: -1)]]
            case .z:
                [[NSPoint(x: -1, y: 1), NSPoint(x: 1, y: 1),
                  NSPoint(x: -1, y: -1), NSPoint(x: 1, y: -1)]]
            }
        }

        func draw(center: NSPoint, highlighted: Bool) {
            let halfWidth: CGFloat = highlighted ? 2.8 : 2.4
            let halfHeight: CGFloat = highlighted ? 3.5 : 3.1
            let path = NSBezierPath()
            for stroke in strokes {
                for (index, point) in stroke.enumerated() {
                    let destination = NSPoint(x: center.x + point.x * halfWidth,
                                              y: center.y + point.y * halfHeight)
                    if index == 0 { path.move(to: destination) }
                    else { path.line(to: destination) }
                }
            }
            path.lineWidth = highlighted ? 1.6 : 1.35
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }
    }

    private func projectedAxes() -> [(label: AxisLetter, view: StandardView, direction: SIMD3<Float>, color: NSColor)] {
        guard let viewport else { return [] }
        let rotation = viewport.orientation.inverse
        let defs: [(AxisLetter, StandardView, SIMD3<Float>, NSColor)] = [
            (.x, .right, SIMD3(1, 0, 0), .systemRed),
            (.y, .back, SIMD3(0, 1, 0), .systemGreen),
            (.z, .top, SIMD3(0, 0, 1), .systemBlue)
        ]
        return defs.map { ($0.0, $0.1, rotation.act($0.2), $0.3) }
            .sorted { $0.2.z < $1.2.z }
    }

    private func hitTarget(at point: NSPoint) -> HitTarget? {
        let origin = NSPoint(x: bounds.midX, y: bounds.midY)
        let axes = projectedAxes()
        guard !axes.isEmpty else { return nil }
        if hypot(point.x - origin.x, point.y - origin.y) <= 6 { return .origin }
        for entry in axes.reversed() {
            let x = CGFloat(entry.direction.x)
            let y = CGFloat(entry.direction.y)
            let tip = NSPoint(x: origin.x + 13.5 * x, y: origin.y + 13.5 * y)
            if hypot(point.x - tip.x, point.y - tip.y) <= 8.5 {
                return .axis(entry.view)
            }
        }
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hoveredTarget = hitTarget(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        hoveredTarget = nil
    }

    override func mouseDown(with event: NSEvent) {
        pressedTarget = hitTarget(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedTarget = nil }
        guard let pressedTarget, pressedTarget == hitTarget(at: convert(event.locationInWindow, from: nil))
        else { return }
        switch pressedTarget {
        case .axis(let view): onSelectView?(view)
        case .origin: onSelectView?(.isometric)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let axes = projectedAxes()
        guard !axes.isEmpty else { return }
        let origin = NSPoint(x: bounds.midX, y: bounds.midY)

        for entry in axes {
            let x = CGFloat(entry.direction.x)
            let y = CGFloat(entry.direction.y)
            let isBack = entry.direction.z < -0.15
            let isHovered = hoveredTarget == .axis(entry.view)
            let end = NSPoint(x: origin.x + 13 * x, y: origin.y + 13 * y)
            let alpha: CGFloat = isHovered ? 1.0 : (isBack ? 0.55 : 0.96)
            let strokeColor = entry.color.withAlphaComponent(alpha)

            let path = NSBezierPath()
            path.move(to: origin)
            path.line(to: end)
            path.lineWidth = isHovered ? 2.1 : 1.5
            path.lineCapStyle = .round
            strokeColor.setStroke()
            path.stroke()

            let dotRadius: CGFloat = isHovered ? 3.0 : 2.0
            strokeColor.setFill()
            NSBezierPath(ovalIn: NSRect(
                x: end.x - dotRadius, y: end.y - dotRadius,
                width: dotRadius * 2, height: dotRadius * 2
            )).fill()

            if abs(x) + abs(y) > 0.22 || isHovered {
                let labelCenter = NSPoint(x: origin.x + 19.5 * x, y: origin.y + 19.5 * y)
                entry.label.draw(center: labelCenter, highlighted: isHovered)
            }
        }

        let originRadius: CGFloat = hoveredTarget == .origin ? 2.8 : 2.0
        let originColor: NSColor = hoveredTarget == .origin ? .controlAccentColor : .secondaryLabelColor
        originColor.setFill()
        NSBezierPath(ovalIn: NSRect(
            x: origin.x - originRadius, y: origin.y - originRadius,
            width: originRadius * 2, height: originRadius * 2
        )).fill()
    }
}
