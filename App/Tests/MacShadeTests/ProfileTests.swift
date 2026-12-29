import Foundation
import XCTest
@testable import MacShade

final class ProfileTests: XCTestCase {
    func testUncappedQuakeKeepsOriginalSharpSettingsOnlyOnMeasuredHardware() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Presets/_all/Sharp-Only.ini")
        let bundled = try Data(contentsOf: url)
        let original = try XCTUnwrap(SharpProfile.fullVersion(bundled, template: bundled, executable: "ioquake3", gpu: "Apple M5"))
        var ini = INI(String(decoding: bundled, as: UTF8.self))
        let full = INI(String(decoding: original, as: UTF8.self))
        XCTAssertEqual(ini.macLookMode, 1)
        XCTAssertEqual(full.macLookMode, 0)
        for key in ["SharpStrength", "BloomIntensity", "Vibrance", "VignetteAmount"] {
            XCTAssertEqual(ini.get("MacLook.fx", key), full.get("MacLook.fx", key))
        }
        let catalog = TechniqueCatalog(items: [.init(name: "MacLook", file: "MacLook.fx", passes: 4, full: 1, depth: false)])
        XCTAssertEqual(catalog.metrics(ini, ids: ["MacLook"])?.passes, 1)
        XCTAssertEqual(catalog.metrics(ini, ids: ["MacLook"], fullMacLook: true)?.passes, 4)
        XCTAssertNil(SharpProfile.fullVersion(bundled, template: bundled, executable: "vkquake", gpu: "Apple M5"))
        XCTAssertNil(SharpProfile.fullVersion(bundled, template: bundled, executable: "ioquake3", gpu: "Apple M5 Pro"))
        ini.set("MacLook.fx", "SharpStrength", "0.5")
        XCTAssertNil(SharpProfile.fullVersion(Data(ini.text.utf8), template: bundled, executable: "ioquake3", gpu: "Apple M5"))
    }

    // Include explicit shortcuts so decoding never needs the user's configured defaults.
    private func legacyGame() throws -> Game {
        let json = """
        {
            "id": "\(UUID().uuidString)", "name": "Sample", "sourcePath": "/Fixtures/Sample.app",
            "pipeline": false, "captureHalfResolution": true, "captureDynamic": true,
            "overlayKey": "ctrlShiftO",
            "screenshotKey": {"vk": 123, "ctrl": false, "shift": false, "alt": false},
            "effectsKey": {"vk": 35, "ctrl": false, "shift": false, "alt": false}
        }
        """
        return try JSONDecoder().decode(Game.self, from: Data(json.utf8))
    }

    @MainActor private func withProfile(_ test: (Game, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacShadeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Paths.$temporarySupport.withValue(root) {
            let game = try legacyGame()
            XCTAssertEqual(Paths.support, root)
            XCTAssertEqual(Paths.copies, root.appendingPathComponent("Games"))
            try test(game, root)
        }
    }

    func testLegacyCaptureOptionsPreserveEffectiveValuesAndBecomeIndependent() throws {
        var game = try legacyGame()
        XCTAssertEqual(game.overlayKey, KeyBinding(vk: 0x4F, ctrl: true, shift: true))
        XCTAssertFalse(game.pipelineFilter)
        XCTAssertEqual(game.captureSize, .half)
        XCTAssertFalse(game.captureDynamic)
        game.pipelineFilter = true
        game.captureSize = .dynamic
        XCTAssertTrue(game.captureDynamic)
        XCTAssertFalse(game.captureHalfResolution)
        let saved = try JSONDecoder().decode(Game.self, from: JSONEncoder().encode(game))
        XCTAssertTrue(saved.pipelineFilter)
        XCTAssertFalse(saved.pipeline)
        XCTAssertEqual(saved.captureSize, .dynamic)
        game.captureSize = .original
        XCTAssertFalse(game.captureDynamic || game.captureHalfResolution)
    }

    func testOrderedTechniquesAndInactiveShadersSurviveRoundTrip() {
        let mac = "MacLook@MacLook.fx", cas = "ContrastAdaptiveSharpen@CAS.fx", other = "Film@Film.fx"
        let input = "\u{feff}; keep\r\nTechniques=\(mac),\(cas)\r\nTechniqueSorting=\(cas),\(other),\(mac)\r\n[MacLook.fx]\r\nSharpStrength=0.25"
        var ini = INI(input)
        XCTAssertEqual(ini.text, input)
        XCTAssertEqual(ini.orderedTechniques(), [cas, mac])
        ini.setTechniques([mac])
        ini.setTechniques([mac, cas])
        XCTAssertEqual(ini.ids("Techniques"), [mac, cas])
        XCTAssertEqual(ini.ids("TechniqueSorting"), [mac, cas, other])
        XCTAssertEqual(INI(ini.text).orderedTechniques(), [mac, cas])
        XCTAssertTrue(ini.text.hasPrefix("\u{feff}; keep\r\n"))
        XCTAssertTrue(ini.text.hasSuffix("[MacLook.fx]\r\nSharpStrength=0.25"))
    }

    func testFallbackOrderAndPerShaderDefinitions() {
        var ini = INI("Techniques = A@A.fx, B@B.fx, A@A.fx\nPreprocessorDefinitions=V=3,MACLOOK_MODE=1\n")
        XCTAssertEqual(ini.orderedTechniques(fallback: ["B", "A"]), ["B@B.fx", "A@A.fx"])
        XCTAssertEqual(ini.macLookMode, 1)
        ini.set("MacLook.fx", "PreprocessorDefinitions", "MACLOOK_MODE=2")
        XCTAssertEqual(ini.macLookMode, 2)
        XCTAssertEqual(ini.get("", "PreprocessorDefinitions"), "V=3,MACLOOK_MODE=1")
    }

    func testEnableFullMacLookPreservesOtherSettingsAndKeepsMissingEffectsNeutral() {
        var sharp = INI("[MacLook.fx]\nPreprocessorDefinitions=FOO=8,MACLOOK_MODE=1,BAR=4\nSharpStrength=1.6\nVibrance=0.000")
        sharp.enableFullMacLook()
        XCTAssertEqual(sharp.macLookMode, 0)
        XCTAssertEqual(sharp.get("MacLook.fx", "PreprocessorDefinitions"), "FOO=8,BAR=4,MACLOOK_MODE=0")
        XCTAssertEqual(sharp.get("MacLook.fx", "SharpStrength"), "1.6")
        XCTAssertEqual(sharp.get("MacLook.fx", "Vibrance"), "0.000")
        XCTAssertEqual(sharp.get("MacLook.fx", "BloomIntensity"), "0.000000")
        XCTAssertEqual(sharp.get("MacLook.fx", "VignetteAmount"), "0.000000")
        var mix = INI("PreprocessorDefinitions=MACLOOK_MODE=2\n[CAS.fx]\nSharpening=1.0\n")
        mix.enableFullMacLook()
        XCTAssertEqual(mix.macLookMode, 0)
        XCTAssertEqual(mix.get("MacLook.fx", "SharpStrength"), "0.000000")
        XCTAssertEqual(mix.get("CAS.fx", "Sharpening"), "1.0")
        XCTAssertEqual(mix.get("", "PreprocessorDefinitions"), "MACLOOK_MODE=2")
        let saved = mix.text
        mix.enableFullMacLook()
        XCTAssertEqual(mix.text, saved)
    }

    @MainActor func testPrepareAndRestorePreserveUserLooksAndSettings() async throws {
        try withProfile { game, _ in
            let dir = try Launcher.prepareInstance(game)
            let config = dir.appendingPathComponent("ReShade.ini")
            var ini = try INI(reading: config)
            ini.set("OVERLAY", "ShowFPS", "0")
            ini.set("INPUT", "KeyOverlay", "120,1,0,0")
            try ini.write(to: config)
            let original = Presets.url(Presets.defaultName, for: game)
            let custom = Data("Techniques=Bloom@qUINT_bloom.fx\n[Bloom.fx]\nValue=0.4\n".utf8)
            try custom.write(to: original)
            let second = dir.appendingPathComponent("Sharp-Only.ini")
            try custom.write(to: second)
            try Launcher.prepareInstance(game, info: GameInfo(executable: nil, archs: "arm64", api: .bridge))
            let updated = try INI(reading: config)
            XCTAssertEqual(updated.get("OVERLAY", "ShowFPS"), "0")
            XCTAssertEqual(updated.get("INPUT", "KeyOverlay"), "120,1,0,0")
            XCTAssertEqual(updated.get("GENERAL", "PreprocessorDefinitions"), "RESHADE_DEPTH_INPUT_IS_REVERSED=0")
            XCTAssertEqual(try Data(contentsOf: original), custom)
            try Presets.restoreDefault(for: game)
            XCTAssertEqual(Presets.active(for: game), Presets.defaultName)
            XCTAssertEqual(try Data(contentsOf: original), Data(Presets.defaultText(game).utf8))
            XCTAssertEqual(try Data(contentsOf: second), custom)
            let backups = try FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("Backups"), includingPropertiesForKeys: nil)
            XCTAssertEqual(backups.count, 1)
            let backup = try XCTUnwrap(backups.first).appendingPathComponent(Presets.defaultName)
            XCTAssertEqual(try Data(contentsOf: backup), custom)
        }
    }

    @MainActor func testOnlyUneditedBundledLooksAreMigratedAndBackedUp() async throws {
        try withProfile { game, root in
            let dir = try Launcher.prepareInstance(game)
            let old = "Techniques=MacLook@MacLook.fx\n"
            for (file, mode) in [("Sharp-Only.ini", 1), ("Sample-Mix.ini", 2)] {
                let source = root.appendingPathComponent(file), target = dir.appendingPathComponent(file)
                let new = "PreprocessorDefinitions=MACLOOK_MODE=\(mode)\n" + old
                try Data(new.utf8).write(to: source)
                let edited = Data((old + "; custom\n").utf8)
                try edited.write(to: target)
                try Presets.seed(source, to: target)
                XCTAssertEqual(try Data(contentsOf: target), edited)
                try Data(old.utf8).write(to: target)
                try Presets.seed(source, to: target)
                try Presets.seed(source, to: target)
                XCTAssertEqual(try Data(contentsOf: target), Data(new.utf8))
                let backups = try FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("Backups"), includingPropertiesForKeys: nil)
                let copies = backups.compactMap { try? Data(contentsOf: $0.appendingPathComponent(file)) }
                XCTAssertEqual(copies, [Data(old.utf8)])
            }
        }
    }

    @MainActor func testEditingTemplateCreatesCopyAndUndoRestoresSelection() async throws {
        try withProfile { game, _ in
            try Launcher.prepareInstance(game)
            let name = Presets.defaultName, original = Presets.url(name, for: game)
            let before = try INI(reading: original)
            let edit = try Presets.edit(name, for: game, expected: before) { $0.setTechniques([]) }
            XCTAssertNotEqual(edit.target, name)
            XCTAssertEqual(Presets.active(for: game), edit.target)
            XCTAssertEqual(try INI(reading: original).text, before.text)
            XCTAssertTrue(try INI(reading: Presets.url(edit.target, for: game)).ids("Techniques").isEmpty)
            try edit.undo(for: game)
            XCTAssertEqual(Presets.active(for: game), name)
            XCTAssertFalse(Presets.list(for: game).contains(edit.target))
            XCTAssertThrowsError(try Presets.rename(name, to: "Changed", for: game))
        }
    }

    @MainActor func testOwnLookUndoAndStaleWriteProtection() async throws {
        try withProfile { game, _ in
            try Launcher.prepareInstance(game)
            let name = "Own.ini", before = INI(Presets.defaultText(game))
            let url = Presets.url(name, for: game)
            try Presets.create(Data(before.text.utf8), named: name, for: game)
            let edit = try Presets.edit(name, for: game, expected: before) { $0.setTechniques([]) }
            try edit.undo(for: game)
            XCTAssertEqual(try INI(reading: url).text, before.text)
            let next = try Presets.edit(name, for: game, expected: before) { $0.setTechniques([]) }
            let external = Data("Techniques=Film@Film.fx\n".utf8)
            try external.write(to: url)
            XCTAssertThrowsError(try next.undo(for: game))
            XCTAssertThrowsError(try Presets.edit(name, for: game, expected: before) { $0.setTechniques([]) })
            XCTAssertEqual(try Data(contentsOf: url), external)
        }
    }

    @MainActor func testOverlaySessionKeepsEditedCopyAndDiscardsUntouchedCopy() async throws {
        try withProfile { game, _ in
            try Launcher.prepareInstance(game)
            let untouched = try XCTUnwrap(Presets.Session.begin(game))
            XCTAssertEqual(Presets.active(for: game), untouched.working)
            try untouched.finish(game)
            XCTAssertEqual(Presets.active(for: game), untouched.source)
            XCTAssertFalse(Presets.list(for: game).contains(untouched.working))
            let edited = try XCTUnwrap(Presets.Session.begin(game))
            let data = Data("Techniques=MacLook@MacLook.fx\n".utf8)
            let working = Presets.url(edited.working, for: game)
            try data.write(to: working)
            try edited.finish(game)
            XCTAssertEqual(Presets.active(for: game), edited.working)
            XCTAssertEqual(try Data(contentsOf: working), data)
            XCTAssertEqual(try Data(contentsOf: Presets.url(edited.source, for: game)), edited.initial)
            XCTAssertNil(try Presets.Session.begin(game))
        }
    }

    @MainActor func testImportRejectsMissingEffectsAndInvalidContentWithoutActivating() async throws {
        try withProfile { game, root in
            try Launcher.prepareInstance(game)
            let input = root.appendingPathComponent("Incoming.ini")
            let catalog = TechniqueCatalog(items: [])
            for text in ["[GENERAL]\nPresetPath=invalid\n", "Techniques=Missing@Missing.fx\n"] {
                try Data(text.utf8).write(to: input)
                XCTAssertThrowsError(try Presets.importPreset(input, for: game, catalog: catalog))
                XCTAssertFalse(Presets.list(for: game).contains(input.lastPathComponent))
                XCTAssertEqual(Presets.active(for: game), Presets.defaultName)
            }
        }
    }

    @MainActor func testImportPreservesExistingDefaultAndActivatesUniqueLook() async throws {
        try withProfile { game, root in
            try Launcher.prepareInstance(game)
            let original = Presets.url(Presets.defaultName, for: game)
            let source = root.appendingPathComponent(Presets.defaultName)
            let data = Data("Techniques=MacLook@MacLook.fx\n[MacLook.fx]\nVibrance=0.1\n".utf8)
            try data.write(to: source)
            let catalog = TechniqueCatalog(items: [.init(name: "MacLook", file: "MacLook.fx")])
            let name = try Presets.importPreset(source, for: game, catalog: catalog)
            XCTAssertNotEqual(name, Presets.defaultName)
            XCTAssertEqual(Presets.active(for: game), name)
            XCTAssertEqual(try Data(contentsOf: Presets.url(name, for: game)), data)
            XCTAssertEqual(try Data(contentsOf: original), Data(Presets.defaultText(game).utf8))
            try Presets.rename(name, to: "Custom", for: game)
            XCTAssertEqual(Presets.active(for: game), "Custom.ini")
            XCTAssertThrowsError(try Presets.rename("Custom.ini", to: "ReShade", for: game))
        }
    }

    func testRendererMarkersOverrideLegacyMessagesAndExposeErrors() {
        var status = RenderStatus()
        status.read("Initializing ReShade version")
        status.read("Bridge: pipelined processing of 1200x900 frames")
        status.read("Screen filter: pipelined processing of 1200x900 frames")
        status.read("Bridge: processing 1200x900 frames")
        XCTAssertEqual(status.path, .filterPipeline)
        XCTAssertTrue(status.initialized)
        status.read("MACSHADE_PATH=metal4-sync (1920x1080)")
        status.read("Screen filter: processing 1200x900 frames")
        XCTAssertEqual(status.path, .metal4)
        status.read("MACSHADE_PATH=filter-failed")
        XCTAssertEqual(status.path, .filterFailed)
        status.read("Screen filter: hotkey 2 (key code 119) could not be registered (status -1)")
        XCTAssertEqual(status.failedShortcuts, [2])
        status.read("Preset 'A' uses unknown technique 'Missing'.")
        XCTAssertTrue(status.shaderError)
    }

    @MainActor func testLogTailHandlesPartialLinesRotationAndLargeFiles() async throws {
        try withProfile { _, root in
            let log = root.appendingPathComponent("ReShade.log")
            var tail = LogTail()
            let first = "Initializing ReShade\nMACSHADE_PATH=filter-pipe"
            try Data(first.utf8).write(to: log)
            XCTAssertEqual(tail.refresh(log, parse: true), first)
            XCTAssertTrue(tail.status.initialized)
            XCTAssertNil(tail.status.path)
            XCTAssertNil(tail.refresh(log, parse: true))
            let file = try FileHandle(forWritingTo: log)
            try file.seekToEnd()
            let rest = "line\n" + String(repeating: "123456789\n", count: 8_000)
            try file.write(contentsOf: Data(rest.utf8))
            try file.close()
            XCTAssertEqual(tail.refresh(log, parse: true), String(rest.suffix(24_000)))
            XCTAssertEqual(tail.offset, UInt64(first.utf8.count + rest.utf8.count))
            XCTAssertEqual(tail.status.path, .filterPipeline)
            try Data("MACSHADE_PATH=gl-sync\n".utf8).write(to: log)
            _ = tail.refresh(log, parse: true)
            XCTAssertFalse(tail.status.initialized)
            XCTAssertEqual(tail.status.path, .gl)
            try Data("MACSHADE_PATH=metal-pipeline\n".utf8).write(to: log, options: .atomic)
            _ = tail.refresh(log, parse: true)
            XCTAssertEqual(tail.status.path, .metalPipeline)
        }
    }
}
