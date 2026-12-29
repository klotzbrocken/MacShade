import Foundation
import Metal

/// In the ioquake3 "four" demo on the base M5, the single pass reduces GPU
/// time but repeatedly loses throughput at uncapped rates, even without the
/// profiler. Keep the four-pass path for this measured configuration only.
enum SharpProfile {
    static let deviceName = MTLCreateSystemDefaultDevice()?.name
    private static let bundled = Bundle.main.resourceURL.flatMap {
        try? Data(contentsOf: $0.appendingPathComponent("Presets/_all/Sharp-Only.ini"))
    }

    static func override(name: String, data: Data, for game: Game) -> Data? {
        guard name == "Sharp-Only.ini", game.pipeline, game.fpsLimit == 0, !game.captureMode,
              let exe = Bundle(url: URL(fileURLWithPath: game.sourcePath))?.executableURL,
              let bundled else { return nil }
        return fullVersion(data, template: bundled, executable: exe.lastPathComponent, gpu: deviceName)
    }

    static func fullVersion(_ data: Data, template: Data, executable: String, gpu: String?) -> Data? {
        guard executable.lowercased() == "ioquake3", gpu == "Apple M5", data == template,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let marker = "PreprocessorDefinitions=MACLOOK_MODE=1\n"
        guard text.contains(marker) else { return nil }
        return Data(text.replacingOccurrences(of: marker, with: "").utf8)
    }
}
