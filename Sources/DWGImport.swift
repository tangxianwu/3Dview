import Foundation
import Metal
import simd

enum DWGImport {
    static func load(_ url: URL, device: any MTLDevice) throws -> RenderMesh {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/dwgread")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw ModelError(message: "找不到 DWG 读取组件。")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let decoded = directory.appendingPathComponent("drawing.json")
        let reader = Process()
        reader.executableURL = helper
        reader.arguments = ["-O", "JSON", "-o", decoded.path, url.path]
        reader.standardOutput = FileHandle.nullDevice
        reader.standardError = FileHandle.nullDevice
        try reader.run()
        reader.waitUntilExit()
        guard reader.terminationStatus == 0,
              let data = try? Data(contentsOf: decoded, options: .mappedIfSafe),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let records = json["OBJECTS"] as? [[String: Any]] else {
            throw ModelError(message: "无法读取 DWG 文件，文件可能已损坏或属于不兼容的版本。")
        }
        let header = json["HEADER"] as? [String: Any] ?? [:]
        var drawing = Drawing(records: records, modelSpace: handle(header["BLOCK_RECORD_MSPACE"]))
        drawing.read()
        return try drawing.mesh(unit: header["INSUNITS"] as? Int ?? 0, device: device)
    }
}

private func handle(_ value: Any?) -> Int? { (value as? [Int])?.last }

private func point(_ value: Any?, elevation: Double = 0) -> SIMD3<Double>? {
    guard let values = value as? [Double], values.count >= 2,
          values.prefix(3).allSatisfy(\.isFinite) else { return nil }
    return SIMD3(values[0], values[1], values.count > 2 ? values[2] : elevation)
}

private func axes(_ extrusion: Any?) -> simd_double3x3 {
    guard let direction = point(extrusion), simd_length_squared(direction) > 0 else { return matrix_identity_double3x3 }
    let z = simd_normalize(direction)
    let reference = abs(z.x) < 1.0 / 64 && abs(z.y) < 1.0 / 64 ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(0, 0, 1)
    let x = simd_normalize(simd_cross(reference, z))
    return simd_double3x3(columns: (x, simd_cross(z, x), z))
}

private struct Drawing {
    typealias Record = [String: Any]
    let roots: [Record]
    let recordsByHandle: [Int: Record]
    let owned: [Int: [Record]]
    var triangles: [SIMD3<Double>] = []
    var outlines: [SIMD3<Double>] = []
    var lines: [SIMD3<Double>] = []
    var containsACIS = false

    init(records: [Record], modelSpace: Int?) {
        var byHandle: [Int: Record] = [:]
        var byOwner: [Int: [Record]] = [:]
        var roots: [Record] = []
        for record in records {
            if let id = handle(record["handle"]) { byHandle[id] = record }
            guard record["entity"] != nil else { continue }
            if let owner = handle(record["ownerhandle"]) { byOwner[owner, default: []].append(record) }
            if record["entmode"] as? Int == 2 || (modelSpace != nil && handle(record["ownerhandle"]) == modelSpace) {
                roots.append(record)
            }
        }
        self.roots = roots
        recordsByHandle = byHandle
        owned = byOwner
    }

    mutating func read() {
        for root in roots { read(root, transform: matrix_identity_double4x4, blocks: []) }
    }

    private func children(_ record: Record, key: String) -> [Record] {
        if let refs = record[key] as? [[Int]], !refs.isEmpty {
            return refs.compactMap { $0.last.flatMap { recordsByHandle[$0] } }
        }
        return handle(record["handle"]).flatMap { owned[$0] } ?? []
    }

    private mutating func read(_ record: Record, transform: simd_double4x4, blocks: Set<Int>) {
        guard record["invisible"] as? Int != 1, let entity = record["entity"] as? String else { return }
        func world(_ p: SIMD3<Double>) -> SIMD3<Double> {
            let v = transform * SIMD4(p.x, p.y, p.z, 1)
            return SIMD3(v.x, v.y, v.z)
        }
        let ocs = axes(record["extrusion"])
        let flag = record["flag"] as? Int ?? 0
        let elevation = record["elevation"] as? Double ?? 0

        switch entity {
        case "LINE":
            if let a = point(record["start"]), let b = point(record["end"]) {
                lines.append(contentsOf: [world(a), world(b)])
            }
        case "LWPOLYLINE", "POLYLINE_2D", "POLYLINE_3D":
            let vertices = children(record, key: "vertex")
            let is3D = entity == "POLYLINE_3D"
            let points = entity == "LWPOLYLINE"
                ? (record["points"] as? [[Double]] ?? []).compactMap { point($0, elevation: elevation) }
                : vertices.compactMap {
                    guard var p = point($0["point"]) else { return nil as SIMD3<Double>? }
                    if !is3D { p.z = elevation }
                    return p
                }
            let bulges = entity == "LWPOLYLINE" ? record["bulges"] as? [Double] ?? []
                : vertices.map { $0["bulge"] as? Double ?? 0 }
            let closed = flag & (entity == "LWPOLYLINE" ? 512 : 1) != 0
            guard points.count >= 2 else { return }
            for i in 0..<(points.count - (closed ? 0 : 1)) {
                let a = points[i], b = points[(i + 1) % points.count]
                let bulge = bulges.indices.contains(i) ? bulges[i] : 0
                let segment = is3D ? [a, b] : bulgedSegment(a, b, bulge: bulge).map { ocs * $0 }
                appendSegments(segment.map(world), into: &lines)
            }
        case "ARC", "CIRCLE", "ELLIPSE":
            guard let center = point(record["center"]) else { return }
            let start = record["start_angle"] as? Double ?? 0
            let end = record["end_angle"] as? Double ?? 2 * .pi
            let sweep = positiveSweep(from: start, to: end)
            if entity == "ELLIPSE", let major = point(record["sm_axis"]),
               let ratio = record["axis_ratio"] as? Double {
                let minor = simd_cross(ocs.columns.2, major) * ratio
                appendSegments(curve(center, major, minor, start, sweep).map(world), into: &lines)
            } else if let radius = record["radius"] as? Double, radius > 0 {
                let samples = curve(center, SIMD3(radius, 0, 0), SIMD3(0, radius, 0), start, sweep)
                appendSegments(samples.map { world(ocs * $0) }, into: &lines)
            }
        case "3DFACE", "SOLID", "TRACE":
            let raw = (1...4).compactMap { point(record["corner\($0)"], elevation: elevation) }
            let corners = entity == "3DFACE" ? raw : [0, 1, 3, 2].filter(raw.indices.contains).map { ocs * raw[$0] }
            face(corners.map(world))
        case "POLYLINE_PFACE":
            let children = children(record, key: "vertex")
            let points = children.filter { $0["entity"] as? String == "VERTEX_PFACE" }.compactMap { point($0["point"]) }
            for child in children where child["entity"] as? String == "VERTEX_PFACE_FACE" {
                let refs = (child["vertind"] as? [Int] ?? []).compactMap {
                    $0 == 0 || $0 == Int.min ? nil : abs($0) - 1
                }
                if refs.allSatisfy(points.indices.contains) { face(refs.map { world(points[$0]) }) }
            }
        case "MESH":
            let points = (record["vertex"] as? [[Double]] ?? []).map { point($0) }
            let indices = record["faces"] as? [Int] ?? []
            var cursor = 0
            while cursor < indices.count {
                let size = indices[cursor]
                guard size >= 3, size <= indices.count - cursor - 1 else { break }
                let refs = indices[(cursor + 1)...(cursor + size)]
                if refs.allSatisfy(points.indices.contains) {
                    let polygon = refs.compactMap { points[$0] }
                    if polygon.count == size { face(polygon.map(world)) }
                }
                cursor += size + 1
            }
        case "INSERT":
            guard blocks.count < 24, let id = handle(record["block_header"]), !blocks.contains(id),
                  let block = recordsByHandle[id], let insertion = point(record["ins_pt"]) else { return }
            let base = point(block["base_pt"]) ?? .zero
            let scale = point(record["scale"]) ?? SIMD3(repeating: 1)
            let rotation = record["rotation"] as? Double ?? 0
            let x = ocs * SIMD3(cos(rotation), sin(rotation), 0) * scale.x
            let y = ocs * SIMD3(-sin(rotation), cos(rotation), 0) * scale.y
            let z = ocs.columns.2 * scale.z
            let origin = ocs * insertion - (x * base.x + y * base.y + z * base.z)
            let local = simd_double4x4(columns: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(origin, 1)))
            for child in children(block, key: "entities") {
                read(child, transform: transform * local, blocks: blocks.union([id]))
            }
        case "3DSOLID", "REGION", "BODY":
            containsACIS = true
        default:
            break
        }
    }

    private mutating func face(_ points: [SIMD3<Double>]) {
        var ring: [SIMD3<Double>] = []
        for p in points where ring.last != p { ring.append(p) }
        if ring.count > 1, ring.first == ring.last { ring.removeLast() }
        guard ring.count >= 3, let first = ring.first else { return }
        appendSegments(ring + [first], into: &outlines)
        // Ear clipping preserves concave faces. Use the face normal so this works on any plane.
        let normal = ring.indices.reduce(SIMD3<Double>.zero) {
            $0 + simd_cross(ring[$1] - first, ring[($1 + 1) % ring.count] - first)
        }
        func side(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ p: SIMD3<Double>) -> Double {
            simd_dot(simd_cross(b - a, p - a), normal)
        }
        while ring.count > 3 {
            guard let ear = ring.indices.first(where: { i in
                let before = (i + ring.count - 1) % ring.count, after = (i + 1) % ring.count
                let a = ring[before], b = ring[i], c = ring[after]
                return side(a, b, c) > 0 && !ring.indices.contains { j in
                    j != before && j != i && j != after &&
                        side(a, b, ring[j]) > 0 && side(b, c, ring[j]) > 0 && side(c, a, ring[j]) > 0
                }
            }) else { return }
            triangles.append(contentsOf: [ring[(ear + ring.count - 1) % ring.count], ring[ear], ring[(ear + 1) % ring.count]])
            ring.remove(at: ear)
        }
        triangles.append(contentsOf: ring)
    }

    func mesh(unit: Int, device: any MTLDevice) throws -> RenderMesh {
        guard !triangles.isEmpty || !lines.isEmpty || !outlines.isEmpty else {
            throw ModelError(message: containsACIS ? "此 DWG 只包含当前无法显示的 ACIS 几何，可从原软件导出 STEP 再查看。"
                : "此 DWG 中没有可显示的线条或网格。")
        }
        var low = SIMD3<Double>(repeating: .infinity), high = -low
        for group in [triangles, outlines, lines] {
            for p in group { low = simd_min(low, p); high = simd_max(high, p) }
        }
        let extent = high - low
        let center = low + extent * 0.5
        let radius = simd_length(extent) * 0.5
        guard radius.isFinite, radius > 0 else { throw ModelError(message: "模型尺寸无效。") }

        func normalized(_ p: SIMD3<Double>) -> STEPPoint {
            let v = (p - center) / radius
            return STEPPoint(x: Float(v.x), y: Float(v.y), z: Float(v.z))
        }
        func buffer<T>(_ values: [T]) throws -> (any MTLBuffer)? {
            guard !values.isEmpty else { return nil }
            return try values.withUnsafeBytes {
                guard $0.count <= device.maxBufferLength, let base = $0.baseAddress,
                      let result = device.makeBuffer(bytes: base, length: $0.count, options: .storageModeShared) else {
                    throw ModelError(message: "图形内存不足，无法加载模型。")
                }
                return result
            }
        }
        guard triangles.count < Int(UInt32.max) else { throw ModelError(message: "模型顶点过多，无法显示。") }
        let color = STEPPoint(x: 0.29, y: 0.45, z: 0.62)
        var vertices: [STEPVertex] = []
        vertices.reserveCapacity(triangles.count)
        for i in stride(from: 0, to: triangles.count, by: 3) {
            let a = triangles[i], b = triangles[i + 1], c = triangles[i + 2]
            let cross = simd_cross((b - a) / radius, (c - a) / radius)
            guard simd_length_squared(cross) > 0 else { continue }
            let n = simd_normalize(cross)
            let normal = STEPPoint(x: Float(n.x), y: Float(n.y), z: Float(n.z))
            for p in [a, b, c] { vertices.append(STEPVertex(position: normalized(p), normal: normal, color: color)) }
        }
        let scale = [1: 25.4, 2: 304.8, 3: 1_609_344, 4: 1, 5: 10, 6: 1000, 7: 1_000_000, 10: 914.4, 13: 0.001][unit]
        let wire = (vertices.isEmpty ? outlines + lines : lines).map(normalized)
        return try RenderMesh(
            vertices: buffer(vertices), indices: buffer(vertices.indices.map(UInt32.init)), indexCount: vertices.count,
            edges: vertices.isEmpty ? nil : buffer(outlines.map(normalized)), edgeVertexCount: outlines.count,
            lines: buffer(wire), lineVertexCount: wire.count, dimensions: extent * (scale ?? 1),
            halfExtents: SIMD3<Float>(extent / (2 * radius)), dimensionUnit: scale == nil ? "文件单位" : "mm",
            notice: containsACIS ? "此 DWG 含 ACIS 实体，仅显示可读取的几何。" : nil
        )
    }
}

private func appendSegments(_ points: [SIMD3<Double>], into destination: inout [SIMD3<Double>]) {
    for (a, b) in zip(points, points.dropFirst()) where a != b {
        destination.append(a)
        destination.append(b)
    }
}

private func positiveSweep(from start: Double, to end: Double) -> Double {
    let sweep = end - start
    return sweep >= 0 ? min(sweep, 2 * .pi) : sweep.truncatingRemainder(dividingBy: 2 * .pi) + 2 * .pi
}

private func curve(_ center: SIMD3<Double>, _ x: SIMD3<Double>, _ y: SIMD3<Double>,
                   _ start: Double, _ sweep: Double) -> [SIMD3<Double>] {
    guard start.isFinite, sweep.isFinite else { return [] }
    let count = max(2, Int(ceil(abs(sweep) * 12)))
    return (0...count).map { i in
        let angle = start + sweep * Double(i) / Double(count)
        return center + cos(angle) * x + sin(angle) * y
    }
}

private func bulgedSegment(_ a: SIMD3<Double>, _ b: SIMD3<Double>, bulge: Double) -> [SIMD3<Double>] {
    let delta = b - a
    guard abs(bulge) > 0.000001, a != b else { return [a, b] }
    let center = a + delta * 0.5 + SIMD3(-delta.y, delta.x, 0) * ((1 / bulge - bulge) * 0.25)
    let x = a - center
    return curve(center, x, SIMD3(-x.y, x.x, 0), 0, 4 * atan(bulge))
}
