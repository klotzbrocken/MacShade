import Foundation

/// Edit only owned keys. Keep comments, inactive shaders and unfamiliar sections verbatim.
struct INI {
    private var lines: [String]
    private let ending: String
    private let prefix: String
    private let trailing: Bool

    init(_ text: String = "") {
        prefix = text.hasPrefix("\u{feff}") ? "\u{feff}" : ""
        ending = text.contains("\r\n") ? "\r\n" : "\n"
        trailing = text.isEmpty || text.hasSuffix(ending)
        lines = String(text.dropFirst(prefix.count)).components(separatedBy: ending)
        if lines.last == "" { lines.removeLast() }
    }

    init(reading url: URL, create: Bool = false) throws {
        if create && !FileManager.default.fileExists(atPath: url.path) { self.init() }
        else { self.init(try String(contentsOf: url, encoding: .utf8)) }
    }

    var text: String { prefix + lines.joined(separator: ending) + (trailing ? ending : "") }

    func write(to url: URL) throws {
        let data = Data(text.utf8)
        if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
    }

    private func sectionRange(_ section: String) -> Range<Int>? {
        var start: Int? = section.isEmpty ? 0 : nil
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("[") else { continue }
            if let start { return start..<i }
            if t == "[\(section)]" { start = i + 1 }
        }
        return start.map { $0..<lines.count }
    }

    private func index(_ section: String, _ key: String) -> Int? {
        sectionRange(section)?.last { i in
            guard let eq = lines[i].firstIndex(of: "=") else { return false }
            return lines[i][..<eq].trimmingCharacters(in: .whitespaces) == key
        }
    }

    func get(_ section: String, _ key: String) -> String? {
        guard let i = index(section, key), let eq = lines[i].firstIndex(of: "=") else { return nil }
        return lines[i][lines[i].index(after: eq)...].trimmingCharacters(in: .whitespaces)
    }

    mutating func set(_ section: String, _ key: String, _ value: String, ifMissing: Bool = false) {
        let pair = key + "=" + value
        if let i = index(section, key) {
            if !ifMissing { lines[i] = pair }
        } else if let end = sectionRange(section)?.upperBound {
            lines.insert(pair, at: end)
        } else {
            lines += ["[\(section)]", pair]
        }
    }

    func ids(_ key: String, section: String = "") -> [String] {
        var seen = Set<String>()
        return (get(section, key) ?? "").split(separator: ",").compactMap {
            let id = $0.trimmingCharacters(in: .whitespaces)
            return !id.isEmpty && seen.insert(id).inserted ? id : nil
        }
    }

    func orderedTechniques(fallback: [String] = []) -> [String] {
        let local = ids("TechniqueSorting")
        let order = local.isEmpty ? fallback : local
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        func position(_ id: String) -> Int {
            rank[id] ?? rank[String(id.prefix { $0 != "@" })] ?? .max
        }
        return ids("Techniques").sorted { position($0) < position($1) }
    }

    mutating func setTechniques(_ active: [String]) {
        let old = ids("TechniqueSorting") + ids("Techniques")
        var seen = Set(active)
        let inactive = old.filter { seen.insert($0).inserted }
        set("", "Techniques", active.joined(separator: ","))
        set("", "TechniqueSorting", (active + inactive).joined(separator: ","))
    }

    var macLookMode: Int {
        let definitions = ids("PreprocessorDefinitions", section: "MacLook.fx") + ids("PreprocessorDefinitions")
        let key = "MACLOOK_MODE="
        guard let entry = definitions.first(where: { $0.hasPrefix(key) }) else { return 0 }
        return Int(entry.dropFirst(key.count)) ?? 0
    }

    /// Keep all existing settings, including other macros. Start previously absent controls at zero.
    mutating func enableFullMacLook() {
        let mode = macLookMode
        guard mode == 1 || mode == 2 else { return }
        let section = "MacLook.fx"
        let remaining = ids("PreprocessorDefinitions", section: section).filter { !$0.hasPrefix("MACLOOK_MODE=") }
        set(section, "PreprocessorDefinitions", (remaining + ["MACLOOK_MODE=0"]).joined(separator: ","))
        for key in mode == 1 ? ["BloomIntensity", "Vibrance", "VignetteAmount"] : ["SharpStrength"] {
            set(section, key, "0.000000", ifMissing: true)
        }
    }
}
