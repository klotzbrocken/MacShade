import Foundation

/// Save only what the user can preview. Game output may contain paths, arguments,
/// chat, account names and tokens, so translate known events instead of quoting it.
struct DiagnosticReport: Codable {
    let subject: String
    let body: String

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return "\(version) (\(build))"
    }

    private static var osVersion: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }

    init(game: Game, status: RenderStatus, gameLog: String, reshadeLog: String, outcome: String,
         duration: TimeInterval?, version: String = Self.appVersion, system: String = Self.osVersion,
         gpu: String? = SharpProfile.deviceName) {
        let title = Self.displayName(game.name)
        subject = "MacShade - \(title)"
        var lines = ["MacShade \(version) | macOS \(system)"]
        if let gpu, gpu.range(of: #"^Apple [A-Za-z0-9 ]{1,40}\z"#, options: .regularExpression) != nil {
            lines.append("GPU \(gpu)")
        }
        lines.append("Game \(title)")
        let mode = game.captureMode ? "screen filter" : "in-game"
        lines.append("Mode \(mode) | FPS cap \(game.fpsLimit > 0 ? String(game.fpsLimit) : "off")")
        lines.append("Renderer \(status.path?.rawValue ?? "unconfirmed") | Effects \(status.effects?.rawValue ?? "unknown")")
        if status.shaderError { lines.append("Shader error") }
        if !status.failedShortcuts.isEmpty { lines.append("Hotkey registration failed") }
        if let duration, duration.isFinite, duration >= 0 {
            lines.append("Duration \(String(format: "%.1f", duration)) s")
        }
        lines.append("Result \(outcome)")

        var events = Self.events(in: reshadeLog)
        if status.metalPresented && !events.contains(where: { $0.contains("Metal present") }) {
            lines.append("Metal present observed")
        }
        if status.initialized && !events.contains(where: { $0.contains("ReShade loaded") }) {
            lines.append("ReShade loaded")
        }
        if let gameEvent = Self.gameEvent(in: gameLog) { events.append("Game log - \(gameEvent)") }
        if !events.isEmpty { lines.append(""); lines += events }
        body = lines.joined(separator: "\n")
    }

    /// A profile can be renamed to arbitrary text. Omit suspicious titles entirely.
    private static func displayName(_ name: String) -> String {
        let title = name.trimmingCharacters(in: .whitespaces)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " .,:!?#%&+()'’_-™®"))
        guard !title.isEmpty, title.utf8.count <= 80,
              title.unicodeScalars.allSatisfy(allowed.contains),
              title.range(of: #"(?i)[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}|[a-z0-9_]{28}|[a-z0-9]\.[a-z]{2,}\b|--|\b(token|password|bearer|secret|api[ _-]?key)\b"#,
                          options: .regularExpression) == nil else { return "Unnamed game" }
        return title
    }

    private static func gameEvent(in log: String) -> String? {
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            if line.contains("Library not loaded:") { return "missing library" }
            if line.contains("Assertion failed") { return "assertion failed" }
            if line.contains("pak0.pk3") && line.contains("is missing") { return "missing pak0.pk3" }
            if let range = line.range(of: "Received signal "),
               let signal = Int(line[range.upperBound...].prefix(while: \.isNumber)), (1...31).contains(signal) {
                return "signal \(signal)"
            }
        }
        return nil
    }

    /// The macOS log prefix is HH:mm:ss:SSS. Never include the wall clock or thread ID.
    private static func milliseconds(_ line: Substring) -> Int? {
        let fields = line.prefix(12).split(separator: ":").compactMap { Int($0) }
        guard fields.count == 4, (0..<24).contains(fields[0]), (0..<60).contains(fields[1]),
              (0..<60).contains(fields[2]), (0..<1000).contains(fields[3]) else { return nil }
        return ((fields[0] * 60 + fields[1]) * 60 + fields[2]) * 1000 + fields[3]
    }

    private static func events(in log: String) -> [String] {
        var first: Int?
        var events: [String] = [], seen = Set<String>()
        var lastFailure: (index: Int, text: String)?
        for line in log.split(whereSeparator: \.isNewline) {
            let event: String
            var failure = false
            if line.contains("Initializing ReShade") {
                if line.contains("loaded from '/Volumes/") { event = "ReShade loaded from mounted volume" }
                else if line.contains("loaded from '/Applications/") { event = "ReShade loaded from Applications" }
                else { event = "ReShade loaded" }
            } else if line.contains("Bridge: first presentDrawable:") || line.contains("Bridge: first drawable present") {
                event = "Metal present call"
            } else if line.contains("Bridge: Metal skipped non-CAMetalDrawable") {
                event = "Metal skipped non-CAMetalDrawable"
            } else if line.contains("Bridge: Metal skipped framebuffer-only drawable") {
                event = "Metal skipped framebuffer-only drawable"
            } else if line.contains("Bridge: Metal first readable drawable") {
                event = "Metal first readable drawable"
            } else if line.contains("Bridge: Metal starting setup at frame 10") {
                event = "Metal setup at frame 10"
            } else if line.contains("Bridge: processing ") || line.contains("Bridge: pipelined processing ") {
                event = "Bridge processing"
            } else if line.contains("MACSHADE_EFFECTS=active") {
                event = "Effects active"
            } else if line.contains("Exiting ...") {
                event = "Exiting"
            } else {
                failure = true
                if line.contains("mutex lock failed: Invalid argument") { event = "mutex lock failed: Invalid argument" }
                else if line.contains("Uncaught exception") || line.contains("Uncaught non-standard exception") { event = "Uncaught exception" }
                else if line.contains("failed to compile") { event = "Shader compilation failed" }
                else if line.contains("failed to load effect") || line.contains("uses unknown technique") { event = "Effect loading failed" }
                else if line.contains("Bridge: Metal command buffer did not complete") { event = "Metal command buffer incomplete" }
                else if line.contains("Bridge: Metal copy failed") { event = "Metal copy failed" }
                else if line.contains("Bridge: could not set up") { event = "Bridge setup failed" }
                else if line.contains("Screen filter: capture failed") { event = "Capture failed" }
                else { continue }
            }
            var prefix = ""
            if let time = milliseconds(line) {
                let origin = first ?? time
                first = origin
                prefix = "+\((time - origin + 86_400_000) % 86_400_000) ms "
            }
            if failure { lastFailure = (events.count, prefix + event) }
            else if seen.insert(event).inserted { events.append(prefix + event) }
        }
        if let lastFailure { events.insert(lastFailure.text, at: lastFailure.index) }
        return events
    }

    func message(note: String) -> String {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? body : note + "\n\n" + body
    }

    static func validRecipient(_ address: String) -> Bool {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard address.utf8.count <= 254, parts.count == 2, parts[0].utf8.count <= 64,
              !parts[0].contains(".."), !parts[0].hasPrefix("."), !parts[0].hasSuffix(".") else { return false }
        let pattern = #"^[A-Za-z0-9_+.-]+@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}\z"#
        return address.range(of: pattern, options: .regularExpression) != nil
    }

    /// RFC 6068. Use one address and two fixed field names. Encode reserved characters
    /// (including "+" and "&") explicitly, even on clients that parse form data.
    func mailto(recipient: String, note: String) -> URL? {
        guard Self.validRecipient(recipient), !subject.contains(where: \.isNewline),
              !subject.contains("\0"), !note.contains("\0"), !body.contains("\0") else { return nil }
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let crlf = message(note: note).replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        guard let subject = subject.addingPercentEncoding(withAllowedCharacters: safe),
              let content = crlf.addingPercentEncoding(withAllowedCharacters: safe) else { return nil }
        let to = recipient.replacingOccurrences(of: "+", with: "%2B")
        let value = "mailto:\(to)?subject=\(subject)&body=\(content)"
        guard value.utf8.count <= 1900 else { return nil }
        return URL(string: value)
    }
}
