import Darwin
import Foundation
import XCTest
@testable import MacShade

final class LauncherTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)
    private let shutdownLog = "----- Client Shutdown (Received signal 15) -----\n----- FS_Startup -----\n"

    private func game(stopped: Bool) -> TrackedLaunch {
        TrackedLaunch(process: Process(), target: .game(started: start), stopRequested: stopped)
    }

    private func assertFailure(_ phase: Phase, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed = phase else { return XCTFail("Expected failure, got \(phase)", file: file, line: line) }
    }

    func testIoquake3UsesNormalQuitOnlyAndCanRetryAfterCancellation() {
        for name in ["ioquake3", "ioQuake3", "ioquake3_arm64", "IOQUAKE3.x86_64", "ioquake3-aarch64"] {
            var launch = game(stopped: false)
            launch.process.executableURL = URL(fileURLWithPath: "/Fixtures/\(name)")
            var requests = 0
            for accepted in [true, false, true] {
                let result = launch.requestStop(quit: { requests += 1; return accepted },
                                                terminate: { XCTFail("Unexpected SIGTERM for \(name)") })
                XCTAssertEqual(result, accepted)
                XCTAssertEqual(launch.stopRequested, accepted)
                if !accepted {
                    assertFailure(launch.finalPhase(reason: .exit, status: 1, log: shutdownLog, now: start))
                }
            }
            XCTAssertEqual(requests, 3)
        }
    }

    func testOrdinaryProcessesAndFilterHelperKeepExistingStopPath() {
        for name in ["ioquake3-server", "myioquake3", "ioquake3_arm64_old", "Quake3e", "UT2004", "ioquake3"] {
            let helper = name == "ioquake3"
            var launch = helper ? TrackedLaunch(process: Process(), target: .screenFilter(gamePID: 123))
                                : game(stopped: false)
            launch.process.executableURL = URL(fileURLWithPath: "/Fixtures/ioquake3.app/Contents/MacOS/\(name)")
            var signals = 0
            for _ in 0..<2 {
                let result = launch.requestStop(quit: { XCTFail("Unexpected application quit for \(name)"); return false },
                                                terminate: { signals += 1 })
                XCTAssertTrue(result)
            }
            XCTAssertTrue(launch.stopRequested)
            XCTAssertEqual(signals, 1)
        }
    }

    func testInvalidPIDCannotRequestAnApplicationQuit() {
        XCTAssertFalse(GameStop.quit(pid: 0))
        XCTAssertFalse(GameStop.quit(pid: -1))
    }

    func testStopIsNormalDuringStartupAndAfterwards() {
        let launch = game(stopped: true)
        for elapsed in [1.0, 15.0] {
            let now = start.addingTimeInterval(elapsed)
            XCTAssertEqual(launch.finalPhase(reason: .exit, status: 0, log: "", now: now), .idle)
            XCTAssertEqual(launch.finalPhase(reason: .exit, status: SIGTERM, log: "", now: now), .idle)
            XCTAssertEqual(launch.finalPhase(reason: .uncaughtSignal, status: SIGTERM, log: "", now: now), .idle)
            XCTAssertEqual(launch.finalPhase(reason: .exit, status: 1, log: shutdownLog, now: now), .idle)
        }
    }

    func testStopCannotHideRealFailuresOrDifferentSignals() {
        let launch = game(stopped: true)
        for elapsed in [1.0, 15.0] {
            let now = start.addingTimeInterval(elapsed)
            for log in ["", "Renderer failed", "Received signal 11", "Received signal 150"] {
                assertFailure(launch.finalPhase(reason: .exit, status: 1, log: log, now: now))
            }
            assertFailure(launch.finalPhase(reason: .exit, status: 2, log: shutdownLog, now: now))
            assertFailure(launch.finalPhase(reason: .uncaughtSignal, status: SIGSEGV, log: shutdownLog, now: now))
            assertFailure(launch.finalPhase(reason: .uncaughtSignal, status: SIGHUP, log: shutdownLog, now: now))
        }
    }

    func testUnexpectedEarlyExitAndUnrequestedTerminationRemainFailures() {
        let launch = game(stopped: false)
        let early = start.addingTimeInterval(9.9)
        let later = start.addingTimeInterval(10)
        assertFailure(launch.finalPhase(reason: .exit, status: 0, log: "", now: early))
        XCTAssertEqual(launch.finalPhase(reason: .exit, status: 0, log: "", now: later), .idle)
        for now in [early, later] {
            assertFailure(launch.finalPhase(reason: .exit, status: 1, log: shutdownLog, now: now))
            assertFailure(launch.finalPhase(reason: .exit, status: SIGTERM, log: "", now: now))
            assertFailure(launch.finalPhase(reason: .uncaughtSignal, status: SIGTERM, log: "", now: now))
        }
    }

    func testStopBelongsToOneProcessEvenWhenRelaunchingTheSameGame() {
        var first = game(stopped: false)
        first.stopRequested = true
        let next = TrackedLaunch(process: Process(), target: first.target)
        XCTAssertFalse(first.process === next.process)
        XCTAssertEqual(first.finalPhase(reason: .exit, status: 1, log: shutdownLog, now: start), .idle)
        assertFailure(next.finalPhase(reason: .exit, status: 1, log: shutdownLog, now: start))
    }

    func testFilterPreservesPermissionAndCaptureErrorsAndReportsCrashes() {
        var helper = TrackedLaunch(process: Process(), target: .screenFilter(gamePID: 123))
        XCTAssertEqual(helper.finalPhase(reason: .exit, status: 0, log: ""), .idle)
        assertFailure(helper.finalPhase(reason: .uncaughtSignal, status: SIGTERM, log: ""))
        helper.stopRequested = true
        XCTAssertEqual(helper.finalPhase(reason: .uncaughtSignal, status: SIGTERM, log: ""), .idle)
        XCTAssertEqual(helper.finalPhase(reason: .exit, status: SIGTERM, log: ""), .idle)
        assertFailure(helper.finalPhase(reason: .exit, status: 1, log: shutdownLog))
        XCTAssertEqual(helper.finalPhase(reason: .exit, status: 3, log: ""),
                       .failed(L("Screen filter mode needs permission: allow MacShade under System Settings > Privacy & Security > Screen & System Audio Recording, then start again.")))
        XCTAssertEqual(helper.finalPhase(reason: .exit, status: 4, log: ""),
                       .failed(L("Screen filter failed. The game continues without effects.")))
        XCTAssertEqual(helper.finalPhase(reason: .uncaughtSignal, status: SIGILL, log: ""),
                       .failed(L("Stopped by signal %d.", Int(SIGILL))))
    }
}
