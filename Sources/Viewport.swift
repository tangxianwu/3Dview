import AppKit
import MetalKit
import simd

enum StandardView: String, CaseIterable {
    case isometric = "等轴测"
    case front = "前视"
    case back = "后视"
    case left = "左视"
    case right = "右视"
    case top = "俯视"
    case bottom = "仰视"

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
    let dimensionUnit: String
    var notice: String? = nil
    var hasReferenceGeometry = false

    @concurrent static func load(_ url: URL, device: any MTLDevice,
                                 showReferences: Bool = false) async throws -> sending RenderMesh {
        let type = url.pathExtension.lowercased()
        if type == "dwg" { return try DWGImport.load(url, device: device) }
        var message = [CChar](repeating: 0, count: 512)
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.flatMap { step_read($0, showReferences, &message, message.count) }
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
              let vertexData = geometry.vertices, let indexData = geometry.indices,
              let vertices = device.makeBuffer(bytes: vertexData, length: verticesSize, options: .storageModeShared),
              let indices = device.makeBuffer(bytes: indexData, length: indicesSize, options: .storageModeShared)
        else { throw ModelError(message: "模型超出当前设备可用的图形内存。") }

        var edges: (any MTLBuffer)?
        if edgesSize > 0, let edgeData = geometry.edges {
            guard let buffer = device.makeBuffer(bytes: edgeData, length: edgesSize, options: .storageModeShared)
            else { throw ModelError(message: "图形内存不足，无法加载模型边线。") }
            edges = buffer
        }
        return RenderMesh(
            vertices: vertices, indices: indices, indexCount: geometry.indexCount,
            edges: edges, edgeVertexCount: geometry.edgeVertexCount,
            dimensions: SIMD3(geometry.width, geometry.depth, geometry.height),
            halfExtents: SIMD3(geometry.halfExtents.x, geometry.halfExtents.y, geometry.halfExtents.z),
            dimensionUnit: ["obj", "stl", "brep"].contains(type) ? "文件单位" : "mm",
            notice: geometry.hasReferenceGeometry && !showReferences ? "已隐藏运动范围参考几何，可在顶栏「视图」菜单中显示。" : nil,
            hasReferenceGeometry: geometry.hasReferenceGeometry
        )
    }
}

private struct CameraUniforms {
    var right: SIMD4<Float>
    var up: SIMD4<Float>
    var back: SIMD4<Float>
    var projection: SIMD4<Float>
}

final class Viewport: MTKView, MTKViewDelegate {
    private let queue: any MTLCommandQueue
    private let surfacePipeline: any MTLRenderPipelineState
    private let edgePipeline: any MTLRenderPipelineState
    private let surfaceDepth: any MTLDepthStencilState
    private let edgeDepth: any MTLDepthStencilState

    private var mesh: RenderMesh?
    private var rotation = StandardView.isometric.rotation
    private var pan = SIMD2<Float>.zero
    private var halfHeight: Float = 1.25
    private var dragPoint: NSPoint?

    var orientation: simd_quatf { rotation }
    var onCameraChange: (() -> Void)?
    var showsEdges = true { didSet { needsDisplay = true } }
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
        pipeline.vertexFunction = library.makeFunction(name: "surfaceVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "surfaceFragment")
        surfacePipeline = try device.makeRenderPipelineState(descriptor: pipeline)
        pipeline.vertexFunction = library.makeFunction(name: "edgeVertex")
        pipeline.fragmentFunction = library.makeFunction(name: "edgeFragment")
        edgePipeline = try device.makeRenderPipelineState(descriptor: pipeline)

        let depth = MTLDepthStencilDescriptor()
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
        delegate = self
        colorPixelFormat = format
        depthStencilPixelFormat = .depth32Float
        sampleCount = samples
        clearDepth = 1
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        setAccessibilityLabel("STEP 三维模型视口")
        setAccessibilityHelp("拖动旋转，按住 Shift 拖动平移，双指捏合或滚动缩放，双击适应窗口。")
        updateBackground()
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateBackground() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        clearColor = isDark ? MTLClearColorMake(0.032, 0.044, 0.065, 1)
                            : MTLClearColorMake(0.89, 0.92, 0.96, 1)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    func show(_ mesh: RenderMesh, from view: StandardView = .isometric) {
        self.mesh = mesh
        setView(view)
    }

    func clear() {
        mesh = nil
        needsDisplay = true
    }

    func setView(_ view: StandardView) {
        rotation = view.rotation
        fit()
    }

    private var aspect: Float { Float(max(bounds.width, 1) / max(bounds.height, 1)) }

    func fit() {
        guard let mesh else { return }
        let right = rotation.act(SIMD3(1, 0, 0))
        let up = rotation.act(SIMD3(0, 1, 0))
        let horizontal = simd_dot(abs(right), mesh.halfExtents)
        let vertical = simd_dot(abs(up), mesh.halfExtents)
        halfHeight = max(vertical, horizontal / aspect, 0.001) * 1.24
        pan = .zero
        changed()
    }

    private func changed() {
        needsDisplay = true
        onCameraChange?()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { needsDisplay = true }

    func draw(in view: MTKView) {
        guard let descriptor = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }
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
            }
            if mesh.lines != nil || (showsEdges && mesh.edges != nil) {
                encoder.setRenderPipelineState(edgePipeline)
                encoder.setDepthStencilState(edgeDepth)
                encoder.setDepthBias(-0.00008, slopeScale: 0, clamp: 0)
                if let lines = mesh.lines {
                    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    var color: SIMD4<Float> = isDark ? SIMD4(0.55, 0.73, 0.92, 1) : SIMD4(0.046, 0.11, 0.19, 1)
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

    override func mouseDown(with event: NSEvent) {
        guard mesh != nil else { return }
        if event.clickCount == 2 { fit() }
        dragPoint = convert(event.locationInWindow, from: nil)
    }

    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func otherMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func mouseUp(with event: NSEvent) { dragPoint = nil }
    override func rightMouseUp(with event: NSEvent) { dragPoint = nil }
    override func otherMouseUp(with event: NSEvent) { dragPoint = nil }
    override func rightMouseDragged(with event: NSEvent) { drag(event, panning: true) }
    override func otherMouseDragged(with event: NSEvent) { drag(event, panning: true) }
    override func mouseDragged(with event: NSEvent) {
        drag(event, panning: event.modifierFlags.contains(.shift))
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
            changed()
        }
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
        let nextHeight = min(max(halfHeight * multiplier, 0.00005), 500)
        let anchor = SIMD2(Float(point.x - bounds.midX), Float(point.y - bounds.midY))
        pan += anchor * (2 * (nextHeight - halfHeight) / Float(max(bounds.height, 1)))
        halfHeight = nextHeight
        changed()
    }

    override func scrollWheel(with event: NSEvent) {
        guard mesh != nil else { return }
        if event.modifierFlags.contains(.shift) {
            shift(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        } else {
            let speed: Float = event.hasPreciseScrollingDeltas ? 0.006 : 0.065
            let exponent = max(-2, min(2, -Float(event.scrollingDeltaY) * speed))
            zoom(exp(exponent), around: convert(event.locationInWindow, from: nil))
        }
    }

    override func magnify(with event: NSEvent) {
        zoom(exp(-Float(event.magnification)), around: convert(event.locationInWindow, from: nil))
    }
}

final class AxisView: NSView {
    weak var viewport: Viewport?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let viewport else { return }
        let rotation = viewport.orientation.inverse
        let origin = NSPoint(x: bounds.midX, y: bounds.midY)
        let axes: [(String, SIMD3<Float>, NSColor)] = [
            ("X", SIMD3(1, 0, 0), .systemRed),
            ("Y", SIMD3(0, 1, 0), .systemGreen),
            ("Z", SIMD3(0, 0, 1), .systemBlue)
        ]
        for (label, direction, color) in axes.map({ ($0.0, rotation.act($0.1), $0.2) })
            .sorted(by: { $0.1.z < $1.1.z }) {
            let x = CGFloat(direction.x)
            let y = CGFloat(direction.y)
            let end = NSPoint(x: origin.x + 20 * x, y: origin.y + 20 * y)
            let path = NSBezierPath()
            path.move(to: origin)
            path.line(to: end)
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: end.x - 2, y: end.y - 2, width: 4, height: 4)).fill()
            if abs(x) + abs(y) > 0.22 {
                let text = NSAttributedString(string: label, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold),
                    .foregroundColor: color
                ])
                text.draw(at: NSPoint(x: origin.x + 29 * x - text.size().width / 2,
                                      y: origin.y + 29 * y - text.size().height / 2))
            }
        }
        NSColor.secondaryLabelColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: origin.x - 2, y: origin.y - 2, width: 4, height: 4)).fill()
    }
}
