import Foundation

struct RenderStatus: Equatable {
    enum Path: String {
        case filter = "filter-sync", filterPipeline = "filter-pipeline", filterFailed = "filter-failed"
        case metal = "metal-sync", metalPipeline = "metal-pipeline", metal4 = "metal4-sync"
        case gl = "gl-sync", glPipeline = "gl-pipeline", vulkan, legacyBridge

        var label: String {
            switch self {
            case .filter, .filterPipeline: return L("Screen filter")
            case .filterFailed: return L("Screen filter failed. The game continues without effects.")
            case .metal, .metalPipeline: return "Metal"
            case .metal4: return "Metal 4"
            case .gl, .glPipeline: return "OpenGL"
            case .vulkan: return L("Vulkan (direct)")
            case .legacyBridge: return L("OpenGL/Metal bridge")
            }
        }
        var pipelined: Bool { self == .glPipeline || self == .metalPipeline || self == .filterPipeline }
    }
    enum Effects: String { case loading, active, off, error }
    var effects: Effects?
    var path: Path?
    var failedShortcuts: Set<Int> = []
    var initialized = false
    var metalPresented = false
    var shaderError = false
    private var marked = false

    func shouldSuggestScreenFilter(phase: Phase, captureMode: Bool) -> Bool {
        guard case .failed = phase else { return false }
        return !captureMode && metalPresented && path == nil
    }

    mutating func read(_ line: String) {
        if let range = line.range(of: "MACSHADE_EFFECTS="),
           let state = Effects(rawValue: String(line[range.upperBound...].prefix(while: \.isLetter))) {
            effects = state
            shaderError = state == .error
        }
        if line.contains("Initializing ReShade") { initialized = true }
        if line.contains("Bridge: first presentDrawable:") || line.contains("Bridge: first drawable present") {
            metalPresented = true
        }
        if let range = line.range(of: "MACSHADE_PATH="),
           let marker = Path(rawValue: String(line[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" })) {
            path = marker
            marked = true
        } else if !marked {
            // Legacy logs may contain a generic bridge message before or after a filter message.
            if line.contains("Screen filter: pipelined processing") { path = .filterPipeline }
            else if line.contains("Screen filter: processing") { path = .filter }
            else if path != .filter && path != .filterPipeline {
                if line.contains("Bridge: pipelined processing") || line.contains("Bridge: processing") { path = .legacyBridge }
                else if path == nil && line.contains("Running on") { path = .vulkan }
            }
        }
        if line.contains("could not be registered"), let r = line.range(of: "Screen filter: hotkey "),
           let key = Int(line[r.upperBound...].prefix(while: \.isNumber)) { failedShortcuts.insert(key) }
        if line.contains("failed to compile") || line.contains("uses unknown technique") || line.contains("failed to load effect") {
            shaderError = true
        }
    }
}

/// Read only new bytes. Keep the display bounded and parse complete lines even across timer ticks.
struct LogTail {
    var offset: UInt64 = 0
    private var tail = Data(), partial = Data()
    private var inode: UInt64?
    private(set) var status = RenderStatus()

    mutating func refresh(_ url: URL, parse: Bool = false) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let length = try? file.seekToEnd() else { return nil }
        let number = (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber]) as? UInt64
        if length < offset || inode != number { self = LogTail(); inode = number }
        guard length > offset else { return nil }
        if !parse && length > offset + 24_000 { offset = length - 24_000 }
        do {
            try file.seek(toOffset: offset)
            while offset < length {
                guard let chunk = try file.read(upToCount: min(65_536, Int(length - offset))), !chunk.isEmpty else { break }
                offset += UInt64(chunk.count)
                tail.append(chunk)
                if tail.count > 24_000 { tail.removeFirst(tail.count - 24_000) }
                if parse {
                    partial.append(chunk)
                    while let i = partial.firstIndex(of: 10) {
                        status.read(String(decoding: partial[..<i], as: UTF8.self))
                        partial.removeSubrange(...i)
                    }
                    if partial.count > 65_536 { partial = Data(partial.suffix(1024)) }
                }
            }
            return String(decoding: tail, as: UTF8.self)
        } catch { return nil }
    }
}
