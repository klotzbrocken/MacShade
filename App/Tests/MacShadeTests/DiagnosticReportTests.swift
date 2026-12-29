import Foundation
import XCTest
@testable import MacShade

final class DiagnosticReportTests: XCTestCase {
    private let recipient = "support+macshade@example.org"

    private func report(_ name: String = "Sample", gameLog: String = "", reshadeLog: String = "",
                        filter: Bool = false, gpu: String? = "Apple M5 Pro") -> DiagnosticReport {
        var game = Game(name: name, sourcePath: "/Users/private/secret.app")
        game.arguments = "--password private"
        game.captureMode = filter
        var status = RenderStatus()
        for line in reshadeLog.split(whereSeparator: \.isNewline) { status.read(String(line)) }
        return DiagnosticReport(game: game, status: status, gameLog: gameLog, reshadeLog: reshadeLog,
                                outcome: "signal 6 (SIGABRT)", duration: 22.53, version: "0.6.1 (16)",
                                system: "27.4.0", gpu: gpu)
    }

    func testAeroflyReproductionPreservesOrderAndRelativeTimesWithoutRawLogs() throws {
        let report = report("Aerofly FS 4", gameLog: "User private on 192.0.2.1 (Received signal 6)", reshadeLog: """
        20:57:52:986 [520552] | INFO  | Initializing ReShade version '6.8.0.0' loaded from '/Volumes/private/Bridge' into '/Users/private/Game'
        20:57:53:173 [520552] | INFO  | Bridge: first presentDrawable: on AGXG17GFamilyCommandBuffer (app Vulkan: 0).
        20:58:15:513 [520552] | ERROR | Uncaught exception: mutex lock failed: Invalid argument (private)
        """)
        XCTAssertTrue(report.body.contains("Renderer unconfirmed"))
        XCTAssertTrue(report.body.contains("GPU Apple M5 Pro"))
        XCTAssertTrue(report.body.contains("signal 6 (SIGABRT)"))
        XCTAssertTrue(report.body.contains("""
        +0 ms ReShade loaded from mounted volume
        +187 ms Metal present call
        +22527 ms mutex lock failed: Invalid argument
        Game log - signal 6
        """))
        let data = try JSONEncoder().encode(report)
        let saved = String(decoding: data, as: UTF8.self)
        for string in ["Volumes", "Users", "private", "password", "192.0.2.1", "520552", "20:57", "AGXG"] {
            XCTAssertFalse(saved.contains(string))
        }
        let restored = try JSONDecoder().decode(DiagnosticReport.self, from: data)
        XCTAssertEqual(restored.subject, report.subject)
        XCTAssertEqual(restored.body, report.body)
    }

    func testMetalAndShaderEventsHaveBoundedOutputAcrossMidnight() {
        let logs = """
        23:59:59:925 Bridge: first presentDrawable:
        00:00:00:025 Bridge: Metal first readable drawable
        00:00:00:185 Bridge: Metal starting setup at frame 10
        00:00:00:250 MACSHADE_PATH=metal-sync
        00:00:00:300 MACSHADE_EFFECTS=active
        00:00:00:350 Bridge: Metal copy failed (private)
        """ + String(repeating: "\n00:00:00:400 failed to compile /Users/private/path/secret.fx", count: 100)
        let value = report(reshadeLog: logs)
        XCTAssertTrue(value.body.contains("+100 ms Metal first readable drawable"))
        XCTAssertTrue(value.body.contains("+260 ms Metal setup at frame 10"))
        XCTAssertTrue(value.body.contains("Renderer metal-sync"))
        XCTAssertTrue(value.body.contains("+475 ms Shader compilation failed"))
        XCTAssertFalse(value.body.contains("private"))
        XCTAssertFalse(value.body.contains("Metal copy failed"))
        XCTAssertNotNil(value.mailto(recipient: recipient, note: "Black screen on launch."))
    }

    func testReportFiltersUntrustedFieldsAndDistinguishesHelperFailure() {
        for name in ["file:///Users/private/game", "https://private.example", "private@example.org",
                     "Game\r\nBcc: private", "private --login", "Bear\u{202e}private", UUID().uuidString] {
            let value = report(name, gameLog: "private", reshadeLog: "MACSHADE_PATH=filter-failed\nScreen filter: capture failed: private",
                               filter: true, gpu: "Apple private@example.org")
            XCTAssertEqual(value.subject, "MacShade - Unnamed game")
            XCTAssertFalse(value.body.contains("private"))
            XCTAssertTrue(value.body.contains("Mode screen filter"))
            XCTAssertTrue(value.body.contains("Renderer filter-failed"))
            XCTAssertTrue(value.body.contains("Capture failed"))
        }
    }

    func testMailtoRoundTripsPreviewAndEscapesUserInputAsTwoFields() throws {
        let value = report("Spiel + 雪 & #2? 100%")
        let note = "Grüße + こんにちは\n#%&?bcc=other@example.org"
        let url = try XCTUnwrap(value.mailto(recipient: recipient, note: note))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "mailto")
        XCTAssertEqual(components.path, recipient)
        XCTAssertNil(components.fragment)
        XCTAssertFalse(url.absoluteString.contains("+"))
        XCTAssertEqual(components.queryItems, [
            URLQueryItem(name: "subject", value: "MacShade - Spiel + 雪 & #2? 100%"),
            URLQueryItem(name: "body", value: value.message(note: note).replacingOccurrences(of: "\n", with: "\r\n"))
        ])
        XCTAssertEqual(value.message(note: "  "), value.body)
        XCTAssertEqual(value.message(note: note), note + "\n\n" + value.body)
    }

    func testMailtoRejectsMultipleAddressesHeaderInjectionAndOversizedLinks() throws {
        let value = report()
        for address in ["", "a", "a@invalid", "a..b@example.org", "user@-host.org",
                        "x@example.org?cc=y@example.org", "x@example.org,y@example.org",
                        "x@example.org\n", "a%0Ab@example.org", "x@example.org\r\nbcc:y"] {
            XCTAssertFalse(DiagnosticReport.validRecipient(address))
            XCTAssertNil(value.mailto(recipient: address, note: ""))
        }
        let oversized = String(repeating: "雪", count: 500)
        XCTAssertNil(value.mailto(recipient: recipient, note: oversized))
        XCTAssertTrue(value.message(note: oversized).contains(oversized))
        let malformed = Data(#"{"subject":"Game\r\nBcc: private","body":"test"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(DiagnosticReport.self, from: malformed).mailto(recipient: recipient, note: ""))
    }
}
