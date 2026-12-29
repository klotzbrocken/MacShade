import Foundation
import XCTest
@testable import MacShade

final class DisplayOptionsTests: XCTestCase {
    func testUnrealLimitIsAnOptInSuggestionOnlyForTheMeasuredPath() {
        var game = Game(name: "Custom name", sourcePath: "/Test.app")
        let exe = "/Test.app/Contents/MacOS/Unreal"
        func suggests() -> Bool { game.suggestUnrealLimit(executable: exe, gpu: "Apple M5") }
        XCTAssertTrue(suggests())
        XCTAssertEqual(game.fpsLimit, 0)
        XCTAssertFalse(game.suggestUnrealLimit(executable: exe + "Tournament", gpu: "Apple M5"))
        XCTAssertFalse(game.suggestUnrealLimit(executable: exe, gpu: "Apple M5 Pro"))
        game.fpsLimit = 60
        XCTAssertFalse(suggests())
        game.fpsLimit = 0
        game.pipelineMetal = true
        XCTAssertFalse(suggests())
        game.pipelineMetal = false
        game.captureMode = true
        XCTAssertFalse(suggests())
    }

    private func option(_ title: String, game: String = "Quetoo", size: CGSize? = CGSize(width: 1470, height: 956)) throws -> LaunchSuggestion {
        let options = LaunchOptions.suggestions(for: Game(name: game, sourcePath: "/Test.app"), desktop: size)
        return try XCTUnwrap(options.first { $0.title == title })
    }

    func testQuetooFullscreenReplacesWindowSizeAndDuplicates() throws {
        let option = try option("Exclusive fullscreen")
        let args = "+set r_fullscreen 1 +set r_windowWidth 1280 +set r_windowHeight 720 +set r_fullscreen 0 +set r_swapInterval 1"
        let full = LaunchOptions.adding(option, to: args)
        XCTAssertEqual(full, "+set r_swapInterval 1 +set r_fullscreen 2 +set r_windowWidth 1470 +set r_windowHeight 956")
        XCTAssertEqual(LaunchOptions.adding(option, to: full), full)
        XCTAssertEqual(try self.option("Exclusive fullscreen", size: nil).arguments, "+set r_fullscreen 2")
    }

    func testQuetooLimitIsIndependentOfWindowAndVSync() throws {
        let previous = "+set r_fullscreen 2 +set cl_maxfps 60 +set r_swapInterval 0"
        let args = LaunchOptions.adding(try option("Disable in-game FPS limit"), to: previous)
        XCTAssertEqual(args, "+set r_fullscreen 2 +set r_swapInterval 0 +set cl_maxFps -1")
    }

    func testIoquake3FullscreenAlsoRestoresMouseGrab() throws {
        let full = try option("Fullscreen at desktop resolution", game: "ioquake3")
        let args = LaunchOptions.adding(full, to: "+set in_nograb 1 +set r_mode -1 +set r_fullscreen 0 +map q3dm17")
        XCTAssertEqual(args, "+map q3dm17 +set in_nograb 0 +set r_fullscreen 1 +set r_mode -2 +set r_modeFullscreen -2")
    }
}
