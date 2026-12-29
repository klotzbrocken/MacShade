import AppKit
import CryptoKit
import Darwin
import Foundation

enum Phase: Equatable { case idle, preparing(String), running, failed(String) }

/// Keep the stop request with this particular launch. The next launch of the
/// same game must never inherit it, even when the previous process crashed.
struct TrackedLaunch {
    enum Target {
        case game(started: Date)
        case screenFilter(gamePID: pid_t)
    }

    let process: Process
    let target: Target
    var stopRequested = false
    var output: LaunchOutput?

    /// ioquake3 can call renderer teardown inside its SIGTERM handler. Ask the
    /// application to quit instead, including on a retry after a cancelled quit.
    mutating func requestStop(quit: () -> Bool, terminate: () -> Void) -> Bool {
        if case .game = target, let name = process.executableURL?.lastPathComponent,
           GameArguments.isIOQuake3(name) {
            stopRequested = quit()
            return stopRequested
        }
        if !stopRequested {
            stopRequested = true
            terminate()
        }
        return true
    }

    func finalPhase(reason: Process.TerminationReason, status: Int32, log: String, now: Date = Date()) -> Phase {
        if stopRequested {
            if reason == .uncaughtSignal && status == SIGTERM { return .idle }
            if reason == .exit {
                if status == 0 || status == SIGTERM { return .idle }
                // ioquake3 catches SIGTERM and exits with 1. Require confirmation in this run's game log.
                if case .game = target, status == 1,
                   log.range(of: #"\bReceived signal 15\b"#, options: .regularExpression) != nil { return .idle }
            }
        }
        if reason == .uncaughtSignal { return .failed(L("Stopped by signal %d.", Int(status))) }
        switch target {
        case .game(let started):
            if now.timeIntervalSince(started) < 10 {
                return .failed(L("The game quit within seconds (status %d). Some games only run through their own launcher (Steam, EA app …) and refuse a copy.", Int(status)))
            }
        case .screenFilter:
            if reason == .exit && status == 4 { return .failed(L("Screen filter failed. The game continues without effects.")) }
            if reason == .exit && status == 3 { return .failed(L("Screen filter mode needs permission: allow MacShade under System Settings > Privacy & Security > Screen & System Audio Recording, then start again.")) }
        }
        return status == 0 ? .idle : .failed(L("Exited (status %d).", Int(status)))
    }
}

/// How ReShade reaches the game's frames.
enum GraphicsAPI {
    case vulkan   // MoltenVK: hooked directly, with depth buffer access
    case bridge   // OpenGL or Metal: processed through the IOSurface bridge (no depth buffer)
    case staticVulkan   // Vulkan driver linked into the game: ReShade cannot hook it
    case unknown
    var shortLabel: String {
        switch self { case .vulkan: return "Vulkan"; case .bridge: return L("OpenGL/Metal bridge"); case .staticVulkan: return L("Not supported"); case .unknown: return L("Unknown") }
    }
    var label: String {
        switch self {
        case .vulkan: return L("Vulkan (MoltenVK) – fully supported, including depth buffer")
        case .bridge: return L("OpenGL/Metal – via the ReShade bridge (depth buffer with “Smooth frame rate”)")
        case .staticVulkan: return L("Vulkan is built into the game – ReShade cannot be loaded.")
        case .unknown: return L("Graphics API unknown – ReShade will try anyway")
        }
    }
}

struct GameInfo {
    var executable: String?
    var archs: String
    var api: GraphicsAPI
    var linksGL = false, linksMetal = false
}

@discardableResult
func shell(_ exe: String, _ args: [String]) -> (status: Int32, output: String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// Splits a command line into arguments, honouring simple "double" and 'single' quotes.
func splitArguments(_ s: String) -> [String] {
    var out: [String] = [], cur = "", quote: Character? = nil, has = false
    for c in s {
        if let q = quote { if c == q { quote = nil } else { cur.append(c) } }
        else if c == "\"" || c == "'" { quote = c; has = true }
        else if c == " " || c == "\t" { if has || !cur.isEmpty { out.append(cur); cur = ""; has = false } }
        else { cur.append(c) }
    }
    if has || !cur.isEmpty { out.append(cur) }
    return out
}

/// Some games start through a shell script (`exec "$DIR/binary" "$@"`). The system shell drops DYLD_INSERT_LIBRARIES, so ReShade has to go straight to the program the script starts.
/// Reads simple `NAME="value"` lines and the `exec` line; anything that needs a shell to evaluate (command substitution, unknown variables) gives nil.
func scriptTarget(_ exe: URL) -> URL? {
    guard let handle = try? FileHandle(forReadingFrom: exe) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 65_536), data.starts(with: [35, 33]),
          let text = String(data: data, encoding: .utf8) else { return nil }
    var vars: [String: String] = [:]
    func expand(_ s: String) -> String? {
        var out = s
        for (k, v) in vars { out = out.replacingOccurrences(of: "${\(k)}", with: v).replacingOccurrences(of: "$\(k)", with: v) }
        return out.contains("$") || out.contains("`") ? nil : out
    }
    func firstWord(_ s: String) -> String {
        if let q = s.first, q == "\"" || q == "'" { return String(s.dropFirst().prefix { $0 != q }) }
        return String(s.prefix { !$0.isWhitespace })
    }
    for raw in text.split(separator: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("#") { continue }
        if let eq = line.firstIndex(of: "="), !line.hasPrefix("exec"), line[..<eq].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), !line[..<eq].isEmpty {
            if let v = expand(firstWord(String(line[line.index(after: eq)...]))) { vars[String(line[..<eq])] = v }
        } else if line.hasPrefix("exec ") {
            guard let path = expand(firstWord(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))), path.hasPrefix("/") else { return nil }
            let target = URL(fileURLWithPath: path)
            guard FileManager.default.isExecutableFile(atPath: target.path), shell("/usr/bin/lipo", ["-archs", target.path]).status == 0 else { return nil }
            return target
        }
    }
    return nil
}

func inspectGame(_ path: String) -> GameInfo {
    let url = URL(fileURLWithPath: path)
    var exe = Bundle(url: url)?.executableURL
    var root = url.appendingPathComponent("Contents")   // where engine libraries are looked for
    if let e = exe, let target = scriptTarget(e) { exe = target; root = target.deletingLastPathComponent() }
    let archs = exe.map { e -> String in
        let r = shell("/usr/bin/lipo", ["-archs", e.path])
        let out = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.status == 0 && !out.isEmpty ? out : "?"   // e.g. a launcher script instead of a program
    } ?? "?"
    var api = GraphicsAPI.unknown, gl = false, metal = false
    let fm = FileManager.default
    if let exe, shell("/usr/bin/nm", ["-gU", exe.path]).output.contains(" _vkCreateInstance") { return GameInfo(executable: exe.path, archs: archs, api: .staticVulkan) }   // e.g. Raze: MoltenVK is part of the program
    if let en = fm.enumerator(atPath: root.path) {
        for case let f as String in en where f.lowercased().contains("moltenvk") || f.lowercased().contains("libvulkan") { api = .vulkan; break }
    }
    if api == .unknown, let exe {
        // look at what the executable and the SDL/engine libraries next to it link against
        var candidates = [exe.path]
        if let en = fm.enumerator(atPath: root.path) {
            for case let f as String in en where f.hasSuffix(".dylib") && (f.contains("SDL") || f.contains("GLFW") || f.contains("glfw")) { candidates.append(root.appendingPathComponent(f).path) }
        }
        for c in candidates {
            let out = shell("/usr/bin/otool", ["-L", c]).output
            gl = gl || out.contains("OpenGL.framework")
            metal = metal || out.contains("Metal.framework")
            if gl || metal { api = .bridge }
            if gl && metal { break }
        }
    }
    return GameInfo(executable: exe?.path, archs: archs, api: api, linksGL: gl, linksMetal: metal)
}

/// Fingerprint of a bundle: relative path, size and modification time of every file (a few thousand `stat`s, no file is read). Changes to any file inside
/// the game, not only to Info.plist or the executable, make the signed copy get rebuilt.
func bundleFingerprint(_ bundle: URL) -> String {
    var hasher = SHA256()
    let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
    guard let en = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return "v2:" }
    var entries: [String] = []
    for case let url as URL in en {
        guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
        entries.append("\(url.path.dropFirst(bundle.path.count))|\(v.fileSize ?? 0)|\(v.contentModificationDate?.timeIntervalSince1970 ?? 0)")
    }
    for e in entries.sorted() { hasher.update(data: Data(e.utf8)) }
    return "v2:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

@MainActor
final class Launcher: ObservableObject {
    @Published var phase: [UUID: Phase] = [:]
    @Published var log: [UUID: String] = [:]
    @Published var reshadeLog: [UUID: String] = [:]
    /// What ReShade really hooked in the last start, read from its log (nil: not started yet).
    @Published var renderStatus: [UUID: RenderStatus] = [:]
    @Published private(set) var reports: [UUID: RecordedLaunch] = [:]
    private var recordingSince: [UUID: Date] = [:]
    private var gameTail: [UUID: LogTail] = [:], effectTail: [UUID: LogTail] = [:]
    var inspections: [UUID: GameInfo] = [:]
    private var sessions: [UUID: Presets.Session] = [:]
    private var processes: [UUID: TrackedLaunch] = [:]
    private var preparing: [UUID: Task<Void, Never>] = [:]   // start in progress (copy being prepared)
    /// True from the click on Start until the game has quit: a second start, removing or moving the copies must wait.
    func isBusy(_ id: UUID) -> Bool {
        if case .preparing = phase(of: id) { return true }
        return processes[id] != nil || preparing[id] != nil
    }
    private var timers: [UUID: Timer] = [:]

    func phase(of id: UUID) -> Phase { phase[id] ?? .idle }

    func loadReport(for id: UUID) {
        if reports[id] == nil { reports[id] = RecordedLaunch.load(for: id) }
    }

    private func completeReport(_ game: Game, outcome: String) {
        let id = game.id
        guard let start = recordingSince.removeValue(forKey: id) else { return }
        let report = DiagnosticReport(game: game, status: renderStatus[id] ?? RenderStatus(),
                                      gameLog: log[id] ?? "", reshadeLog: reshadeLog[id] ?? "",
                                      outcome: outcome, duration: Date().timeIntervalSince(start))
        let entry = RecordedLaunch(date: start, report: report)
        reports[id] = entry
        do { try entry.save(for: id) }
        catch { reportSaveFailed.insert(id); return }
        reportSaveFailed.remove(id)
    }
    @Published private(set) var reportSaveFailed = Set<UUID>()

    private func fail(_ game: Game, _ message: String, outcome: String = "launch failed") {
        phase[game.id] = .failed(message)
        completeReport(game, outcome: outcome)
    }

    // MARK: copy + sign
    /// Quetoo (and maybe others) replaces its own files when it finds a newer version, which brings back the original hardened signature and loses ReShade. A `.managed`
    /// marker tells its updater that the installation is managed from outside, so it leaves the copy alone.
    nonisolated static func markManaged(_ bundle: URL) {
        for sub in ["Contents/MacOS", "Contents/Resources"] { FileManager.default.createFile(atPath: bundle.appendingPathComponent(sub).appendingPathComponent(".managed").path, contents: Data()) }
    }

    /// True when the bundle's main executable carries an ad-hoc signature without hardened runtime (the state the launcher creates).
    nonisolated static func isAdHocSigned(_ bundle: URL) -> Bool {
        guard let exe = Bundle(url: bundle)?.executableURL else { return false }
        let out = shell("/usr/bin/codesign", ["-dv", exe.path]).output
        return out.contains("Signature=adhoc") && !out.contains("(runtime)")
    }

    /// Creates (or reuses) a re-signed copy of the game without hardened runtime, so the layer can be injected.
    nonisolated static func prepareCopy(_ game: Game, force: Bool, status: @escaping @Sendable (String) -> Void) throws -> URL {
        let fm = FileManager.default
        let src = URL(fileURLWithPath: game.sourcePath)
        // an external drive may not be mounted: do not create "/Volumes/<name>" by accident
        guard fm.fileExists(atPath: Paths.copies.deletingLastPathComponent().path) else { throw PackageError.failed(L("The folder for game copies is not available: %@", Paths.copies.path)) }
        try fm.createDirectory(at: Paths.copies, withIntermediateDirectories: true)
        let dir = Paths.copies.appendingPathComponent(game.id.uuidString)
        let dst = dir.appendingPathComponent(src.lastPathComponent)
        let stampFile = dir.appendingPathComponent("stamp.txt")
        let stamp = bundleFingerprint(src)
        if !force, fm.fileExists(atPath: dst.path), (try? String(contentsOf: stampFile, encoding: .utf8)) == stamp {
            // Some games update themselves in place (Quetoo): that brings back the original, hardened-runtime signature, which blocks injecting ReShade. Sign again when needed.
            if !isAdHocSigned(dst) {
                status(L("Signing the copy (ad-hoc) …"))
                _ = shell("/bin/chmod", ["-R", "u+w", dst.path]); _ = shell("/usr/bin/xattr", ["-cr", dst.path]); markManaged(dst)
                let r = shell("/usr/bin/codesign", ["--force", "--deep", "-s", "-", dst.path])
                guard r.status == 0 else { throw LaunchError.step("codesign", r.output) }
            }
            return dst
        }

        status(L("Copying %@ …", src.lastPathComponent))
        try? fm.removeItem(at: dir); try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var r = shell("/usr/bin/ditto", [src.path, dst.path])
        guard r.status == 0 else { throw LaunchError.step("ditto", r.output) }
        _ = shell("/bin/chmod", ["-R", "u+w", dst.path]) // frameworks of some games are read-only
        _ = shell("/usr/bin/xattr", ["-cr", dst.path])
        markManaged(dst)
        status(L("Signing the copy (ad-hoc) …"))
        r = shell("/usr/bin/codesign", ["--force", "--deep", "-s", "-", dst.path])
        guard r.status == 0 else { throw LaunchError.step("codesign", r.output) }
        try stamp.write(to: stampFile, atomically: true, encoding: .utf8)
        return dst
    }

    /// The previous start's ReShade.log is kept as ReShade.previous.log (for comparing two runs), the current one starts empty.
    nonisolated static func archiveLog(_ instance: URL) {
        let fm = FileManager.default, log = instance.appendingPathComponent("ReShade.log"), old = instance.appendingPathComponent("ReShade.previous.log")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: log, to: old)
    }

    /// MacShade's own environment for a game, minus the per-game switches: they are set from the game's profile below, so a value that MacShade itself was started with must not stay in force when the profile says off.
    nonisolated static func inheritedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in ["MACSHADE_PIPELINE", "MACSHADE_PIPELINE_METAL", "MACSHADE_PIPELINE_FILTER", "MACSHADE_FPS_LIMIT", "MACSHADE_LOGGING", "MACSHADE_LOG_STDERR"] { env[key] = nil }
        return env
    }

    // MARK: ReShade instance (per game configuration folder)

    /// One read/modify/write per preparation. Do not mark migrations complete if the write failed.
    @discardableResult
    static func prepareInstance(_ game: Game, info: GameInfo? = nil) throws -> URL {
        let fm = FileManager.default, dir = Paths.instance(for: game)
        let screenshots = dir.appendingPathComponent("Screenshots")
        for d in [dir, screenshots, dir.appendingPathComponent("cache")] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let ini = dir.appendingPathComponent("ReShade.ini")
        var config = try INI(reading: ini, create: true)
        let collections = Paths.collectionDirs()
        func paths(_ folder: String) -> String {
            collections.map { $0.appendingPathComponent(folder).path }
                .filter { fm.fileExists(atPath: $0) }.map { $0 + "/**" }.joined(separator: ",")
        }
        config.set("GENERAL", "EffectSearchPaths", paths("Shaders"))
        config.set("GENERAL", "TextureSearchPaths", paths("Textures"))
        config.set("GENERAL", "IntermediateCachePath", dir.appendingPathComponent("cache").path)
        config.set("GENERAL", "SkipLoadingDisabledEffects", "1", ifMissing: true)
        try Presets.writeDefault(for: game)
        config.set("GENERAL", "PresetPath", Presets.url(Presets.defaultName, for: game).path, ifMissing: true)
        config.set("SCREENSHOT", "SavePath", screenshots.path, ifMissing: true)
        config.set("OVERLAY", "ShowFPS", "1", ifMissing: true)
        let applied = dir.appendingPathComponent(".keys")
        let wanted = "\(game.overlayKey.iniValue);\(game.screenshotKey.iniValue);\(game.effectsKey.iniValue)"
        let updateKeys = (try? String(contentsOf: applied, encoding: .utf8)) != wanted
        if updateKeys {
            config.set("INPUT", "KeyOverlay", game.overlayKey.iniValue)
            config.set("INPUT", "KeyScreenshot", game.screenshotKey.iniValue)
            config.set("INPUT", "KeyEffects", game.effectsKey.iniValue)
        }
        let depthDefs = dir.appendingPathComponent(".depthdefs")
        let updateDepth = info != nil && !fm.fileExists(atPath: depthDefs.path)
        if updateDepth && info?.api == .bridge && (config.get("GENERAL", "PreprocessorDefinitions") ?? "").isEmpty {
            config.set("GENERAL", "PreprocessorDefinitions", "RESHADE_DEPTH_INPUT_IS_REVERSED=0")
        }
        let shots = dir.appendingPathComponent(".shots")
        let resetShots = fm.fileExists(atPath: shots.path)
        if resetShots { config.set("SCREENSHOT", "SaveBeforeShot", "0") }
        try config.write(to: ini)
        if updateKeys { try wanted.write(to: applied, atomically: true, encoding: .utf8) }
        if updateDepth { try Data().write(to: depthDefs) }
        if resetShots { try fm.removeItem(at: shots) }
        return dir
    }

    private func beginSession(_ game: Game, info: GameInfo? = nil) throws -> URL {
        let dir = try Self.prepareInstance(game, info: info)
        sessions[game.id] = try Presets.Session.begin(game)
        gameTail[game.id] = nil
        effectTail[game.id] = nil
        renderStatus[game.id] = nil
        return dir
    }

    private func finishSession(_ game: Game) {
        guard let session = sessions.removeValue(forKey: game.id) else { return }
        do { try session.finish(game) }
        catch { phase[game.id] = .failed(error.localizedDescription) }
    }

    // MARK: run
    func start(_ game: Game, force: Bool = false) {
        guard !isBusy(game.id) else { return }
        renderStatus[game.id] = nil
        log[game.id] = nil
        reshadeLog[game.id] = nil
        recordingSince[game.id] = game.diagnosticLogging ? Date() : nil
        if game.captureMode { startFiltered(game); return }
        guard FileManager.default.fileExists(atPath: Paths.dylib.path) else { fail(game, L("libmacshade.dylib is missing from the app bundle."), outcome: "missing library"); return }
        phase[game.id] = .preparing(L("Preparing …"))
        let id = game.id
        let known = inspections[id]
        preparing[id] = Task.detached {
            do {
                let info = known ?? inspectGame(game.sourcePath)
                if info.api == .staticVulkan { throw PackageError.failed(info.api.label) }
                if info.archs != "?" && !info.archs.contains("arm64") {
                    throw PackageError.failed(L("No arm64 version – ReShade cannot be loaded."))
                }
                try Task.checkCancellation()
                let copy = try Launcher.prepareCopy(game, force: force) { msg in Task { @MainActor in if self.preparing[id] != nil { self.phase[id] = .preparing(msg) } } }
                await MainActor.run { if !Task.isCancelled { self.launch(game, copy: copy, info: info) } }   // stopped meanwhile: do not start
            } catch { await MainActor.run { if !Task.isCancelled { self.fail(game, "\(error)", outcome: "game preparation failed") } } }
            await MainActor.run { self.preparing[id] = nil }
        }
    }

    private func launch(_ game: Game, copy: URL, info: GameInfo) {
        guard var exe = Bundle(url: copy)?.executableURL else { fail(game, L("No executable found in the app package."), outcome: "missing executable"); return }
        let viaScript = scriptTarget(exe)
        if let viaScript { exe = viaScript }   // started straight from where the script points, see scriptTarget
        let instance: URL
        do { instance = try beginSession(game, info: info) }
        catch { fail(game, error.localizedDescription, outcome: "profile preparation failed"); return }
        let arguments = GameArguments.resolve(game, executable: exe.lastPathComponent, copied: viaScript == nil)
        let p = Process(); p.executableURL = exe; p.arguments = arguments
        var env = Launcher.inheritedEnvironment()
        env["DYLD_INSERT_LIBRARIES"] = Paths.dylib.path
        // prefer the MoltenVK the game ships: the game was built and tested against that version
        let bundle = viaScript != nil ? exe.deletingLastPathComponent() : exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let own = FileManager.default.enumerator(atPath: bundle.path)?.compactMap { $0 as? String }.first { $0.hasSuffix("/libMoltenVK.dylib") || $0 == "libMoltenVK.dylib" }
        env["MACSHADE_MOLTENVK"] = own.map { bundle.appendingPathComponent($0).path } ?? Paths.dylib.deletingLastPathComponent().appendingPathComponent("libMoltenVK.dylib").path
        env["MACSHADE_BASE"] = instance.path
        if game.pipeline { env["MACSHADE_PIPELINE"] = "1" }
        if game.pipelineMetal { env["MACSHADE_PIPELINE_METAL"] = "1" }
        if game.fpsLimit > 0 { env["MACSHADE_FPS_LIMIT"] = String(game.fpsLimit) }
        p.environment = env
        run(p, target: .game(started: Date()), game: game, instance: instance)
    }

    /// Opens the game as it is, without ReShade (no copy, no injection), with the start parameters of the game.
    func startPlain(_ game: Game) {
        let id = game.id
        guard canOpenProfile(game) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = GameArguments.resolve(game, suppressRestore: false)
        config.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: game.sourcePath), configuration: config) { _, error in
            if let error { Task { @MainActor in self.phase[id] = .failed(L("Launch failed: %@", error.localizedDescription)) } }
        }
    }

    // macOS may reuse an existing Raze process and ignore the requested game archive.
    private func canOpenProfile(_ game: Game) -> Bool {
        guard Duke3D.matches(game) else { return true }
        let url = URL(fileURLWithPath: game.sourcePath)
        if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }) {
            phase[game.id] = .failed(L("Quit Raze before starting Duke Nukem 3D."))
            return false
        }
        return true
    }

    // MARK: screen filter mode
    /// Starts the game normally (no copy, no injection) and the helper that filters its window.
    private func startFiltered(_ game: Game) {
        guard canOpenProfile(game) else { completeReport(game, outcome: "game already open"); return }
        let id = game.id
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "MacShadeFilter"), FileManager.default.fileExists(atPath: Paths.dylib.path) else { fail(game, L("The screen filter helper is missing from the app bundle."), outcome: "missing screen filter"); return }
        // without the Screen Recording permission nothing works: ask now and do not start the game unfiltered
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess(); fail(game, L("Screen filter mode needs permission: allow MacShade under System Settings > Privacy & Security > Screen & System Audio Recording, then start again."), outcome: "screen recording permission missing"); return }
        phase[id] = .preparing(L("Starting the game …"))
        let instance: URL
        do { instance = try beginSession(game) }
        catch { fail(game, error.localizedDescription, outcome: "profile preparation failed"); return }
        let appURL = URL(fileURLWithPath: game.sourcePath)
        let begin: (pid_t) -> Void = { pid in self.runHelper(game, helper: helper, pid: pid, instance: instance) }
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.standardizedFileURL == appURL.standardizedFileURL && !$0.isTerminated }) { begin(running.processIdentifier); return }
        let arguments = GameArguments.resolve(game)
        let config = NSWorkspace.OpenConfiguration(); config.arguments = arguments; config.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
            Task { @MainActor in
                if let app { begin(app.processIdentifier) } else { self.finishSession(game); self.fail(game, L("Launch failed: %@", error?.localizedDescription ?? "?")) }
            }
        }
    }

    private func runHelper(_ game: Game, helper: URL, pid: pid_t, instance: URL) {
        func mac(_ k: KeyBinding) -> String {
            let code = KeyNames.macToVK.filter { $0.value == k.vk }.keys.min() ?? 0xFFFF
            return "\(code == 0xFFFF ? -1 : Int(code)):\((k.ctrl ? 1 : 0) | (k.shift ? 2 : 0) | (k.alt ? 4 : 0))"
        }
        let p = Process(); p.executableURL = helper
        p.arguments = ["--pid", String(pid), "--overlay", mac(game.overlayKey), "--effects", mac(game.effectsKey), "--screenshot", mac(game.screenshotKey)] + (game.captureHalfResolution ? ["--scale", "0.5"] : game.captureDynamic ? ["--dynamic"] : [])
        var env = Launcher.inheritedEnvironment()
        env["MACSHADE_LIB"] = Paths.dylib.path
        env["MACSHADE_MOLTENVK"] = Paths.dylib.deletingLastPathComponent().appendingPathComponent("libMoltenVK.dylib").path
        env["MACSHADE_BASE"] = instance.path
        if game.fpsLimit > 0 { env["MACSHADE_FPS_LIMIT"] = String(game.fpsLimit) }
        env["MACSHADE_PIPELINE_FILTER"] = game.pipelineFilter ? "1" : "0"
        p.environment = env
        run(p, target: .screenFilter(gamePID: pid), game: game, instance: instance)
    }

    private func run(_ p: Process, target: TrackedLaunch.Target, game: Game, instance: URL) {
        let id = game.id
        let output: LaunchOutput
        do { output = try LaunchOutput.configure(p, game: game, instance: instance) }
        catch {
            finishSession(game)
            fail(game, L("Log file is not writable."), outcome: "output setup failed")
            return
        }
        p.terminationHandler = { proc in
            Task { @MainActor in
                guard let launch = self.processes[id], launch.process === proc, let output = launch.output else { return }
                self.timers.removeValue(forKey: id)?.invalidate()
                self.processes[id] = nil
                self.readOutput(id, output, final: true)
                self.phase[id] = launch.finalPhase(reason: proc.terminationReason, status: proc.terminationStatus, log: self.log[id] ?? "")
                let outcome = proc.terminationReason == .uncaughtSignal
                    ? "signal \(proc.terminationStatus)" + (proc.terminationStatus == SIGABRT ? " (SIGABRT)" : "")
                    : "exit \(proc.terminationStatus)"
                self.completeReport(game, outcome: (launch.stopRequested ? "stop requested, " : "") + outcome)
                self.finishSession(game)
            }
        }
        do { try p.run() } catch { finishSession(game); fail(game, L("Launch failed: %@", error.localizedDescription)); return }
        processes[id] = TrackedLaunch(process: p, target: target, output: output)
        phase[id] = .running
        timers[id] = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self, weak p] _ in
            Task { @MainActor in
                guard let self, let p, let launch = self.processes[id], launch.process === p, let output = launch.output else { return }
                self.readOutput(id, output, final: false)
            }
        }
    }

    private func readOutput(_ id: UUID, _ output: LaunchOutput, final: Bool) {
        if case .live(let stream) = output {
            let status = stream.snapshot(final: final)
            if renderStatus[id] != status { renderStatus[id] = status }
            return
        }
        guard case .files(let url) = output else { return }
        if let text = gameTail[id, default: LogTail()].refresh(url), log[id] != text { log[id] = text }
        let reshade = Paths.instances.appendingPathComponent(id.uuidString).appendingPathComponent("ReShade.log")
        if let text = effectTail[id, default: LogTail()].refresh(reshade, parse: true) {
            if reshadeLog[id] != text { reshadeLog[id] = text }
            let status = effectTail[id]?.status
            if renderStatus[id] != status { renderStatus[id] = status }
        }
    }

    func stop(_ game: Game) {
        guard let launch = processes[game.id] else {
            if let t = preparing[game.id] { t.cancel(); phase[game.id] = .idle; recordingSince[game.id] = nil }
            return
        }
        if launch.process.isRunning {
            let accepted = processes[game.id]?.requestStop(
                quit: { GameStop.quit(pid: launch.process.processIdentifier) },
                terminate: { launch.process.terminate() }
            )
            if accepted == false && launch.process.isRunning {
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = L("MacShade could not ask ioquake3 to quit. Please quit from the game menu.")
                if let window = NSApp.keyWindow { alert.beginSheetModal(for: window, completionHandler: nil) }
                else { alert.runModal() }
            }
        }
        if case .screenFilter(let pid) = launch.target { NSRunningApplication(processIdentifier: pid)?.terminate() }
    }
}

enum LaunchError: Error, CustomStringConvertible {
    case step(String, String)
    var description: String { switch self { case .step(let s, let o): return L("%@ failed: %@", s, o) } }
}
