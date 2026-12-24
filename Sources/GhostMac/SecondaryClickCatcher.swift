import AppKit
import SwiftUI

/// Reports physical right-clicks (and Control-clicks) in top-left-origin coordinates,
/// while letting every other event fall through to the SwiftUI views beneath it.
struct SecondaryClickCatcher: NSViewRepresentable {
    var onClick: (CGPoint) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onClick = onClick
        return view
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onClick = onClick
    }

    final class CatcherView: NSView {
        var onClick: ((CGPoint) -> Void)?

        override var isFlipped: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown, .rightMouseUp:
                return super.hitTest(point)
            case .leftMouseDown where event.modifierFlags.contains(.control):
                return super.hitTest(point)
            default:
                return nil
            }
        }

        override func rightMouseDown(with event: NSEvent) { report(event) }

        // hitTest only routes Control-clicks here.
        override func mouseDown(with event: NSEvent) { report(event) }

        private func report(_ event: NSEvent) {
            onClick?(convert(event.locationInWindow, from: nil))
        }
    }
}
