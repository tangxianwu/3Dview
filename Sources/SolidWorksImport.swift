import Foundation

struct SolidWorksSheet: Identifiable, Sendable {
    let id: Int
    let vector: Data?
    let preview: Data?
}

enum SolidWorksImport {
    static func preparePart(_ url: URL, in directory: URL) throws -> URL {
        let step = directory.appendingPathComponent("model.step")
        try run("cadmpeg", arguments: ["convert", url.path, "-o", step.path, "--reject-empty"],
                error: "无法读取此 SolidWorks 零件。文件版本或几何可能超出当前读取范围。")
        return step
    }

    static func prepareAssembly(_ url: URL, in directory: URL, referenceFolder: URL?)
        throws -> (file: URL, missing: Int, missingParts: [String]) {
        let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
        var arguments = ["assembly", url.path, directory.path, "--helpers", helpers.path]
        if let referenceFolder { arguments += ["--reference-folder", referenceFolder.path] }
        try run("opensw-view", arguments: arguments,
                error: "无法读取此 SolidWorks 装配体。可指定包含引用零件的文件夹后重试。")
        let missing = readCount("missing.txt", in: directory) ?? 0
        let report = directory.appendingPathComponent("missing-parts.json")
        let missingParts = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: report))) ?? []
        return (directory.appendingPathComponent("assembly.stl"), missing, missingParts)
    }

    @concurrent static func loadDrawing(_ url: URL) async throws -> [SolidWorksSheet] {
        let directory = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let unreadable = "无法读取此 SolidWorks 工程图。文件可能没有可用的图页缓存。"
        let converted = (try? run("opensw-view", arguments: ["drawing", url.path, directory.path],
                                  error: unreadable)) != nil
        var pages = converted ? try readSheets(in: directory) : []
        if pages.isEmpty || pages.count < (readCount("sheet-count.txt", in: directory) ?? 0) {
            let fallback = directory.appendingPathComponent("fallback", isDirectory: true)
            try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: false)
            if (try? run("swdrawing", arguments: [url.path, fallback.path], error: unreadable)) != nil {
                let vectorIndices = Set(pages.map(\.id))
                pages += try readSheets(in: fallback).filter { !vectorIndices.contains($0.id) }
            }
        }
        guard !pages.isEmpty else { throw ModelError(message: unreadable) }
        return pages.sorted { $0.id < $1.id }
    }

    private static func readCount(_ filename: String, in directory: URL) -> Int? {
        guard let text = try? String(contentsOf: directory.appendingPathComponent(filename), encoding: .utf8)
        else { return nil }
        return Int(text)
    }

    private static func readSheets(in directory: URL) throws -> [SolidWorksSheet] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var pages: [Int: (vector: Data?, preview: Data?)] = [:]
        for file in files {
            let ext = file.pathExtension
            guard ext == "svg" || ext == "png",
                  let number = Int(file.deletingPathExtension().lastPathComponent) else { continue }
            let data = try Data(contentsOf: file)
            if ext == "svg" {
                pages[number, default: (nil, nil)].vector = data
            } else {
                pages[number, default: (nil, nil)].preview = data
            }
        }
        return pages.map { SolidWorksSheet(id: $0.key, vector: $0.value.vector, preview: $0.value.preview) }
    }

    static func makeWorkingDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    private static func run(_ tool: String, arguments: [String], error: String) throws {
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(tool)")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ModelError(message: "找不到 SolidWorks 读取组件。")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ModelError(message: error) }
    }
}
