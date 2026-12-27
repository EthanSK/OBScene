import AppKit
import Foundation

@main struct ZoomTests {
    @MainActor static func main() {
        let suite = "test.windowZoom.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) {
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code)!
            if let step = WindowZoom.step(key) { WindowZoom.change(step, in: prefs) }
        }
        func expect(_ n: Int) { precondition(prefs.integer(forKey: WindowZoom.preference) == n) }
        press(24, [.command,.shift]); expect(110)
        press(27); expect(100)
        press(24); expect(110)
        press(29); expect(100)
        press(24, [.option,.command]); press(27, []); press(0); expect(100)
        for _ in 0..<20 { press(69) }; expect(160)
        for _ in 0..<20 { press(78) }; expect(80)
        precondition(UserDefaults(suiteName: suite)!.integer(forKey: WindowZoom.preference) == 80)
        press(82); expect(100)
        print("Zoom shortcuts, limits, reset and saved size passed")
    }
}
