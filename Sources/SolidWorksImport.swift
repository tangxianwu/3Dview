import Foundation

struct SolidWorksSheet: Identifiable, Sendable {
    let id: Int
    let data: Data
    let isPreview: Bool
}

enum SolidWorksImport {
    static func preparePart(_ url: URL, in directory: URL) throws -> URL {
        let step = directory.appendingPathComponent("model.step")
        try run("cadmpeg", arguments: ["convert", url.path, "-o", step.path, "--reject-empty"],
                error: "无法读取此 SolidWorks 零件。文件版本或几何可能超出当前读取范围。")
        return step
    }

    @concurrent static func loadDrawing(_ url: URL) async throws -> [SolidWorksSheet] {
        let directory = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try run("swdrawing", arguments: [url.path, directory.path],
                error: "无法读取此 SolidWorks 工程图。文件可能没有可用的图页缓存。")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try files.compactMap { file -> SolidWorksSheet? in
            let ext = file.pathExtension
            guard ext == "svg" || ext == "png",
                  let number = Int(file.deletingPathExtension().lastPathComponent) else { return nil }
            return SolidWorksSheet(id: number, data: try Data(contentsOf: file), isPreview: ext == "png")
        }.sorted { $0.id < $1.id }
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
