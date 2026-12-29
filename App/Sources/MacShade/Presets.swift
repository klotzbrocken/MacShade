import Foundation

/// Presets of a game live in its instance folder next to ReShade.ini; the active one is `PresetPath` in ReShade.ini.
/// Bundled files are templates. The in-game overlay writes to a private per-game copy.
@MainActor enum Presets {
    nonisolated static let defaultName = "Look.ini"

    private static func ini(_ game: Game) -> URL { Paths.instance(for: game).appendingPathComponent("ReShade.ini") }
    static func url(_ name: String, for game: Game) -> URL { Paths.instance(for: game).appendingPathComponent(name) }

    static func list(for game: Game) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: Paths.instance(for: game).path)) ?? []
        return files.filter { name in
            guard name.lowercased().hasSuffix(".ini"), name.lowercased() != "reshade.ini", !name.hasPrefix("."),
                  let type = try? url(name, for: game).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return type.isRegularFile == true && type.isSymbolicLink != true
        }.sorted()
    }

    static func active(for game: Game) -> String? {
        guard let path = try? INI(reading: ini(game)).get("GENERAL", "PresetPath"), !path.isEmpty else { return nil }
        let target = URL(fileURLWithPath: path, relativeTo: Paths.instance(for: game).appendingPathComponent("", isDirectory: true)).standardizedFileURL
        guard target.deletingLastPathComponent().path == Paths.instance(for: game).standardizedFileURL.path else { return nil }
        return target.lastPathComponent
    }

    static func activate(_ name: String, for game: Game) throws {
        guard list(for: game).contains(name) else { throw CocoaError(.fileReadNoSuchFile) }
        var config = try INI(reading: ini(game), create: true)
        config.set("GENERAL", "PresetPath", url(name, for: game).path)
        try config.write(to: ini(game))
    }

    /// Strength of sharpening / bloom that suits the game's textures.
    private static func tuning(_ game: Game) -> (sharp: Double, bloom: Double) {
        let n = game.name.lowercased()
        if n.contains("quake") { return (0.9, 0.9) }
        if n.contains("doom") { return (1.0, 0.8) }
        if n.contains("ut") || n.contains("unreal") { return (1.4, 1.0) }
        return (1.0, 1.0)
    }

    static func defaultText(_ game: Game) -> String {
        let t = tuning(game)
        return """
        Techniques=MacLook@MacLook.fx
        TechniqueSorting=MacLook@MacLook.fx

        [MacLook.fx]
        SharpStrength=\(String(format: "%.6f", t.sharp))
        BloomIntensity=\(String(format: "%.6f", t.bloom))
        Vibrance=0.250000
        VignetteAmount=0.400000

        """
    }

    /// Never infer ownership from a shader name. Existing Look.ini can contain any user's work.
    static func writeDefault(for game: Game) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.instance(for: game), withIntermediateDirectories: true)
        let target = url(defaultName, for: game)
        if !fm.fileExists(atPath: target.path) {
            try Data(defaultText(game).utf8).write(to: target, options: .withoutOverwriting)
        }
        for source in bundledFiles(for: game) {
            try seed(source, to: url(source.lastPathComponent, for: game))
        }
    }

    static func seed(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.path) else { try fm.copyItem(at: source, to: target); return }
        guard !((try? target.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? true),
              source.lastPathComponent == "Sharp-Only.ini" || source.lastPathComponent.hasSuffix("-Mix.ini") else { return }
        let text = try String(contentsOf: source, encoding: .utf8)
        let marker = "PreprocessorDefinitions=MACLOOK_MODE=" + (source.lastPathComponent == "Sharp-Only.ini" ? "1" : "2") + "\n"
        guard text.contains(marker) else { return }
        // Only migrate exact copies of the previous release, including whitespace and comments.
        let previous = text.replacingOccurrences(of: marker, with: "")
        guard try Data(contentsOf: target) == Data(previous.utf8) else { return }
        try backup(target)
        try text.write(to: target, atomically: true, encoding: .utf8)
    }

    private static func backup(_ target: URL) throws {
        let dir = target.deletingLastPathComponent().appendingPathComponent("Backups").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: target, to: dir.appendingPathComponent(target.lastPathComponent))
    }

    static func restoreDefault(for game: Game) throws {
        let target = url(defaultName, for: game)
        try backup(target)
        try defaultText(game).write(to: target, atomically: true, encoding: .utf8)
        try activate(defaultName, for: game)
    }

    // MARK: presets shipped with the app (Resources/Presets/<game name>/*.ini, e.g. the converted "UT2004 Reshade v.2" by RealDeal!)

    private static func bundledFiles(for game: Game) -> [URL] {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("Presets") else { return [] }
        let fm = FileManager.default
        let app = URL(fileURLWithPath: game.sourcePath).lastPathComponent.lowercased()
        let folders = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter {
            $0 == "_all" || game.name.lowercased().contains($0.lowercased()) || app.contains($0.lowercased())
        }
        return folders.flatMap { f in ((try? fm.contentsOfDirectory(at: root.appendingPathComponent(f), includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "ini" } }
    }
    static func bundledNames(for game: Game) -> Set<String> { Set(bundledFiles(for: game).map(\.lastPathComponent)) }

    static func isTemplate(_ name: String, for game: Game) -> Bool {
        name == defaultName || bundledNames(for: game).contains(name)
    }

    static func delete(_ name: String, for game: Game) throws {
        guard list(for: game).contains(name), !isTemplate(name, for: game) else { throw CocoaError(.fileWriteNoPermission) }
        let selected = active(for: game) == name
        if selected { try activate(defaultName, for: game) }
        do { try FileManager.default.trashItem(at: url(name, for: game), resultingItemURL: nil) }
        catch {
            if selected { try activate(name, for: game) }
            throw error
        }
    }

    static func fileName(from typed: String) throws -> String {
        let bad = CharacterSet(charactersIn: "/:\\\n\r\t")
        var base = typed.components(separatedBy: bad).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if base.lowercased().hasSuffix(".ini") { base = String(base.dropLast(4)).trimmingCharacters(in: .whitespaces) }
        guard !base.isEmpty, !base.hasPrefix("."), base.count <= 100, base.lowercased() != "reshade" else {
            throw PackageError.failed(L("Please type a name for the look."))
        }
        return base + ".ini"
    }

    static func availableName(_ base: String, for game: Game) -> String {
        var name = base + ".ini", i = 1
        let reserved = bundledNames(for: game).union([defaultName])
        while reserved.contains(name) || FileManager.default.fileExists(atPath: url(name, for: game).path) {
            i += 1
            name = "\(base) \(i).ini"
        }
        return name
    }

    static func rename(_ name: String, to typed: String, for game: Game) throws {
        guard !isTemplate(name, for: game) else { throw CocoaError(.fileWriteNoPermission) }
        let new = try fileName(from: typed)
        if new == name { return }
        let from = url(name, for: game), to = url(new, for: game)
        let selected = active(for: game) == name
        try FileManager.default.moveItem(at: from, to: to)
        if selected {
            do { try activate(new, for: game) }
            catch { try FileManager.default.moveItem(at: to, to: from); throw error }
        }
    }

    static func create(_ data: Data, named name: String, for game: Game) throws {
        let target = url(name, for: game)
        guard !isTemplate(name, for: game), !FileManager.default.fileExists(atPath: target.path)
        else { throw PackageError.failed(L("A look with this name already exists.")) }
        try data.write(to: target, options: .withoutOverwriting)
        do { try activate(name, for: game) }
        catch { try FileManager.default.removeItem(at: target); throw error }
    }

    static func importPreset(_ file: URL, for game: Game, catalog: TechniqueCatalog) throws -> String {
        let data = try Data(contentsOf: file)
        guard let text = String(data: data, encoding: .utf8),
              INI(text).get("", "Techniques") != nil else { throw PackageError.failed(L("Invalid preset.")) }
        let ids = INI(text).ids("Techniques")
        let missing = ids.filter { !catalog.contains($0) }
        if !missing.isEmpty { throw PackageError.failed(L("Missing effects: %@", missing.joined(separator: ", "))) }
        let base = try fileName(from: file.deletingPathExtension().lastPathComponent)
        let name = availableName(String(base.dropLast(4)), for: game)
        try create(data, named: name, for: game)
        return name
    }

    struct Edit {
        let source: String, target: String
        let before: Data, after: Data

        @MainActor func undo(for game: Game) throws {
            let path = url(target, for: game)
            guard try Data(contentsOf: path) == after else { throw PackageError.failed(L("The look changed on disk. Reload it first.")) }
            if source == target { try before.write(to: path, options: .atomic) }
            else {
                try activate(source, for: game)
                try FileManager.default.removeItem(at: path)
            }
        }
    }

    static func edit(_ name: String, for game: Game, expected: INI, update: (inout INI) -> Void) throws -> Edit {
        let path = url(name, for: game)
        let data = try Data(contentsOf: path)
        guard data == Data(expected.text.utf8) else { throw PackageError.failed(L("The look changed on disk. Reload it first.")) }
        var preset = expected
        update(&preset)
        let result = Data(preset.text.utf8)
        var target = name
        if isTemplate(name, for: game) {
            target = availableName(L("%@ copy", String(name.dropLast(4))), for: game)
            try create(result, named: target, for: game)
        } else {
            try result.write(to: path, options: .atomic)
        }
        return Edit(source: name, target: target, before: data, after: result)
    }

    /// What a preset does, in plain words: (filter with its strength, what it does). MacLook is split into its four parts.
    static func explain(_ preset: INI, ids: [String]) -> [(title: String, detail: String)] {
        let text = preset.text
        var values: [String: Double] = [:], section = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line; continue }
            if section == "[MacLook.fx]", let eq = line.firstIndex(of: "="), let v = Double(line[line.index(after: eq)...]) { values[String(line[..<eq])] = v }
        }
        var out: [(String, String)] = []
        for effect in ids.map({ String($0.prefix { $0 != "@" }) }) {
            switch effect {
            case "MacLook":
                func v(_ k: String, _ d: Double) -> Double {
                    if preset.macLookMode == 1 && k != "SharpStrength" || preset.macLookMode == 2 && k == "SharpStrength" { return 0 }
                    return values[k] ?? d
                }
                func f(_ x: Double) -> String { String(format: "%.1f", x) }
                if v("SharpStrength", 1) > 0.01 { out.append((L("Sharpening %@", f(v("SharpStrength", 1))), L("Crisper textures"))) }
                if v("BloomIntensity", 0.8) > 0.01 { out.append((L("Bloom %@", f(v("BloomIntensity", 0.8))), L("Soft glow around bright areas"))) }
                let vib = v("Vibrance", 0.25)
                if abs(vib) > 0.01 { out.append((L("Vibrance %@", f(vib)), vib > 0 ? L("Richer, more natural colours") : L("Muted, grittier colours"))) }
                if v("VignetteAmount", 0.4) > 0.01 { out.append((L("Vignette %@", f(v("VignetteAmount", 0.4))), L("Darker screen edges"))) }
            case "ContrastAdaptiveSharpen": out.append(("CAS", L("Crisper textures")))
            case "Vibrance": out.append(("Vibrance", L("Richer, more natural colours")))
            case "Bloom": out.append(("Bloom", L("Soft glow around bright areas")))
            case "AdvancedCRT": out.append(("CRT", L("Classic CRT scanlines")))
            case "Tint": out.append(("Tint", L("Warm or cool colour cast")))
            case "FilmGrain": out.append(("FilmGrain", L("Fine film grain")))
            case "Smart_Sharp": out.append(("Smart Sharp", L("Sharpens edges without halos")))
            case "prod80_04_ContrastBrightnessSaturation": out.append((L("Contrast & colour"), L("More contrast, saturation and vibrance")))
            case "prod80_02_Bloom": out.append(("Bloom", L("Realistic glow around bright areas")))
            case "Tonemap": out.append(("Tonemap", L("Gamma, saturation and a touch of bleach")))
            case "Curves": out.append(("Curves", L("Contrast S-curve")))
            case "Vignette": out.append(("Vignette", L("Darker screen edges")))
            case "LumaSharpen": out.append(("LumaSharpen", L("Sharpens textures")))
            case "FXAA": out.append(("FXAA", L("Smooths jagged edges")))
            case "Technicolor": out.append(("Technicolor", L("Film colour grade")))
            case "DPX": out.append(("DPX", L("Film contrast and colour")))
            case "HDR": out.append(("HDR", L("Brighter highlights, deeper shadows")))
            case "AmbientLight": out.append(("AmbientLight", L("Soft ambient glow")))
            case "Colourfulness": out.append(("Colourfulness", L("Stronger colours")))
            case "Clarity": out.append(("Clarity", L("Local contrast")))
            default: out.append((effect, ""))
            }
        }
        return out
    }

    static func displayName(_ file: String) -> String {
        let base = String(file.dropLast(4))
        if file == defaultName { return L("Balanced") }
        if file == "Sharp-Only.ini" { return L("Sharpen only") }
        return base
    }
}

extension Presets {
    /// Let the in-game overlay edit a disposable working copy. A changed copy becomes an own look.
    /// On a crash both files survive. Never remove a file selected or modified by the user.
    struct Session {
        let source: String, working: String, initial: Data

        @MainActor static func begin(_ game: Game) throws -> Session? {
            guard let name = active(for: game), isTemplate(name, for: game) else { return nil }
            let original = try Data(contentsOf: url(name, for: game))
            let data = SharpProfile.override(name: name, data: original, for: game) ?? original
            let working = availableName(L("%@ copy", String(name.dropLast(4))), for: game)
            try create(data, named: working, for: game)
            return Session(source: name, working: working, initial: data)
        }

        @MainActor func finish(_ game: Game) throws {
            let path = url(working, for: game)
            guard (try? Data(contentsOf: path)) == initial else { return }
            if active(for: game) == working { try activate(source, for: game) }
            try FileManager.default.removeItem(at: path)
        }
    }
}
