import AppKit
import SwiftUI

/// A ReShade shortcut: Windows virtual-key code plus modifiers (ReShade.ini notation "vk,ctrl,shift,alt").
struct KeyBinding: Codable, Hashable {
    var vk: Int
    var ctrl = false, shift = false, alt = false

    var iniValue: String { "\(vk),\(ctrl ? 1 : 0),\(shift ? 1 : 0),\(alt ? 1 : 0)" }
    var label: String {
        (ctrl ? "Ctrl + " : "") + (shift ? "Shift + " : "") + (alt ? "Option + " : "") + (KeyNames.name(vk) ?? L("Key %d", vk))
    }

    static let home = KeyBinding(vk: 0x24)
    static let f12 = KeyBinding(vk: 0x7B)
    static let end = KeyBinding(vk: 0x23)

    enum Recording: Equatable {
        case cancelled, unsupported, conflict, accepted(KeyBinding)
    }

    static func record(code: UInt16, modifiers: NSEvent.ModifierFlags, conflicts: [KeyBinding]) -> Recording {
        if code == 53 { return .cancelled }
        guard !modifiers.contains(.command), let vk = KeyNames.macToVK[code] else { return .unsupported }
        let candidate = KeyBinding(vk: vk, ctrl: modifiers.contains(.control), shift: modifiers.contains(.shift), alt: modifiers.contains(.option))
        return conflicts.contains(candidate) ? .conflict : .accepted(candidate)
    }
}

enum KeyNames {
    /// macOS key code -> Windows virtual key (same table MacShade's input layer uses).
    static let macToVK: [UInt16: Int] = [
        0: 0x41, 1: 0x53, 2: 0x44, 3: 0x46, 4: 0x48, 5: 0x47, 6: 0x5A, 7: 0x58, 8: 0x43, 9: 0x56, 11: 0x42, 12: 0x51, 13: 0x57, 14: 0x45, 15: 0x52,
        16: 0x59, 17: 0x54, 18: 0x31, 19: 0x32, 20: 0x33, 21: 0x34, 22: 0x36, 23: 0x35, 24: 0xBB, 25: 0x39, 26: 0x37, 27: 0xBD, 28: 0x38, 29: 0x30, 30: 0xDD, 31: 0x4F,
        32: 0x55, 33: 0xDB, 34: 0x49, 35: 0x50, 36: 0x0D, 37: 0x4C, 38: 0x4A, 39: 0xDE, 40: 0x4B, 41: 0xBA, 42: 0xDC, 43: 0xBC, 44: 0xBF, 45: 0x4E, 46: 0x4D, 47: 0xBE,
        48: 0x09, 49: 0x20, 50: 0xC0, 51: 0x08, 53: 0x1B,
        65: 0x6E, 67: 0x6A, 69: 0x6B, 71: 0x90, 75: 0x6F, 76: 0x0D, 78: 0x6D,
        82: 0x60, 83: 0x61, 84: 0x62, 85: 0x63, 86: 0x64, 87: 0x65, 88: 0x66, 89: 0x67, 91: 0x68, 92: 0x69,
        96: 0x74, 97: 0x75, 98: 0x76, 99: 0x72, 100: 0x77, 101: 0x78, 103: 0x7A, 105: 0x2C, 107: 0x91, 109: 0x79, 111: 0x7B, 113: 0x13,
        114: 0x2D, 115: 0x24, 116: 0x21, 117: 0x2E, 118: 0x73, 119: 0x23, 120: 0x71, 121: 0x22, 122: 0x70, 123: 0x25, 124: 0x27, 125: 0x28, 126: 0x26,
    ]
    static let special: [Int: String] = [
        0x24: "Home (Fn + ←)", 0x23: "End (Fn + →)", 0x21: "PgUp", 0x22: "PgDn", 0x2D: "Ins", 0x2E: "Del", 0x08: "Backspace", 0x09: "Tab", 0x0D: "Return", 0x1B: "Esc", 0x20: "Space",
        0x25: "←", 0x26: "↑", 0x27: "→", 0x28: "↓", 0x2C: "F13", 0x91: "F14", 0x13: "F15",
        0xBB: "=", 0xBD: "-", 0xBC: ",", 0xBE: ".", 0xBA: ";", 0xBF: "/", 0xC0: "`", 0xDB: "[", 0xDD: "]", 0xDC: "\\", 0xDE: "'",
    ]
    static func name(_ vk: Int) -> String? {
        if let s = special[vk] { return s }
        if (0x41...0x5A).contains(vk) || (0x30...0x39).contains(vk) { return String(UnicodeScalar(UInt8(vk))) }
        if (0x70...0x7B).contains(vk) { return "F\(vk - 0x6F)" }
        if (0x60...0x69).contains(vk) { return "Num \(vk - 0x60)" }
        return nil
    }
}

/// Button that records the next key combination (with Ctrl/Shift/Option) the user presses.
struct KeyRecorder: View {
    let title: String
    @Binding var binding: KeyBinding
    var conflicts: [KeyBinding] = []
    var registrationFailed = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var monitor: Any?
    @State private var error: String?
    @State private var hovering = false

    private var recording: Bool { monitor != nil }
    private var warning: String? {
        if let error { return error }
        if conflicts.contains(binding) { return L("Another action already uses this shortcut.") }
        if registrationFailed { return L("The screen filter could not register this shortcut. Choose another.") }
        return nil
    }

    var body: some View {
        let name = Text(LocalizedStringKey(title)).font(.system(size: 15, weight: .bold)).accessibilityHidden(true)
        let value = recording ? L("Press a key … (Esc cancels)") : binding.label
        let button = Button(action: start) {
            Text(value).font(.system(size: 13, design: .monospaced)).frame(minWidth: 110)
        }
        .buttonStyle(SoftButton(tint: recording ? Theme.accent : Theme.text))
        .accessibilityLabel(L(title)).accessibilityValue(value)
        .onHover { hovering = $0 }
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack { name.fixedSize(); Spacer(minLength: 8); button.fixedSize() }
                VStack(alignment: .leading, spacing: 6) { name; button }
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
        .onChange(of: isEnabled) { enabled in if !enabled { stop() } }
        .onChange(of: conflicts) { _ in stop(); error = nil }
        .onChange(of: binding) { _ in stop(); error = nil }
    }

    private func start() {
        guard !recording else { stop(); return }
        error = nil
        // A click anywhere else (including on a second recorder) must end this recording first.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            if event.type == .leftMouseDown && hovering { return event }  // the button cancels on mouse-up
            stop()
            guard event.type == .keyDown else { return event }
            switch KeyBinding.record(code: event.keyCode, modifiers: event.modifierFlags, conflicts: conflicts) {
            case .cancelled: break
            case .unsupported: error = L("Use a supported key, optionally with Control, Shift or Option. ⌘ is unavailable.")
            case .conflict: error = L("Another action already uses this shortcut.")
            case .accepted(let key): binding = key
            }
            return nil
        }
    }
    private func stop() {
        guard let token = monitor else { return }
        NSEvent.removeMonitor(token)
        self.monitor = nil
    }
}
