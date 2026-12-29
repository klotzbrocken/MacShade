import Foundation
import XCTest
@testable import MacShade

final class Duke3DTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture(_ test: (URL, URL, URL, URL) throws -> Void) throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let app = root.appendingPathComponent("Applications/Raze.app")
        let exe = app.appendingPathComponent("Contents/MacOS/raze")
        let archive = root.appendingPathComponent("Games/Duke 3D/DUKE3D.GRP")
        let config = root.appendingPathComponent("raze.ini")
        try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "org.zdoom.raze", "CFBundleExecutable": "raze", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        // A GRP header and one 16-byte directory entry. No game assets needed.
        try (Data("KenSilverman".utf8) + Data([1]) + Data(repeating: 0, count: 19)).write(to: archive)
        try Paths.$temporarySupport.withValue(root.appendingPathComponent("Profile")) {
            try test(root, app, archive, config)
        }
    }

    func testGameAndEngineCanBeOnDifferentVolumesAndInEitherScanOrder() throws {
        try fixture { root, app, archive, _ in
            let games = root.appendingPathComponent("Games")
            let apps = root.appendingPathComponent("Applications")
            XCTAssertTrue(GameDiscovery.scan([games], excluding: []).candidates.isEmpty)
            for folders in [[games, apps], [apps, games, apps]] {
                let result = GameDiscovery.scan(folders, excluding: [])
                XCTAssertEqual(result.candidates.count, 1)
                let candidate = try XCTUnwrap(result.candidates.first)
                XCTAssertEqual(candidate.name, Duke3D.title)
                XCTAssertEqual(candidate.path, app.path)
                XCTAssertEqual(candidate.dukeData?.path, archive.path)
                XCTAssertEqual(candidate.route, .screenFilter)
            }
            XCTAssertTrue(GameDiscovery.scan([games, apps], excluding: [app.path]).candidates.isEmpty)
            try Data("KenSilverman".utf8).write(to: archive)
            XCTAssertEqual(GameDiscovery.scan([games, apps], excluding: []).candidates.map(\.name), ["Raze"])
        }
    }

    func testOnlyRazeGameDirectoriesAreUsedAndFilesAreValidated() throws {
        try fixture { root, app, archive, config in
            let directory = archive.deletingLastPathComponent()
            let text = """
            [GameSearch.Directories]
            Path=\(root.path)/Missing
            Path = \(directory.path)
            Path=$STEAM
            [FileSearch.Directories]
            Path=/some/addon
            """
            try Data(text.utf8).write(to: config)
            XCTAssertEqual(Duke3D.configuredArchive(in: config)?.path, archive.path)
            let result = GameDiscovery.scan([app.deletingLastPathComponent()], existing: [], razePreferences: config)
            XCTAssertEqual(result.candidates.first?.dukeData?.path, archive.path)
            try Data("[FileSearch.Directories]\nPath=\(directory.path)".utf8).write(to: config)
            XCTAssertNil(Duke3D.configuredArchive(in: config))
            try Data(repeating: 65, count: 32).write(to: archive)
            XCTAssertFalse(Duke3D.isArchive(archive))
        }
    }

    @MainActor func testDukeUsesScreenFilterAndPreservesAnExistingRazeGame() async throws {
        try fixture { root, app, archive, config in
            let store = Store()
            var other = Game(name: "Blood", sourcePath: app.path)
            other.arguments = "-gamegrp BLOOD.RFF"
            store.games = [other]
            let search = { GameDiscovery.scan([root], existing: store.games, razePreferences: config) }
            let candidate = try XCTUnwrap(search().candidates.first)
            let data = try XCTUnwrap(candidate.dukeData)
            let id = try XCTUnwrap(store.add(appURL: app, dukeData: data))
            XCTAssertNotEqual(id, other.id)
            let duke = try XCTUnwrap(store.games.first { $0.id == id })
            XCTAssertEqual(duke.sourcePath, app.path)
            XCTAssertEqual(duke.name, Duke3D.title)
            XCTAssertTrue(duke.captureMode)
            XCTAssertEqual(splitArguments(duke.arguments), ["-gamegrp", archive.path])
            let index = try XCTUnwrap(store.games.firstIndex { $0.id == id && $0.id != other.id })
            store.games[index].name = "Custom name"
            XCTAssertTrue(search().candidates.isEmpty)
            XCTAssertEqual(store.add(appURL: app, dukeData: archive), id)
            XCTAssertEqual(store.games.count, 2)
            XCTAssertEqual(store.games[0], other)
            XCTAssertEqual(store.games[index].name, "Custom name")
        }
    }

    func testDukeOrSharedEngineCannotOfferRazeForRemoval() throws {
        try fixture { _, app, archive, _ in
            let other = Game(name: "Other", sourcePath: app.path)
            var duke = Game(name: "Duke", sourcePath: app.path)
            Duke3D.configure(&duke, data: archive)
            for entry in [other, duke] {
                try fm.createDirectory(at: Paths.instance(for: entry), withIntermediateDirectories: true)
            }
            let games = [other, duke]
            for game in games {
                XCTAssertEqual(UninstallTarget.targets(game, among: games).map(\.kind), [.profile])
            }
            XCTAssertEqual(UninstallTarget.targets(duke).map(\.kind), [.profile])
            XCTAssertEqual(UninstallTarget.targets(other).map(\.kind), [.original, .profile])
        }
    }
}
