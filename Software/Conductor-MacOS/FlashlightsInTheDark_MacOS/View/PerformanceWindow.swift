import AppKit
import SwiftUI

/// Tied to the actual console window, not whichever auxiliary window is key.
struct PerformanceWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowObserver { WindowObserver() }
    func updateNSView(_ nsView: WindowObserver, context: Context) {}

    final class WindowObserver: NSView {
        private static var launched = false
        private var screenObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !Self.launched,
                  NSClassFromString("XCTestCase") == nil else { return }
            Self.launched = true
            window.collectionBehavior.insert(.fullScreenPrimary)
            let saved = UserDefaults.standard.integer(forKey: "performanceScreenID")
            if let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue == saved
            }) {
                window.setFrame(screen.visibleFrame, display: false)
            }
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
            ) { [weak window] _ in
                if let number = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    UserDefaults.standard.set(number.intValue, forKey: "performanceScreenID")
                }
            }
            DispatchQueue.main.async { [weak window] in
                guard let window, !window.styleMask.contains(.fullScreen) else { return }
                window.makeKeyAndOrderFront(nil)
                window.toggleFullScreen(nil)
            }
        }

        deinit {
            if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        }
    }
}
