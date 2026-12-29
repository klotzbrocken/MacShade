import Foundation
import CryptoKit

/// The packaged FX manifest is authoritative for unchanged sources. User collections
/// without metadata still get a best-effort list, but no invented pass or depth counts.
struct TechniqueCatalog {
    struct Item: Identifiable, Hashable, Decodable {
        let name: String, file: String
        var passes: Int?, full: Int?, depth: Bool?, sha256: String?
        var id: String { name + "@" + file }
    }
    let items: [Item]
    var unreadable: [String] = []

    func find(_ id: String) -> Item? { items.first { $0.id == id || $0.name == id } }
    func contains(_ id: String) -> Bool { find(id) != nil }

    func metrics(_ preset: INI, ids: [String], fullMacLook: Bool = false) -> (full: Int, passes: Int, depth: Bool)? {
        var full = 0, passes = 0, depth = false
        for id in ids {
            guard let item = find(id), let f = item.full, let p = item.passes, let d = item.depth else { return nil }
            full += f
            passes += item.file == "MacLook.fx" && preset.macLookMode == 1 && !fullMacLook ? 1 : p
            depth = depth || d
        }
        return (full, passes, depth)
    }

    static func scan(_ shaderDirs: [URL], manifest: URL? = Bundle.main.url(forResource: "Techniques", withExtension: "json")) -> Self {
        let data = manifest.flatMap { try? Data(contentsOf: $0) }
        let compiled = data.flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
        let byHash = Dictionary(grouping: compiled, by: { $0.sha256 ?? "" })
        let pattern = try! NSRegularExpression(pattern: #"^\s*technique\s+([A-Za-z_][A-Za-z0-9_]*)"#, options: [.anchorsMatchLines])
        var seen = Set<String>(), items: [Item] = [], errors: [String] = []
        for dir in shaderDirs {
            guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in en where url.pathExtension.lowercased() == "fx" {
                let file = url.lastPathComponent
                guard let bytes = try? Data(contentsOf: url) else { errors.append(file); continue }
                let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                var matches = (byHash[digest] ?? []).filter { $0.file == file }
                if matches.isEmpty {
                    let source = String(decoding: bytes, as: UTF8.self)
                    let ns = source as NSString
                    matches = pattern.matches(in: source, range: NSRange(location: 0, length: ns.length)).map {
                        Item(name: ns.substring(with: $0.range(at: 1)), file: file)
                    }
                }
                if matches.isEmpty { errors.append(file) }
                for item in matches where seen.insert(item.id).inserted { items.append(item) }
            }
        }
        return Self(items: items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, unreadable: errors.sorted())
    }
}

extension Notification.Name {
    static let effectsChanged = Notification.Name("MacShade.EffectsChanged")
}

actor CatalogCache {
    static let shared = CatalogCache()
    private var cache: TechniqueCatalog?
    private var revision = [URL: Date]()

    func current() -> TechniqueCatalog {
        let dirs = Paths.collectionDirs().map { $0.appendingPathComponent("Shaders") }
        var stamps: [URL: Date] = [:]
        for dir in dirs {
            let keys: [URLResourceKey] = [.contentModificationDateKey]
            guard let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys) else { continue }
            for case let file as URL in files where file.pathExtension.lowercased() == "fx" {
                stamps[file] = (try? file.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            }
        }
        if revision == stamps, let cache { return cache }
        let result = TechniqueCatalog.scan(dirs)
        revision = stamps
        cache = result
        return result
    }
}
