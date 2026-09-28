import AppKit
import SwiftUI

/// Native horizontal-wheel handling keeps vertical page scrolling intact.
/// Clicking gives this surface keyboard focus; AppDelegate routes Space here
/// before considering any live section shortcut.
struct PlaybackGestureSurface: NSViewRepresentable {
    let locate: (Double, Double) -> Void
    let scroll: (Double, Double) -> Void
    let toggle: () -> Void
    let step: (Int) -> Void

    func makeNSView(context: Context) -> PlaybackGestureView { PlaybackGestureView() }
    func updateNSView(_ view: PlaybackGestureView, context: Context) {
        view.locate = locate; view.pan = scroll; view.togglePlayback = toggle; view.stepBeat = step
    }
}

final class PlaybackGestureView: NSView {
    var locate: ((Double, Double) -> Void)?
    var pan: ((Double, Double) -> Void)?
    var togglePlayback: (() -> Void)?
    var stepBeat: ((Int) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        locate?(point.x, bounds.width)
    }

    override func scrollWheel(with event: NSEvent) {
        var delta = event.scrollingDeltaX
        if abs(delta) < 0.01 && event.modifierFlags.contains(.shift) { delta = event.scrollingDeltaY }
        guard abs(delta) > 0.01, abs(delta) >= abs(event.scrollingDeltaY) || event.modifierFlags.contains(.shift) else {
            super.scrollWheel(with: event)
            return
        }
        window?.makeFirstResponder(self)
        pan?(delta * (event.hasPreciseScrollingDeltas ? 1 : 12), bounds.width)
    }
}
