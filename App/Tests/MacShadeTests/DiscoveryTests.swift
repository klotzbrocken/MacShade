import AppKit
import XCTest
@testable import MacShade

final class DiscoveryTests: XCTestCase {
    private func candidate(_ name: String, _ api: GraphicsAPI, archs: String = "arm64") -> GameCandidate {
        GameCandidate(name: name, path: "/Games/\(name).app", info: GameInfo(executable: nil, archs: archs, api: api))
    }

    func testScanFinishesEvenWhenEmptyOrUnreadable() {
        var search = GameDiscovery.Search()
        search.finish(.init(), generation: 0)
        XCTAssertFalse(search.scanning)
        XCTAssertFalse(search.canAdd)

        search.restart()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        search.finish(GameDiscovery.scan([missing], excluding: []), generation: 1)
        XCTAssertFalse(search.scanning)
        XCTAssertFalse(search.canAdd)
        XCTAssertEqual(search.result.unreadable, [missing.path])
    }

    func testOnlyDirectCandidatesAreSelectedAutomatically() {
        let direct = candidate("Quake", .vulkan)
        let intel = candidate("Intel", .bridge, archs: "x86_64")
        let builtIn = candidate("Raze", .staticVulkan)
        let uncertain = candidate("Other", .unknown)
        let rejectedCopy = candidate("The Sims 4", .bridge)
        let all = [direct, intel, builtIn, uncertain, rejectedCopy]
        XCTAssertEqual(all.map(\.route), [.direct, .screenFilter, .screenFilter, .unknown, .screenFilter])

        var search = GameDiscovery.Search()
        search.finish(.init(candidates: all), generation: 0)
        XCTAssertEqual(search.result.candidates, all)
        XCTAssertEqual(search.chosen, [direct.id])
        XCTAssertTrue(search.canAdd)
        search.chosen = [intel.id]
        XCTAssertTrue(search.canAdd)
    }

    func testRescanRetainsChoicesAndIgnoresOutOfOrderResults() {
        let first = candidate("One", .bridge)
        let second = candidate("Two", .vulkan)
        let third = candidate("Three", .bridge)
        var search = GameDiscovery.Search()
        search.finish(.init(candidates: [first, second]), generation: 0)
        search.chosen.remove(first.id)
        search.restart()
        XCTAssertFalse(search.canAdd)
        search.restart()
        search.finish(.init(candidates: [first]), generation: 1)
        XCTAssertTrue(search.scanning)
        XCTAssertFalse(search.canAdd)
        search.finish(.init(candidates: [first, third]), generation: 2)
        XCTAssertEqual(search.chosen, [third.id])
        XCTAssertTrue(search.canAdd)
        search.finish(.init(), generation: 1)
        XCTAssertEqual(search.chosen, [third.id])
    }

    func testShortcutValidationRejectsCommandUnknownKeysAndConflicts() {
        XCTAssertEqual(KeyBinding.record(code: 53, modifiers: [], conflicts: []), .cancelled)
        XCTAssertEqual(KeyBinding.record(code: 31, modifiers: [.command], conflicts: []), .unsupported)
        XCTAssertEqual(KeyBinding.record(code: .max, modifiers: [], conflicts: []), .unsupported)
        XCTAssertEqual(KeyBinding.record(code: 115, modifiers: [], conflicts: [.home]), .conflict)
        XCTAssertEqual(KeyBinding.record(code: 115, modifiers: [.control, .shift], conflicts: [.home]),
                       .accepted(KeyBinding(vk: 0x24, ctrl: true, shift: true)))
    }
}
