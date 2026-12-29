import Foundation

/// Resolve engine-specific defaults at launch. Never write inferred paths or
/// display settings back into the user's parameter string.
enum GameArguments {
    static func isIOQuake3(_ executable: String) -> Bool {
        executable.lowercased().range(of: #"^ioquake3(?:[._-](?:arm64e?|aarch64|x86_64|amd64|i386|universal))?\z"#,
                                      options: .regularExpression) != nil
    }

    static func resolve(_ game: Game, executable: String? = nil, copied: Bool = false,
                        suppressRestore: Bool = true) -> [String] {
        let source = URL(fileURLWithPath: game.sourcePath)
        let name = executable ?? Bundle(url: source)?.executableURL?.lastPathComponent
            ?? source.deletingPathExtension().lastPathComponent
        var args = splitArguments(game.arguments)
        if name.lowercased() == "vkquake" {
            args = vkDisplayArguments(args)
        } else if copied && isIOQuake3(name) {
            // The re-signed app no longer has the original baseq3 sibling.
            // Keep mods, user overrides and fs_homepath intact.
            let lower = args.map { $0.lowercased() }
            let explicit = lower.contains("+fs_basepath") || zip(lower, lower.dropFirst()).contains {
                ["+set", "+seta", "+setu", "+sets"].contains($0) && $1 == "fs_basepath"
            }
            let root = source.deletingLastPathComponent()
            let pak = root.appendingPathComponent("baseq3/pak0.pk3")
            if !explicit, (try? pak.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               FileManager.default.isReadableFile(atPath: pak.path) {
                args.insert(contentsOf: ["+set", "fs_basepath", root.path], at: 0)
            }
        }
        // Quake-style engines treat everything after a +command as part of its value.
        if suppressRestore && game.suppressRestoreDialog && !args.contains("-ApplePersistenceIgnoreState") {
            args.insert(contentsOf: ["-ApplePersistenceIgnoreState", "YES"],
                        at: args.firstIndex { $0.hasPrefix("+") } ?? args.endIndex)
        }
        return args
    }

    static let vkWindow = ["-w", "-window", "-windowed"]
    static let vkFull = ["-f", "-fullscreen"]
    static let vkDisplayFlags = vkWindow + vkFull + ["-current"]

    /// vkQuake rejects unsupported exclusive sizes (e.g. a saved 1280x960
    /// window on a Retina display) and silently falls back to a window.
    private static func vkDisplayArguments(_ args: [String]) -> [String] {
        guard let last = args.last(where: { vkWindow.contains($0) || vkFull.contains($0) }) else { return args }
        let window = vkWindow.contains(last)
        let custom = args.contains("-width") || args.contains("-height")
        var output: [String] = []
        for arg in args {
            if vkDisplayFlags.contains(arg) {
                if output.contains("-window") || output.contains("-fullscreen") { continue }
                if !window && (!custom || args.contains("-current")) { output.append("-current") }
                output.append(window ? "-window" : "-fullscreen")
            } else {
                output.append(arg)
            }
        }
        return output
    }
}
