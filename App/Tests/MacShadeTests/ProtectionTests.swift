import Foundation
import CryptoKit
import XCTest
@testable import MacShade

final class ProtectionTests: XCTestCase {
    @MainActor private func withLibrary(_ test: (URL, FileManager) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try Paths.$temporarySupport.withValue(root) { try test(root, fm) }
    }

    @MainActor func testUninstallNeverTargetsSharedDataOrFollowsLaunchPaths() async throws {
        try withLibrary { root, fm in
            let shared = root.appendingPathComponent("Shared game data")
            let link = root.appendingPathComponent("alias")
            let original = root.appendingPathComponent("Test.app")
            var game = Game(name: "Test", sourcePath: original.path)
            game.arguments = "+set fs_basepath \"\(shared.path)\" \(link.path) \(root.path)"
            let other = Game(name: "Other", sourcePath: root.appendingPathComponent("Other.app").path)
            for url in [shared, original, Paths.instance(for: game), Paths.instance(for: other), Paths.copy(for: game), Paths.banners] {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            }
            try fm.createSymbolicLink(at: link, withDestinationURL: shared)
            try Data().write(to: Paths.banner(for: game))
            let targets = UninstallTarget.targets(game)
            XCTAssertEqual(targets.map(\.kind), [.original, .copy, .profile, .banner])
            XCTAssertEqual(targets.map { $0.url.path }, [original, Paths.copy(for: game), Paths.instance(for: game), Paths.banner(for: game)].map(\.path))
            game.sourcePath = shared.path
            XCTAssertFalse(UninstallTarget.targets(game).contains { $0.kind == .original })
        }
    }

    @MainActor func testRemovedGameCanRecoverProfileAndSettings() async throws {
        try withLibrary { root, _ in
            let store = Store()
            let source = root.appendingPathComponent("Test.app")
            let id = try XCTUnwrap(store.add(appURL: source))
            store.games[0].fpsLimit = 144
            try Launcher.prepareInstance(store.games[0])
            store.remove(id)
            XCTAssertTrue(store.games.isEmpty)
            let saved = try XCTUnwrap(Store().previousProfile(for: source))
            XCTAssertEqual(saved.fpsLimit, 144)
            XCTAssertEqual(saved.id, id)
        }
    }

    @MainActor func testRefreshPreservesCustomShadersAndSymlinkTargets() async throws {
        try withLibrary { root, fm in
            let from = root.appendingPathComponent("Bundled"), to = root.appendingPathComponent("User")
            for base in [from, to] {
                try fm.createDirectory(at: base.appendingPathComponent("Shaders"), withIntermediateDirectories: true)
            }
            let privateFile = root.appendingPathComponent("Other.fx")
            try Data("other".utf8).write(to: privateFile)
            let own = to.appendingPathComponent("Shaders/MacLook.fx")
            try Data("edited".utf8).write(to: own)
            try fm.createSymbolicLink(at: to.appendingPathComponent("Shaders/Link.fx"), withDestinationURL: privateFile)
            for name in ["MacLook.fx", "Link.fx", "DepthRaw.fx"] {
                try Data("new".utf8).write(to: from.appendingPathComponent("Shaders/" + name))
            }
            try Paths.updateShaders(from: from, to: to)
            XCTAssertEqual(try Data(contentsOf: own), Data("edited".utf8))
            XCTAssertEqual(try Data(contentsOf: privateFile), Data("other".utf8))
            XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent("Shaders/DepthRaw.fx")), Data("new".utf8))
        }
    }

    func testRuntimeReportsActualEffectsIndependentlyOfGraphicsPath() {
        var status = RenderStatus()
        status.read("MACSHADE_PATH=filter-pipeline")
        XCTAssertNil(status.effects)
        status.read("MACSHADE_EFFECTS=error")
        XCTAssertTrue(status.shaderError)
        status.read("MACSHADE_EFFECTS=loading")
        status.read("MACSHADE_EFFECTS=active")
        XCTAssertFalse(status.shaderError)
        XCTAssertEqual(status.effects, .active)
        status.read("MACSHADE_EFFECTS=off")
        XCTAssertEqual(status.effects, .off)
        XCTAssertEqual(status.path, .filterPipeline)
    }

    func testFXManifestAndFallbackForUserEdits() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let manifest = root.appendingPathComponent("Techniques.json")
        let path = root.appendingPathComponent("MacLook.fx")
        let bytes = Data("technique Inactive {}".utf8)
        try bytes.write(to: path)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try Data("""
        [{"name":"MacLook","file":"MacLook.fx","passes":4,"full":1,"depth":false,"sha256":"\(hash)"}]
        """.utf8).write(to: manifest)
        let catalog = TechniqueCatalog.scan([root], manifest: manifest)
        XCTAssertEqual(catalog.items.map(\.id), ["MacLook@MacLook.fx"])
        let ini = INI("[MacLook.fx]\nPreprocessorDefinitions=MACLOOK_MODE=1")
        XCTAssertEqual(catalog.metrics(ini, ids: ["MacLook"])?.passes, 1)
        XCTAssertEqual(catalog.metrics(INI(), ids: ["MacLook"])?.passes, 4)
        try (Data([255, 10]) + Data("technique MyEffect {}".utf8)).write(to: path)
        let custom = TechniqueCatalog.scan([root], manifest: manifest)
        XCTAssertEqual(custom.items.map(\.id), ["MyEffect@MacLook.fx"])
        XCTAssertNil(custom.metrics(ini, ids: ["MyEffect"]))
    }
}
