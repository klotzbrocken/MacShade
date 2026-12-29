import Foundation

/// Raze is the application. Duke Nukem 3D is a separate Build resource archive.
enum Duke3D {
    static let title = "Duke Nukem 3D (Raze)"
    static let razeIdentifier = "org.zdoom.raze"
    static let archiveName = "DUKE3D.GRP"
    static var preferences: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/raze.ini")
    }

    static func isRaze(_ url: URL) -> Bool {
        guard let app = Bundle(url: url), app.bundleIdentifier == razeIdentifier,
              let exe = app.executableURL else { return false }
        return FileManager.default.isExecutableFile(atPath: exe.path)
    }

    /// Validate the small GRP header and directory bounds without loading the game.
    static func isArchive(_ url: URL) -> Bool {
        guard url.lastPathComponent.caseInsensitiveCompare(archiveName) == .orderedSame,
              let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attrs.isRegularFile == true, let size = attrs.fileSize,
              let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 16), header.count == 16,
              header.starts(with: "KenSilverman".utf8) else { return false }
        let count = header.suffix(4).reversed().reduce(0) { ($0 << 8) | Int($1) }
        return count > 0 && size >= 16 + count * 16
    }

    /// Also used by the Game Hub and drag & drop. Raze lists multiple Path keys.
    /// Only read explicit game directories, ignoring wildcard and add-on searches.
    static func configuredArchive(in ini: URL = preferences) -> URL? {
        guard let text = try? String(contentsOf: ini, encoding: .utf8) else { return nil }
        var inGames = false
        for line in text.split(whereSeparator: \.isNewline) {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("[") {
                inGames = value.lowercased() == "[gamesearch.directories]"
                continue
            }
            guard inGames, let eq = value.firstIndex(of: "="),
                  value[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "path" else { continue }
            let path = value[value.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard path.hasPrefix("/"), !path.contains("*") else { continue }
            let archive = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(archiveName)
            if isArchive(archive) { return archive }
        }
        return nil
    }

    /// Keep a user's other Raze games intact. The launch arguments identify a Duke
    /// profile even if the user renamed it or disconnected the external disk.
    static func matches(_ game: Game) -> Bool {
        let args = splitArguments(game.arguments)
        return zip(args, args.dropFirst()).contains { flag, path in
            ["-gamegrp", "-iwad"].contains(flag.lowercased()) &&
                (path as NSString).lastPathComponent.caseInsensitiveCompare(archiveName) == .orderedSame
        }
    }

    static func configure(_ game: inout Game, data: URL) {
        game.name = title
        game.arguments = LaunchOptions.join(["-gamegrp", data.path])
        // The macOS Raze distribution links MoltenVK into the executable.
        game.captureMode = true
    }
}
