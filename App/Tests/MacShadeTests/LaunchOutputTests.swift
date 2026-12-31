import Foundation
import XCTest
@testable import MacShade

final class LaunchOutputTests: XCTestCase {
    func testMetalPresentWithoutProcessingSuggestsFilterOnlyAfterDirectFailure() {
        let failed = Phase.failed("Stopped by signal 6.")
        for line in ["Bridge: first presentDrawable: on AGXG17GFamilyCommandBuffer (app Vulkan: 0).",
                     "Bridge: first drawable present (Metal 4 / display link): on CAMetalDrawable."] {
            var status = RenderStatus()
            status.read("Initializing ReShade")
            XCTAssertFalse(status.shouldSuggestScreenFilter(phase: failed, captureMode: false))
            status.read(line)
            XCTAssertTrue(status.metalPresented)
            XCTAssertNil(status.path)
            XCTAssertTrue(status.shouldSuggestScreenFilter(phase: failed, captureMode: false))
            XCTAssertFalse(status.shouldSuggestScreenFilter(phase: failed, captureMode: true))
            for phase in [Phase.idle, .preparing("Starting"), .running] {
                XCTAssertFalse(status.shouldSuggestScreenFilter(phase: phase, captureMode: false))
            }
            status.read("MACSHADE_PATH=metal4-sync")
            XCTAssertFalse(status.shouldSuggestScreenFilter(phase: failed, captureMode: false))
        }
    }

    func testMetal4PresentSurvivesFinalLiveStatusReadWithoutClaimingProcessing() throws {
        let stream = try LiveStatusStream()
        let writer = stream.pipe.fileHandleForWriting
        try writer.write(contentsOf: Data("MACSHADE_STATUS Bridge: first drawable present\n".utf8))
        try writer.close()
        let status = stream.snapshot(final: true)
        XCTAssertTrue(status.metalPresented)
        XCTAssertNil(status.path)
        XCTAssertNil(status.effects)
    }

    func testLoggingIsOptInForLegacyProfilesAndPersistsPerGame() throws {
        let data = Data(#"{"id":"626bc074-a295-47ef-a21c-ec69d3964229","name":"Game","sourcePath":"/G.app"}"#.utf8)
        var profile = try JSONDecoder().decode(Game.self, from: data)
        XCTAssertFalse(profile.diagnosticLogging)
        profile.diagnosticLogging = true
        XCTAssertTrue(try JSONDecoder().decode(Game.self, from: JSONEncoder().encode(profile)).diagnosticLogging)
        XCTAssertFalse(Game(name: "Other", sourcePath: "/Other.app").diagnosticLogging)
    }

    func testOffPreservesLiveStatusWithoutCollectingOrRotatingLogs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Paths.$temporarySupport.withValue(dir) {
            let game = Game(name: "Example", sourcePath: "/Example.app")
            let old = dir.appendingPathComponent("ReShade.log")
            try Data("previous".utf8).write(to: old)
            let p = Process()
            p.environment = ["MACSHADE_LOGGING": "1", "MACSHADE_LOG_STDERR": "1"]
            guard case .live(let stream) = try LaunchOutput.configure(p, game: game, instance: dir) else {
                return XCTFail("Unrequested log files")
            }
            XCTAssertEqual(p.environment?["MACSHADE_LOGGING"], "0")
            XCTAssertNil(p.environment?["MACSHADE_LOG_STDERR"])
            let writer = stream.pipe.fileHandleForWriting
            for line in ["MACSHADE_PATH=filter-failed\n", String(repeating: "private", count: 40_000),
                         "\nMACSHADE_STATUS Bridge: first presentDrawable:\nMACSHADE_STA",
                         "TUS MACSHADE_PATH=metal-sync\nMACSHADE_STATUS MACSHADE_EFFECTS=active\n"] {
                try writer.write(contentsOf: Data(line.utf8))
            }
            try writer.close()
            let status = stream.snapshot(final: true)
            XCTAssertTrue(status.metalPresented)
            XCTAssertEqual(status.path, .metal)
            XCTAssertEqual(status.effects, .active)
            XCTAssertFalse(status.shaderError)
            XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "previous")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["ReShade.log"])
        }
    }

    func testOnReportsSurviveRestartAndAreScopedToOneProfile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Paths.$temporarySupport.withValue(dir) {
            var game = Game(name: "Example", sourcePath: "/Game.app")
            game.diagnosticLogging = true
            let p = Process()
            try Data("previous".utf8).write(to: dir.appendingPathComponent("ReShade.log"))
            guard case .files(let log) = try LaunchOutput.configure(p, game: game, instance: dir) else { return XCTFail() }
            XCTAssertEqual(p.environment?["MACSHADE_LOGGING"], "1")
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("ReShade.previous.log")), Data("previous".utf8))
            let report = DiagnosticReport(game: game, status: .init(), gameLog: "private", reshadeLog: "", outcome: "exit 0", duration: 2)
            try RecordedLaunch(date: Date(), report: report).save(for: game.id)
            XCTAssertEqual(RecordedLaunch.load(for: game.id)?.report.body, report.body)
            XCTAssertNil(RecordedLaunch.load(for: UUID()))
            for file in [log, RecordedLaunch.file(game.id)] {
                XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
            }
        }
    }
}
