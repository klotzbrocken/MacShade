import AppKit
import SwiftUI

/// A ready-made start parameter for a game. `verified`: the option really occurs in the game's program (checked with `strings`); the others are common for the engine.
struct LaunchSuggestion: Identifiable {
    enum DisplayMode: Hashable { case automatic, window, borderless, fullscreen }
    enum Kind { case plain, folder(flag: String), file(flag: String) }
    var id: String { title }
    var title: String
    var arguments = ""
    var kind = Kind.plain
    var prepend = false     // must be the first argument (e.g. an Unreal map URL)
    var verified = true
    var display: DisplayMode?
}

enum LaunchOptions {
    /// Suggestions for the games MacShade knows, by engine; matched on the game's name.
    static func suggestions(for game: Game, desktop: CGSize? = NSScreen.screens.first?.frame.size) -> [LaunchSuggestion] {
        let app = URL(fileURLWithPath: game.sourcePath).deletingPathExtension().lastPathComponent.lowercased()
        let n = ["vkquake", "ioquake3", "quake3e", "quetoo", "raze", "uzdoom"].contains(app) ? app : game.name.lowercased()
        if n.contains("quake3") || n.contains("quake iii") || n.contains("quake 3") {   // ioquake3 / Quake3e (cvar names from the Quake3e source)
            return [
                .init(title: "Windowed 1280×800", arguments: "+set r_fullscreen 0 +set r_mode -1 +set r_customwidth 1280 +set r_customheight 800", display: .window),
                .init(title: "Fullscreen at desktop resolution", arguments: "+set in_nograb 0 +set r_fullscreen 1 +set r_mode -2 +set r_modeFullscreen -2", display: .fullscreen),
                .init(title: "MSAA 4×", arguments: "+set r_fbo 1 +set r_ext_multisample 4"),
                .init(title: "HDR and bloom", arguments: "+set r_fbo 1 +set r_hdr 1 +set r_bloom 1"),
                .init(title: "Anisotropic filtering 16×", arguments: "+set r_ext_texture_filter_anisotropic 1 +set r_ext_max_anisotropy 16"),
                .init(title: "VSync on", arguments: "+set r_swapInterval 1"),
                .init(title: "Frame rate limit 100", arguments: "+set com_maxfps 100"),
                .init(title: "Show FPS", arguments: "+set cg_drawFPS 1", verified: false),
                .init(title: "Bot match on q3dm17", arguments: "+set sv_pure 0 +set bot_minplayers 8 +map q3dm17", verified: false),
            ]
        }
        if n.contains("vkquake") || (n.contains("quake") && !n.contains("quake 2") && !n.contains("quake ii") && !n.contains("quake 3") && !n.contains("quake3")) {
            return [
                .init(title: "Game data folder …", kind: .folder(flag: "-basedir")),
                .init(title: "Windowed", arguments: "-window", display: .window),
                .init(title: "Fullscreen", arguments: n.contains("vkquake") ? "-current -fullscreen" : "-fullscreen", display: .fullscreen),
                .init(title: "Resolution 1920×1080", arguments: "-width 1920 -height 1080"),
                .init(title: "Resolution 2560×1440", arguments: "-width 2560 -height 1440"),
                .init(title: "No sound", arguments: "-nosound"),
                .init(title: "No gamepad", arguments: "-nojoy"),
                .init(title: "Desktop resolution", arguments: "-current"),
                .init(title: "Refresh rate 100 Hz", arguments: "-refreshrate 100"),
                .init(title: "Hipnotic mission pack", arguments: "-hipnotic"),
                .init(title: "Rogue mission pack", arguments: "-rogue"),
                .init(title: "Write console log to a file", arguments: "-condebug"),
                .init(title: "Start map E1M1", arguments: "+map e1m1", verified: false),
            ]
        }
        if n.contains("doom") || n.contains("raze") {
            return [
                n.contains("raze") ? .init(title: "Game data file …", kind: .file(flag: "-gamegrp"))
                    : .init(title: "IWAD file …", kind: .file(flag: "-iwad")),
                .init(title: "Add a mod file …", kind: .file(flag: "-file")),
                .init(title: "Resolution 1920×1080", arguments: "-width 1920 -height 1080"),
                .init(title: "Start on map 1", arguments: "-warp 1"),
                .init(title: "Skill level 3", arguments: "-skill 3"),
                .init(title: "No monsters", arguments: "-nomonsters"),
                .init(title: "Fast monsters", arguments: "-fast"),
                .init(title: "Respawning monsters", arguments: "-respawn"),
                .init(title: "Deathmatch", arguments: "-deathmatch"),
                .init(title: "Turbo speed", arguments: "-turbo 150"),
                .init(title: "Skip autoload files", arguments: "-noautoload"),
                .init(title: "No sound", arguments: "-nosound"),
                .init(title: "No music", arguments: "-nomusic"),
            ]
        }
        if n.contains("yamagi") || n.contains("quake ii") || n.contains("quake 2") {
            return [
                .init(title: "Colosseum deathmatch with bots (q2dm1)", arguments: "+set game colosseum +set maxclients 32 +exec configs/dm.cfg +map q2dm1"),
                .init(title: "OpenGL 1.x renderer", arguments: "+set vid_renderer gl1"),
                .init(title: "Windowed", arguments: "+set vid_fullscreen 0", display: .window),
                .init(title: "Fullscreen at desktop resolution", arguments: "+set vid_fullscreen 2 +set r_mode -2", display: .fullscreen),
                .init(title: "Weapons stay", arguments: "+set dmflags 4"),
                .init(title: "Show FPS", arguments: "+set cl_showfps 1"),
                .init(title: "VSync on", arguments: "+set r_vsync 1"),
                .init(title: "MSAA 4×", arguments: "+set r_msaa_samples 4"),
                .init(title: "Anisotropic filtering 16×", arguments: "+set r_anisotropic 16"),
                .init(title: "Frame rate limit 100", arguments: "+set vid_maxfps 100"),
                .init(title: "OpenGL 3.2 renderer", arguments: "+set vid_renderer gl3"),
                .init(title: "Portable (settings next to the game)", arguments: "-portable"),
                .init(title: "Window 1280×800", arguments: "+set r_mode -1 +set r_customwidth 1280 +set r_customheight 800"),
                .init(title: "Game data folder …", kind: .folder(flag: "-datadir")),
                .init(title: "Capture the flag with bots (q2ctf1)", arguments: "+set game colosseum +set maxclients 32 +exec configs/ctf.cfg +map q2ctf1", verified: false),
            ]
        }
        if n.contains("quetoo") {
            // SDL takes the desktop dimensions in points. The actual drawable can
            // be twice as large on Retina. Borderless mode can leave the Dock visible.
            var exclusive = "+set r_fullscreen 2"
            if let desktop, desktop.width > 0, desktop.height > 0 {
                exclusive += " +set r_windowWidth \(Int(desktop.width)) +set r_windowHeight \(Int(desktop.height))"
            }
            return [
                .init(title: "Windowed", arguments: "+set r_fullscreen 0", display: .window),
                .init(title: "Borderless window", arguments: "+set r_fullscreen 1", display: .borderless),
                .init(title: "Exclusive fullscreen", arguments: exclusive, display: .fullscreen),
                .init(title: "Window 1920×1080", arguments: "+set r_windowWidth 1920 +set r_windowHeight 1080"),
                .init(title: "Without vsync", arguments: "+set r_swapInterval 0"),
                .init(title: "Disable in-game FPS limit", arguments: "+set cl_maxFps -1"),
                .init(title: "Anisotropic filtering 16×", arguments: "+set r_anisotropy 16"),
                .init(title: "Sound off", arguments: "+set s_volume 0"),
            ]
        }
        if n.contains("ut2004") {
            return [
                .init(title: "Start a deathmatch with bots (Rankin)", arguments: "DM-Rankin?Game=XGame.xDeathMatch?numbots=6", prepend: true),
                .init(title: "No sound", arguments: "-nosound", verified: false),
            ]
        }
        if n.contains("unreal") || n.contains("ut99") || n == "ut" {
            return [
                .init(title: "Start a deathmatch with bots (Deck16)", arguments: "DM-Deck16][?game=Botpack.DeathMatchPlus?numbots=6", prepend: true, verified: false),
                .init(title: "Skip intro video", arguments: "-nointro", verified: false),
                .init(title: "No sound", arguments: "-nosound", verified: false),
            ]
        }
        return []
    }

    /// Splits like the launcher does, and joins again with quotes where needed.
    static func join(_ tokens: [String]) -> String {
        tokens.map { word in
            guard word.isEmpty || word.contains("][") || word.contains(where: { $0.isWhitespace || $0 == "'" || $0 == "\"" }) else { return word }
            // A literal double quote is a single-quoted segment between two double-quoted segments.
            return "\"" + word.replacingOccurrences(of: "\"", with: "\"'\"'\"") + "\""
        }.joined(separator: " ")
    }

    static func displayMode(_ options: [LaunchSuggestion], arguments: String) -> LaunchSuggestion.DisplayMode {
        let tokens = splitArguments(arguments)
        let modes = options.compactMap(\.display)
        for i in tokens.indices.reversed() {
            if GameArguments.vkWindow.contains(tokens[i]) { return .window }
            if GameArguments.vkFull.contains(tokens[i]) || tokens[i] == "-current" { return .fullscreen }
            guard isSet(tokens[i]), i + 2 < tokens.count else { continue }
            let key = tokens[i + 1].lowercased()
            guard key == "r_fullscreen" || key == "vid_fullscreen" else { continue }
            if tokens[i + 2] == "0" { return .window }
            if modes.contains(.borderless) && tokens[i + 2] == "1" { return .borderless }
            return .fullscreen
        }
        return .automatic
    }

    private static func isSet(_ token: String) -> Bool {
        ["+set", "+seta"].contains(token.lowercased())
    }

    private static func removeAssignments(_ keys: Set<String>, from tokens: inout [String]) {
        for i in tokens.indices.reversed() where isSet(tokens[i]) {
            guard i + 1 < tokens.count, keys.contains(tokens[i + 1].lowercased()) else { continue }
            let hasValue = i + 2 < tokens.count && !tokens[i + 2].hasPrefix("+") && !tokens[i + 2].hasPrefix("-Apple")
            tokens.removeSubrange(i..<(i + (hasValue ? 3 : 2)))
        }
    }

    static func resetDisplay(_ arguments: String) -> String {
        var tokens = splitArguments(arguments)
        tokens.removeAll { GameArguments.vkDisplayFlags.contains($0) }
        removeAssignments(["vid_fullscreen", "r_fullscreen"], from: &tokens)
        return join(tokens)
    }

    /// Adds `arguments` (replacing a value-taking flag that is already there, ignoring exact duplicates).
    static func adding(_ suggestion: LaunchSuggestion, value: String? = nil, to current: String) -> String {
        var tokens = splitArguments(current)
        var new = splitArguments(suggestion.arguments)
        switch suggestion.kind {
        case .folder(let flag), .file(let flag):
            guard let value else { return current }
            removeFlag(flag, in: &tokens)
            if flag == "-gamegrp" { removeFlag("-iwad", in: &tokens) }
            new = [flag, value]
        case .plain:
            // the same flags again would only repeat what is there; a flag with a value (+set name value) replaces the old value
            if new.contains("-fullscreen") || new.contains("-window") || new == ["-current"] {
                tokens.removeAll { GameArguments.vkDisplayFlags.contains($0) }
                if new.contains("-current") {
                    for flag in ["-width", "-height", "-refreshrate"] { removeFlag(flag, in: &tokens) }
                }
            } else if new.first == "+set", new.count >= 3 {
                // Multi-setting suggestions must replace every matching assignment.
                // Work backwards so removal leaves preceding indices intact.
                let keys = Set(new.indices.compactMap { i in
                    new[i] == "+set" && i + 2 < new.count ? new[i + 1].lowercased() : nil
                })
                removeAssignments(keys, from: &tokens)
            }
            else if new.count == 1, tokens.contains(new[0]) { return current }
            else if new.first == "-width" || new.first == "-height" {
                tokens.removeAll { $0 == "-current" }
                removeFlag("-width", in: &tokens)
                removeFlag("-height", in: &tokens)
            }
        }
        tokens = suggestion.prepend ? new + tokens : tokens + new
        return join(tokens)
    }

    private static func removeFlag(_ flag: String, in tokens: inout [String]) {
        for i in tokens.indices.reversed() where tokens[i] == flag {
            tokens.remove(at: i)
            if i < tokens.count, !tokens[i].hasPrefix("-"), !tokens[i].hasPrefix("+") { tokens.remove(at: i) }
        }
    }
}

/// "Start parameters" box: the argument line, suggestions for this game, and pickers that insert a real path.
struct LaunchOptionsBox: View {
    @Binding var game: Game

    var body: some View {
        let all = LaunchOptions.suggestions(for: game)
        VStack(alignment: .leading, spacing: 14) {
            Text("Passed to the game at every start. A map URL (Unreal games) has to come first; the suggestions take care of that.").font(.system(size: 12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                Text("PARAMETERS").font(.system(size: 12, weight: .bold)).tracking(0.8).foregroundStyle(Theme.muted)
                TextField("Parameters for the game (e.g. -basedir \"/path/to/data\")", text: $game.arguments)
                    .textFieldStyle(.plain).font(.system(size: 14, design: .monospaced)).padding(12)
                    .background(Theme.bg, in: RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.lineStrong))
                Flow {
                    Button("Insert folder …") { insertPath(directories: true) }.buttonStyle(SoftButton())
                    Button("Insert file …") { insertPath(directories: false) }.buttonStyle(SoftButton())
                    Button("Clear") { game.arguments = "" }.buttonStyle(SoftButton()).disabled(game.arguments.isEmpty)
                }
            }
            if all.isEmpty {
                Text("No suggestions for this game yet.").font(.system(size: 13)).foregroundStyle(Theme.muted)
            } else {
                let checked = all.filter(\.verified), other = all.filter { !$0.verified }
                VStack(alignment: .leading, spacing: 10) {
                    Text("FOUND IN THE GAME'S PROGRAM").font(.system(size: 12, weight: .bold)).tracking(0.8).foregroundStyle(Theme.good)
                    Flow { ForEach(checked) { chip($0, verified: true) } }
                    if !other.isEmpty {
                        Text("COMMON FOR THIS ENGINE (NOT CHECKED)").font(.system(size: 12, weight: .bold)).tracking(0.8).foregroundStyle(Theme.muted).padding(.top, 8)
                        Flow { ForEach(other) { chip($0, verified: false) } }
                    }
                }
            }
        }
    }

    private func chip(_ item: LaunchSuggestion, verified: Bool) -> some View {
        Button { apply(item) } label: {
            HStack(spacing: 6) {
                if verified { Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundStyle(Theme.good) }
                Text(LocalizedStringKey(item.title)).font(.system(size: 13, weight: .medium))
            }
            .padding(.horizontal, 12).padding(.vertical, 8).background(Theme.card, in: Capsule()).overlay(Capsule().stroke(Theme.lineStrong))
        }.buttonStyle(.plain)
    }

    private func apply(_ item: LaunchSuggestion) {
        switch item.kind {
        case .plain: game.arguments = LaunchOptions.adding(item, to: game.arguments)
        case .folder, .file:
            let panel = NSOpenPanel()
            if case .folder = item.kind { panel.canChooseDirectories = true; panel.canChooseFiles = false } else { panel.canChooseDirectories = false; panel.canChooseFiles = true }
            panel.message = L(item.title)
            if panel.runModal() == .OK, let url = panel.url { game.arguments = LaunchOptions.adding(item, value: url.path, to: game.arguments) }
        }
    }

    private func insertPath(directories: Bool) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = directories; panel.canChooseFiles = !directories
        if panel.runModal() == .OK, let url = panel.url { game.arguments = LaunchOptions.join(splitArguments(game.arguments) + [url.path]) }
    }
}
