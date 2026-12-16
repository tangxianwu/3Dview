import AppKit
import Metal
import simd

@main
@MainActor
enum MeasurementChecks {
    static func waitForLoad(_ model: WorkspaceModel) async {
        for _ in 0..<1000 {
            if model.hasModel || model.loadError != nil { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out loading model")
    }

    static func mouse(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView, window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    static func click(_ point: NSPoint, in viewport: Viewport, window: NSWindow) {
        viewport.mouseDown(with: mouse(.leftMouseDown, at: point, in: viewport, window: window))
        viewport.mouseUp(with: mouse(.leftMouseUp, at: point, in: viewport, window: window))
    }

    static func checkPLY(in directory: URL, viewport: Viewport) async throws {
        let device = viewport.device!
        let ascii = directory.appendingPathComponent("concave.PLY")
        try Data("""
        ply
        format ascii 1.0
        element vertex 5
        property uchar red
        property double z
        property double x
        property double y
        property uchar green
        property uchar blue
        element face 1
        property list uchar int vertex_index
        end_header
        255 0 0 0 0 0
        255 0 4 0 0 0
        255 0 4 4 0 0
        255 0 2 1 0 0
        255 0 0 4 0 0
        5 0 1 2 3 4

        """.utf8).write(to: ascii)
        precondition(WorkspaceModel.isSupportedModel(ascii) && ModelFormat.from(url: ascii) == .ply)
        let mesh = try await RenderMesh.load(ascii, device: device)
        precondition(mesh.triangleCount == 3 && mesh.pointCount == 0)
        precondition(mesh.dimensions == SIMD3(4, 4, 0) && mesh.dimensionUnit == "文件单位")
        let vertices = mesh.vertices!.contents().assumingMemoryBound(to: STEPVertex.self)
        let indices = mesh.indices!.contents().assumingMemoryBound(to: UInt32.self)
        precondition(vertices[0].color.x == 1 && vertices[0].color.y == 0)
        var area: Float = 0
        for i in stride(from: 0, to: mesh.indexCount, by: 3) {
            let a = vertices[Int(indices[i])].position
            let b = vertices[Int(indices[i + 1])].position
            let c = vertices[Int(indices[i + 2])].position
            area += abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2
        }
        precondition(abs(area - 1.25) < 0.001, "Concavity must be preserved")

        for littleEndian in [true, false] {
            let order = littleEndian ? "little" : "big"
            let url = directory.appendingPathComponent("points-\(order).ply")
            var data = Data("""
            ply
            format binary_\(order)_endian 1.0
            element vertex 2
            property float x
            property float y
            property float z
            property uchar red
            property uchar green
            property uchar blue
            end_header

            """.utf8)
            for x: Float in [0, 10] {
                for coordinate in [x, 0, 0] {
                    var bits = littleEndian ? coordinate.bitPattern.littleEndian : coordinate.bitPattern.bigEndian
                    withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
                }
                data.append(contentsOf: [0, 255, 0])
            }
            try data.write(to: url)
            let cloud = try await RenderMesh.load(url, device: device)
            precondition(cloud.pointCount == 2 && cloud.triangleCount == 0 && cloud.indices == nil)
            precondition(cloud.dimensions == SIMD3(10, 0, 0))
            let points = cloud.vertices!.contents().assumingMemoryBound(to: STEPVertex.self)
            precondition(points[0].color.y == 1 && points[1].position.x == 1)
            viewport.show(cloud, from: .top, animated: false)
            let projected = viewport.projectMeasurementPoint(SIMD3(1, 0, 0))
            precondition(viewport.pickMeasurementPoint(at: projected) == SIMD3(1, 0, 0))

            try Data(data.dropLast()).write(to: url)
            do {
                _ = try await RenderMesh.load(url, device: device)
                preconditionFailure("Truncated PLY must be rejected")
            } catch is ModelError {
            }
        }
        print("PASS PLY concave mesh, vertex RGB, both binary byte orders, point picking and truncated data")
    }

    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let urls = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL }
        let step = urls[0], obj = urls[1]
        let viewport = try Viewport(device: MTLCreateSystemDefaultDevice()!)
        viewport.usesDarkAppearance = true
        precondition(viewport.clearColor.red < 0.1)
        viewport.usesDarkAppearance = false
        precondition(viewport.clearColor.red > 0.6)
        print("PASS immediate viewport palette updates")
        let frame = NSRect(x: 0, y: 0, width: 820, height: 520)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        viewport.frame = frame
        window.contentView = viewport

        let model = WorkspaceModel()
        model.viewportBridge.attach(viewport: viewport)
        model.openFiles([step, obj])
        await waitForLoad(model)
        precondition(model.hasModel, model.loadError ?? "STEP load failed")
        precondition(model.importedDimensions.count == 1)
        let thickness = model.importedDimensions[0].text
        precondition(thickness.hasPrefix("厚度 20 ") && thickness.contains("mm"), thickness)
        precondition(thickness.contains("+0.2") && thickness.contains("−0.1"), thickness)
        precondition(model.dimensionX == 20 && model.dimensionY == 30 && model.dimensionZ == 40)
        print("PASS STEP PMI: \(thickness) and XYZ 20 × 30 × 40 mm")

        viewport.setView(.top, animated: false)
        viewport.showsDimensions = true
        viewport.isMeasuring = true
        let unit = Float(2 / simd_length(SIMD3<Double>(20, 30, 40)))
        let left = viewport.projectMeasurementPoint(SIMD3(-5, 0, 20) * unit)
        let right = viewport.projectMeasurementPoint(SIMD3(5, 0, 20) * unit)
        precondition(viewport.pickMeasurementPoint(at: NSPoint(x: -50, y: -50)) == nil)
        click(left, in: viewport, window: window)
        precondition(viewport.measurementDistance == nil)
        click(right, in: viewport, window: window)
        let distance = viewport.measurementDistance ?? -1
        precondition(abs(distance - 10) < 0.001, "Unexpected distance \(distance)")
        click(left, in: viewport, window: window)
        precondition(viewport.measurementDistance == nil, "Third point starts a new distance")
        print("PASS interactive point picking: \(distance) mm")

        var menuRequests = 0
        viewport.onContextMenuRequest = { _, _ in
            menuRequests += 1
            return nil
        }
        let origin = viewport.projectMeasurementPoint(.zero)
        let jitter = NSPoint(x: origin.x + 2, y: origin.y)
        let movedPoint = NSPoint(x: origin.x + 16, y: origin.y)
        viewport.rightMouseDown(with: mouse(.rightMouseDown, at: origin, in: viewport, window: window))
        viewport.rightMouseDragged(with: mouse(.rightMouseDragged, at: jitter, in: viewport, window: window))
        viewport.rightMouseUp(with: mouse(.rightMouseUp, at: jitter, in: viewport, window: window))
        precondition(menuRequests == 1 && viewport.projectMeasurementPoint(.zero) == origin, "Right-click jitter moved the model")

        viewport.rightMouseDown(with: mouse(.rightMouseDown, at: origin, in: viewport, window: window))
        viewport.rightMouseDragged(with: mouse(.rightMouseDragged, at: movedPoint, in: viewport, window: window))
        let afterPan = viewport.projectMeasurementPoint(.zero)
        precondition(afterPan != origin)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        viewport.rightMouseDragged(with: mouse(.rightMouseDragged, at: origin, in: viewport, window: window))
        viewport.rightMouseUp(with: mouse(.rightMouseUp, at: origin, in: viewport, window: window))
        precondition(menuRequests == 1 && viewport.projectMeasurementPoint(.zero) == afterPan, "Drag survived loss of focus")
        print("PASS right-click jitter and cancelled drag")

        let axis = AxisView(frame: NSRect(x: 0, y: 0, width: 52, height: 52))
        viewport.addSubview(axis)
        axis.viewport = viewport
        var selectedView: StandardView?
        axis.onSelectView = { selectedView = $0 }
        let axisCenter = NSPoint(x: 26, y: 26)
        let blank = NSPoint(x: 4, y: 26)
        precondition(axis.hitTest(blank) == nil)
        axis.mouseDown(with: mouse(.leftMouseDown, at: axisCenter, in: axis, window: window))
        axis.mouseUp(with: mouse(.leftMouseUp, at: blank, in: axis, window: window))
        precondition(selectedView == nil)
        axis.mouseDown(with: mouse(.leftMouseDown, at: axisCenter, in: axis, window: window))
        axis.mouseUp(with: mouse(.leftMouseUp, at: axisCenter, in: axis, window: window))
        precondition(selectedView == .isometric)
        axis.removeFromSuperview()
        print("PASS axis blank hit and press–release behavior")

        model.selectFile(obj)
        await waitForLoad(model)
        precondition(model.hasModel && model.dimensionUnit == "文件单位")
        let moved = step.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: step, to: moved)
        defer { try? FileManager.default.moveItem(at: moved, to: step) }

        model.selectFile(step)
        precondition(model.hasModel && model.importedDimensions.count == 1, "Expected cached STEP without file IO")
        model.selectFile(obj)
        precondition(model.hasModel && model.importedDimensions.isEmpty, "Expected cached OBJ")
        model.reloadFile(step)
        await waitForLoad(model)
        precondition(model.selectedID == step && !model.hasModel && model.loadError != nil, "Reload on an unselected item should access the file")
        print("PASS instant switching, cache metadata and explicit reload")

        if urls.count > 2 {
            let robot = urls[2]
            let startRead = DispatchTime.now().uptimeNanoseconds
            model.openFiles([robot])
            await waitForLoad(model)
            let cold = Double(DispatchTime.now().uptimeNanoseconds - startRead) / 1_000_000
            precondition(model.hasModel, model.loadError ?? "Benchmark model did not load")
            var samples: [Double] = []
            for _ in 0..<30 {
                model.selectFile(obj)
                let start = DispatchTime.now().uptimeNanoseconds
                model.selectFile(robot)
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                precondition(model.hasModel)
            }
            let median = samples.sorted()[samples.count / 2]
            print("BENCH workspace first selection \(cold) ms, cached median \(median) ms, ratio \(cold / median)x")
        }
        try await checkPLY(in: step.deletingLastPathComponent(), viewport: viewport)
        _ = window
    }
}
