import Foundation
import Darwin

/// A launch has exactly one output mode. With logging off even an old ReShade.ini
/// that enables logging must not change files or supply data from an earlier run.
enum LaunchOutput {
    case files(URL)
    case live(LiveStatusStream)

    static func configure(_ process: Process, game: Game, instance: URL) throws -> LaunchOutput {
        var env = process.environment ?? Launcher.inheritedEnvironment()
        env["MACSHADE_LOGGING"] = game.diagnosticLogging ? "1" : "0"
        env["MACSHADE_LOG_STDERR"] = nil
        process.environment = env

        guard game.diagnosticLogging else {
            let stream = try LiveStatusStream()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stream.pipe
            return .live(stream)
        }

        let url = Paths.logs.appendingPathComponent(game.id.uuidString + ".log")
        // Replace rather than truncate the old file. A process left over from a
        // previous launch cannot append to this run's new log through its old fd.
        try FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        try Data().write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        guard fchmod(handle.fileDescriptor, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        process.standardOutput = handle
        process.standardError = handle
        Launcher.archiveLog(instance)
        return .files(url)
    }
}

/// Process stderr is always drained off the main thread. Retain only the fixed
/// status markers needed by the UI. Never accumulate the game's own output.
final class LiveStatusStream {
    let pipe = Pipe()
    private let queue = DispatchQueue(label: "local.macshade.live-status", qos: .utility)
    private let source: DispatchSourceRead
    private var partial = Data()
    private var overlong = false
    private var status = RenderStatus()
    private var buffer = [UInt8](repeating: 0, count: 8192)

    init() throws {
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw CocoaError(.fileReadUnknown) }
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { [reader = pipe.fileHandleForReading] in try? reader.close() }
        source.resume()
    }

    deinit { source.cancel() }

    func snapshot(final: Bool) -> RenderStatus {
        queue.sync {
            if final && !source.isCancelled { drain(); source.cancel() }
            return status
        }
    }

    private func drain() {
        let fd = pipe.fileHandleForReading.fileDescriptor
        // Bound each turn even when a game writes continuously.
        for _ in 0..<32 {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n == 0 { source.cancel(); return }
            if n < 0 { return }
            var bytes = buffer.prefix(n)
            while !bytes.isEmpty {
                let end = bytes.firstIndex(of: 10) ?? bytes.endIndex
                if partial.count + end - bytes.startIndex > 128 { overlong = true }
                if !overlong { partial.append(contentsOf: bytes[..<end]) }
                if end == bytes.endIndex { break }
                if !overlong, partial.starts(with: Self.prefix) {
                    status.read(String(decoding: partial.dropFirst(Self.prefix.count), as: UTF8.self))
                }
                partial.removeAll(keepingCapacity: true)
                overlong = false
                bytes = bytes[(end + 1)...]
            }
        }
    }

    private static let prefix = Data("MACSHADE_STATUS ".utf8)
}

/// A snapshot of a completed attempt. Never rebuild a previous report from
/// today's game settings, stale log files or data from an unrecorded launch.
struct RecordedLaunch: Codable {
    let date: Date
    let report: DiagnosticReport

    static func file(_ id: UUID) -> URL {
        Paths.logs.appendingPathComponent(id.uuidString + ".json")
    }

    func save(for id: UUID) throws {
        let url = Self.file(id)
        try FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func load(for id: UUID) -> Self? {
        let url = file(id)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? .max) <= 16_384,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
