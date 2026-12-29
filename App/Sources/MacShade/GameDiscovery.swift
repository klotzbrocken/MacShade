import SwiftUI

/// An app that looks like a game and is not in the list yet.
struct GameCandidate: Identifiable, Hashable {
    var id: String { dukeData.map { path + "\0" + $0.path } ?? path }
    var name: String
    var path: String
    var info: GameInfo
    var dukeData: URL?
    enum Route: CaseIterable {
        case direct, screenFilter, unknown
        var title: String {
            switch self {
            case .direct: return L("Direct launch available")
            case .screenFilter: return L("Try the screen filter")
            case .unknown: return L("Compatibility unknown")
            }
        }
    }

    var route: Route {
        if dukeData != nil || PortAdvice.incompatible(name) != nil || info.api == .staticVulkan { return .screenFilter }
        guard info.archs.contains("arm64") else { return info.archs.contains("x86_64") ? .screenFilter : .unknown }
        return info.api == .unknown ? .unknown : .direct
    }

    var explanation: String {
        if dukeData != nil { return L("Use the screen filter for this game") }
        if let advice = PortAdvice.incompatible(name) { return advice }
        if info.api == .staticVulkan { return info.api.label }
        if info.archs == "?" { return L("Cannot read the program (a launcher script?) – ReShade cannot be loaded.") }
        if !info.archs.contains("arm64") { return L("No arm64 version – ReShade cannot be loaded.") }
        return info.api.label
    }
    static func == (a: GameCandidate, b: GameCandidate) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

enum GameDiscovery {
    struct Result {
        var candidates: [GameCandidate] = []
        var unreadable: [String] = []
    }

    /// Keep the previous selection across rescans, but never let a stale scan re-enable Add.
    struct Search {
        private(set) var generation = 0
        private(set) var scanning = true
        private(set) var result = Result()
        var chosen: Set<String> = []
        var canAdd: Bool { !scanning && !chosen.isEmpty }

        mutating func restart() {
            scanning = true
            generation += 1
        }

        mutating func finish(_ newResult: Result, generation completed: Int) {
            guard completed == generation else { return }
            let previous = Set(result.candidates.map(\.id))
            let additions = newResult.candidates.filter { $0.route == .direct && !previous.contains($0.id) }
            chosen.formIntersection(newResult.candidates.map(\.id))
            chosen.formUnion(additions.map(\.id))
            result = newResult
            scanning = false
        }
    }

    /// Names of engines and games that are known to work with (or are likely candidates for) MacShade.
    static let knownNames = ["quake", "doom", "unreal", "quetoo", "openarena", "xonotic", "tremulous", "sauerbraten", "cube", "duke", "eduke", "raze", "heretic", "hexen",
                             "wolfenstein", "wolf3d", "ecwolf", "etlegacy", "darkplaces", "xash", "supertux", "luanti", "minetest", "openttd", "freeciv", "0 a.d", "warzone", "ioquake", "yamagi", "ut2004", "urbanterror"]

    static func defaultFolders() -> [URL] {
        let fm = FileManager.default
        var folders = [URL(fileURLWithPath: "/Applications")]
        let personal = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        if fm.fileExists(atPath: personal.path) { folders.append(personal) }
        for volume in (try? fm.contentsOfDirectory(atPath: "/Volumes")) ?? [] {   // external drives, e.g. "/Volumes/Daten/Games"
            let games = URL(fileURLWithPath: "/Volumes/\(volume)/Games")
            if fm.fileExists(atPath: games.path) { folders.append(games) }
        }
        folders += steamLibraries()
        return folders
    }

    /// Steam game folders (`<library>/steamapps/common`) from Steam's own list of libraries.
    static func steamLibraries() -> [URL] {
        let fm = FileManager.default
        let steam = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Steam")
        var roots = [steam.path]
        if let text = try? String(contentsOf: steam.appendingPathComponent("steamapps/libraryfolders.vdf"), encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) where line.contains("\"path\"") {   // "path"		"/Volumes/Games/SteamLibrary"
                let parts = line.split(separator: "\"").map(String.init)
                if let i = parts.firstIndex(of: "path"), parts.count > i + 2 { roots.append(parts[i + 2]) }
            }
        }
        return Set(roots).map { URL(fileURLWithPath: $0).appendingPathComponent("steamapps/common") }.filter { fm.fileExists(atPath: $0.path) }
    }

    /// A generic Raze profile can coexist with an explicitly chosen Duke profile.
    nonisolated static func scan(_ folders: [URL], existing games: [Game], razePreferences: URL = Duke3D.preferences) -> Result {
        let known = Set(games.map(\.sourcePath))
        let duke = Set(games.filter(Duke3D.matches).map(\.sourcePath))
        return scan(folders, excluding: known, existingDuke: duke, razePreferences: razePreferences)
    }

    /// Look for games up to two directories deep. Raze and its game files often
    /// live on different disks, so pair them only after scanning every root.
    nonisolated static func scan(_ folders: [URL], excluding known: Set<String>, existingDuke: Set<String>? = nil,
                                 razePreferences: URL? = nil) -> Result {
        let fm = FileManager.default
        var result = Result()
        var unreadable = Set<String>()
        var seen = Set<String>()
        var raze: [URL] = []
        var archives = Set<URL>()
        for folder in folders {
            if Task.isCancelled { break }
            guard fm.isReadableFile(atPath: folder.path),
                  let en = fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsPackageDescendants, .skipsHiddenFiles], errorHandler: { url, _ in
                      unreadable.insert(url.path)
                      return !Task.isCancelled
                  }) else { unreadable.insert(folder.path); continue }
            for case let entry as URL in en {
                if Task.isCancelled { break }
                // Foundation can expand /var or /tmp to /private/... during enumeration.
                // Use the enumerator's relative depth and compare canonical URL spellings.
                if en.level > 3 { en.skipDescendants(); continue }
                guard ["app", "grp"].contains(entry.pathExtension.lowercased()) else { continue }
                let url = entry.standardizedFileURL
                if url.pathExtension.lowercased() == "grp", Duke3D.isArchive(url) { archives.insert(url); continue }
                guard url.pathExtension.lowercased() == "app", seen.insert(url.path).inserted else { continue }
                if (existingDuke ?? known).contains(url.path) { continue }
                let plist = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
                if plist?["CFBundleIdentifier"] as? String == Duke3D.razeIdentifier, Duke3D.isRaze(url) {
                    raze.append(url)
                    continue
                }
                guard !known.contains(url.path) else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                let category = (plist?["LSApplicationCategoryType"] as? String)?.lowercased() ?? ""
                let lower = name.lowercased()
                guard category.contains("games") || knownNames.contains(where: { lower.contains($0) }) else { continue }
                result.candidates.append(GameCandidate(name: name, path: url.path, info: inspectGame(url.path)))
            }
        }
        if !raze.isEmpty && !Task.isCancelled {
            let configured = razePreferences.flatMap { Duke3D.configuredArchive(in: $0) }
            let data = configured ?? archives.min { $0.path < $1.path }
            for app in raze where data != nil || !known.contains(app.path) {
                let name = data == nil ? app.deletingPathExtension().lastPathComponent : Duke3D.title
                result.candidates.append(GameCandidate(name: name, path: app.path, info: inspectGame(app.path), dukeData: data))
            }
        }
        result.candidates.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        result.unreadable = unreadable.sorted()
        return result
    }
}

struct DiscoverView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    var onAdded: (UUID) -> Void
    @State private var search = GameDiscovery.Search()
    @State private var extraFolders: [URL] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Find games").font(.title2.bold()); Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            Text("Choose games from Applications, Steam and external drives. You can enable the screen filter later for each game.").font(.callout).foregroundStyle(.secondary)
            GroupBox {
                if search.scanning { ProgressView("Searching …").controlSize(.small).padding() }
                else if search.result.candidates.isEmpty { Text("No new games found. You can add a game with “+” or by dropping its .app here.").padding() }
                else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(GameCandidate.Route.allCases, id: \.self) { route in
                                let group = search.result.candidates.filter { $0.route == route }
                                if !group.isEmpty {
                                    Text(route.title).font(.headline).accessibilityAddTraits(.isHeader)
                                    ForEach(group) { candidate in row(candidate) }
                                }
                            }
                        }.padding(8)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !search.scanning && !search.result.unreadable.isEmpty {
                let paths = search.result.unreadable.joined(separator: "\n")
                Label(L("Could not search %@", paths), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).lineLimit(2).help(paths)
            }
            HStack {
                Button("Search another folder …") { pickFolder() }
                if !search.scanning && !search.result.unreadable.isEmpty {
                    Button("Search again") { search.restart() }
                }
                Spacer()
                Button("Add selected", action: addSelected)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!search.canAdd)
            }
        }
        .padding(20).frame(width: 640, height: 520)
        .task(id: search.generation) { await scan() }
    }

    private func row(_ c: GameCandidate) -> some View {
        HStack(alignment: .top) {
            Toggle(c.name, isOn: Binding(get: { search.chosen.contains(c.id) }, set: {
                if $0 { search.chosen.insert(c.id) } else { search.chosen.remove(c.id) }
            })).labelsHidden().accessibilityHint(c.explanation)
            Image(nsImage: gameIcon(c.path)).resizable().frame(width: 32, height: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.name).font(.headline)
                Text(c.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(c.path)
                if let data = c.dukeData {
                    Text(data.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(data.path)
                }
                Text(c.explanation).font(.caption).foregroundStyle(.secondary)
                if let b = PortAdvice.better(for: c.name) { Link(L("Better port: %@", b.name), destination: b.url).font(.caption) }
            }
            Spacer()
        }
    }

    private func addSelected() {
        guard search.canAdd else { return }
        var last: UUID?
        for c in search.result.candidates where search.chosen.contains(c.id) {
            last = store.add(appURL: URL(fileURLWithPath: c.path), dukeData: c.dukeData) ?? last
        }
        if let last { onAdded(last); dismiss() }
    }

    private func scan() async {
        let generation = search.generation, extra = extraFolders, games = store.games
        let task = Task.detached {
            GameDiscovery.scan(GameDiscovery.defaultFolders() + extra, existing: games)
        }
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        guard !Task.isCancelled else { return }
        search.finish(result, generation: generation)
    }

    private func pickFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.message = L("Choose a folder to search for games")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if !extraFolders.contains(url) { extraFolders.append(url) }
        search.restart()
    }
}
