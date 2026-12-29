import Foundation
import XCTest
@testable import MacShade

final class GameArgumentsTests: XCTestCase {
    func testVkQuakeExistingProfilesGetDesktopFullscreenAtLaunch() {
        var g = Game(name: "Quake", sourcePath: "/Applications/vkQuake.app")
        g.arguments = "-fullscreen"
        XCTAssertEqual(GameArguments.resolve(g), ["-current", "-fullscreen", "-ApplePersistenceIgnoreState", "YES"])
        XCTAssertEqual(GameArguments.resolve(g, suppressRestore: false), ["-current", "-fullscreen"])
        XCTAssertEqual(g.arguments, "-fullscreen")
        g.arguments = "-current -fullscreen -window +map start"
        XCTAssertEqual(GameArguments.resolve(g), ["-window", "-ApplePersistenceIgnoreState", "YES", "+map", "start"])
        g.arguments = "-window -fullscreen -width 1920 -height 1080"
        XCTAssertEqual(GameArguments.resolve(g, suppressRestore: false), ["-fullscreen", "-width", "1920", "-height", "1080"])
        XCTAssertEqual(GameArguments.resolve(g, executable: "Other", suppressRestore: false), splitArguments(g.arguments))
    }

    func testWindowAndDesktopAreMutuallyExclusiveAndIdempotent() throws {
        let options = LaunchOptions.suggestions(for: Game(name: "Rebranded", sourcePath: "/Applications/vkQuake.app"), desktop: nil)
        let full = try XCTUnwrap(options.first { $0.display == .fullscreen })
        let window = try XCTUnwrap(options.first { $0.display == .window })
        let keep = "-basedir \"/Game Data/Quake\" -nosound"
        let old = keep + " -window -width 1920 -height 1080 -windowed -width 1280 -refreshrate 100"
        let value = LaunchOptions.adding(full, to: old)
        XCTAssertEqual(value, keep + " -current -fullscreen")
        XCTAssertEqual(LaunchOptions.displayMode(options, arguments: value), .fullscreen)
        XCTAssertEqual(LaunchOptions.adding(full, to: value), value)
        let small = LaunchOptions.adding(window, to: value)
        XCTAssertEqual(small, keep + " -window")
        XCTAssertEqual(LaunchOptions.displayMode(options, arguments: small), .window)
        XCTAssertEqual(LaunchOptions.resetDisplay(small), keep)
        XCTAssertEqual(LaunchOptions.displayMode(options, arguments: keep), .automatic)
    }

    func testIOQuake3StartsWithSiblingDataFromOriginalEvenAfterRename() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("Quake 3 Arena")
        try fm.createDirectory(at: root.appendingPathComponent("baseq3"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root.deletingLastPathComponent()) }
        var g = Game(name: "Arena", sourcePath: root.appendingPathComponent("Renamed.app").path)
        g.arguments = "+map q3dm17"
        let command = { (game: Game) in GameArguments.resolve(game, executable: "ioquake3_arm64", copied: true) }
        let base = ["-ApplePersistenceIgnoreState", "YES"]
        XCTAssertEqual(command(g), base + ["+map", "q3dm17"])
        try Data([1]).write(to: root.appendingPathComponent("baseq3/pak0.pk3"))
        XCTAssertEqual(command(g), base + ["+set", "fs_basepath", root.path, "+map", "q3dm17"])
        XCTAssertEqual(GameArguments.resolve(g, executable: "ioquake3"), base + ["+map", "q3dm17"])
        XCTAssertEqual(GameArguments.resolve(g, executable: "Other", copied: true), base + ["+map", "q3dm17"])
        g.arguments = "+set FS_BasePath \"/Custom Path\" +map q3dm17"
        XCTAssertEqual(command(g), base + splitArguments(g.arguments))
        g.arguments = ""
        g.suppressRestoreDialog = false
        XCTAssertEqual(command(g), ["+set", "fs_basepath", root.path])
    }

    func testArgumentsWithSpacesAndQuotesAreUnchangedAfterSelectingOptions() {
        let tokens = ["-gamegrp", "/Volumes/Maik's \"Disk\"/DUKE3D.GRP", "", "a\tb", "c\\d"]
        XCTAssertEqual(splitArguments(LaunchOptions.join(tokens)), tokens)
    }

    func testDisplayModeMirrorsEditedQuetooAndQ3Commands() {
        let q = LaunchOptions.suggestions(for: Game(name: "Quetoo", sourcePath: "/Quetoo.app"), desktop: nil)
        XCTAssertEqual(LaunchOptions.displayMode(q, arguments: "+set r_fullscreen 1"), .borderless)
        XCTAssertEqual(LaunchOptions.displayMode(q, arguments: "+set r_fullscreen 2"), .fullscreen)
        let q3 = LaunchOptions.suggestions(for: Game(name: "Q3", sourcePath: "/ioquake3.app"), desktop: nil)
        XCTAssertEqual(LaunchOptions.displayMode(q3, arguments: "+set r_fullscreen 1"), .fullscreen)
        XCTAssertEqual(LaunchOptions.resetDisplay("+set r_fullscreen 1 +seta R_FULLSCREEN 0 +map test"), "+map test")
    }
}
