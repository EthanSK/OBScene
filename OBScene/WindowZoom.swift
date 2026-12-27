import AppKit
import SwiftUI

/// Text and controls zoom together. Window > Zoom still resizes the window.
/// Keep the binding per app, including all its settings panes and secondary windows.
enum WindowZoom {
    static let preference = "WindowZoomPercent"
    static let limits = 80...160
    static func bounded(_ value: Int) -> Int { min(limits.upperBound, max(limits.lowerBound, value)) }
    static func change(_ direction: Int, in defaults: UserDefaults = .standard) {
        let current = bounded(defaults.object(forKey: preference) as? Int ?? 100)
        defaults.set(direction == 0 ? 100 : bounded(current + direction * 10), forKey: preference)
    }

    // Agentic Mouse sends Command-Shift-=. Accept both interpretations of
    // that key, plus the keypad, without ever listening outside this app.
    static func step(_ event: NSEvent) -> Int? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection([.command,.shift,.option,.control,.function])
        guard flags == .command || flags == [.command,.shift] else { return nil }
        if event.keyCode == 24 || event.keyCode == 69 || event.characters == "+" || event.characters == "=" { return 1 }
        guard flags == .command else { return nil }
        switch event.keyCode {
        case 27, 78: return -1
        case 29, 82: return 0
        default: return nil
        }
    }
}

private struct ZoomShortcutTarget: NSViewRepresentable {
    final class Target: NSView {
        var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let target = self?.window, target.isKeyWindow, !target.isMiniaturized,
                      event.window == nil || event.window === target,
                      let step = WindowZoom.step(event) else { return event }
                WindowZoom.change(step)
                return nil
            }
        }
        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) {}
    static func dismantleNSView(_ view: Target, coordinator: ()) { view.removeMonitor() }
}

private struct ZoomedWindow: ViewModifier {
    var minimum: CGSize
    @AppStorage(WindowZoom.preference) var stored = 100
    var percent: Int { WindowZoom.bounded(stored) }
    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                let scale = CGFloat(percent) / 100
                let width = max(minimum.width, viewport.size.width / scale)
                let height = max(minimum.height, viewport.size.height / scale)
                // Reflow first. Only scroll the outer view when the app's
                // smallest usable layout can't fit at the chosen size.
                let axes: Axis.Set = (width * scale > viewport.size.width + 0.5 ? Axis.Set.horizontal : [])
                    .union(height * scale > viewport.size.height + 0.5 ? .vertical : [])
                ScrollView(axes) {
                    content.frame(width: width, height: height)
                        .scaleEffect(scale, anchor: .topLeading)
                        .frame(width: width * scale, height: height * scale, alignment: .topLeading)
                }
            }
            Divider()
            HStack(spacing: 4) {
                Spacer()
                Button { WindowZoom.change(-1) } label: {
                    Image(systemName: "minus").frame(width: 30, height: 24).contentShape(Rectangle())
                }.disabled(percent <= WindowZoom.limits.lowerBound).help("Zoom out (⌘−)").accessibilityLabel("Zoom out")
                Button { WindowZoom.change(0) } label: {
                    Text("\(percent)%").monospacedDigit().frame(width: 54, height: 24).contentShape(Rectangle())
                }.help("Actual size (⌘0)").accessibilityLabel("Actual size").accessibilityValue("\(percent) percent")
                Button { WindowZoom.change(1) } label: {
                    Image(systemName: "plus").frame(width: 30, height: 24).contentShape(Rectangle())
                }.disabled(percent >= WindowZoom.limits.upperBound).help("Zoom in (⌘+)").accessibilityLabel("Zoom in")
            }.buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 2)
                .background(ZoomShortcutTarget().frame(width: 0, height: 0))
        }
    }
}

extension View {
    func windowZoom(minWidth: CGFloat, minHeight: CGFloat) -> some View {
        modifier(ZoomedWindow(minimum: CGSize(width: minWidth, height: minHeight)))
    }
}
