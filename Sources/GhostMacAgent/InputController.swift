import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum InputError: LocalizedError {
    case accessibilityDenied
    case invalidKey(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Accessibility permission is not granted on this Mac. Enable GhostMacAgent in System Settings > Privacy & Security > Accessibility."
        case .invalidKey(let k):
            return "Unknown key: \(k)"
        case .commandFailed(let msg):
            return msg
        }
    }
}

final class InputController: @unchecked Sendable {
    static let shared = InputController()

    func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    func requestAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func denormalize(x: Double, y: Double) -> CGPoint {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let clampedX = max(0.0, min(1000.0, x))
        let clampedY = max(0.0, min(1000.0, y))
        let px = bounds.origin.x + (clampedX / 1000.0) * bounds.width
        let py = bounds.origin.y + (clampedY / 1000.0) * bounds.height
        return CGPoint(x: px, y: py)
    }

    func moveMouse(normX: Double, normY: Double) throws {
        guard hasAccessibilityPermission() else { throw InputError.accessibilityDenied }
        let pt = denormalize(x: normX, y: normY)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            move.flags = []
            move.post(tap: .cghidEventTap)
        }
    }

    /// Synthetic clicks don't reliably activate a background app, which leaves subsequent
    /// keystrokes going to whichever app was already frontmost. Explicitly activate the app
    /// (and raise the window) under the click point first.
    private func activateApp(at pt: CGPoint) {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.5)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(pt.x), Float(pt.y), &hit) == .success,
              let element = hit else { return }

        // Resolve the pid through the window: web content can be hosted in a helper process.
        var windowRef: CFTypeRef?
        var window: AXUIElement?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef) == .success,
           let ref = windowRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            window = (ref as! AXUIElement)
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(window ?? element, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular else { return }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        func isFrontmost() -> Bool {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(appElement, kAXFrontmostAttribute as CFString, &value) == .success
                && (value as? Bool) == true
        }
        guard !isFrontmost() else { return }

        if let window {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let deadline = Date().addingTimeInterval(0.5)
        while !isFrontmost(), Date() < deadline {
            usleep(20_000)
        }
    }

    func clickAt(normX: Double, normY: Double, button: String = "left", clickCount: Int = 1) throws {
        guard hasAccessibilityPermission() else { throw InputError.accessibilityDenied }
        let pt = denormalize(x: normX, y: normY)
        let isRight = button.lowercased() == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let mouseButton: CGMouseButton = isRight ? .right : .left

        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: mouseButton) {
            move.flags = []
            move.post(tap: .cghidEventTap)
            usleep(25_000)
        }

        if !isRight {
            activateApp(at: pt)
        }

        let count = max(1, min(3, clickCount))
        for i in 1...count {
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: mouseButton) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                down.flags = []
                down.post(tap: .cghidEventTap)
            }
            usleep(25_000)
            if let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: mouseButton) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
            if i < count {
                usleep(45_000)
            }
        }
    }

    func dragAndDrop(fromX: Double, fromY: Double, toX: Double, toY: Double) throws {
        guard hasAccessibilityPermission() else { throw InputError.accessibilityDenied }
        let start = denormalize(x: fromX, y: fromY)
        let end = denormalize(x: toX, y: toY)

        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left) {
            move.flags = []
            move.post(tap: .cghidEventTap)
            usleep(30_000)
        }
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
            down.flags = []
            down.post(tap: .cghidEventTap)
            usleep(40_000)
        }
        let steps = 12
        for s in 1...steps {
            let t = CGFloat(s) / CGFloat(steps)
            let cur = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: cur, mouseButton: .left) {
                drag.flags = []
                drag.post(tap: .cghidEventTap)
            }
            usleep(18_000)
        }
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.flags = []
            up.post(tap: .cghidEventTap)
        }
    }

    func scroll(normX: Double, normY: Double, deltaX: Int32, deltaY: Int32) throws {
        guard hasAccessibilityPermission() else { throw InputError.accessibilityDenied }
        try moveMouse(normX: normX, normY: normY)
        usleep(20_000)
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: deltaY, wheel2: deltaX, wheel3: 0) {
            event.flags = []
            event.post(tap: .cghidEventTap)
        }
    }

    func typeText(_ text: String, pressEnter: Bool = false) throws {
        guard hasAccessibilityPermission() else { throw InputError.accessibilityDenied }
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                try pressKey(keys: ["return"])
                continue
            }
            var chars = Array(String(scalar).utf16)
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                // Events otherwise inherit the session's modifier state, so a lingering Command
                // would turn typed text into shortcuts (Cmd+T, Cmd+W, ...).
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
                up.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
                down.post(tap: .cghidEventTap)
                usleep(8_000)
                up.post(tap: .cghidEventTap)
                usleep(8_000)
            }
        }
        if pressEnter {
            usleep(30_000)
            try pressKey(keys: ["return"])
        }
    }

    func pressKey(keys: [String]) throws {
        guard hasAccessibilityPermission() else { throw InputError.accessibilityDenied }
        var flags: CGEventFlags = []
        var mainKey: CGKeyCode?

        for raw in keys {
            let k = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            switch k {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "alt", "option", "opt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            default:
                if let code = Self.keyCodeMap[k] {
                    mainKey = code
                } else {
                    throw InputError.invalidKey(raw)
                }
            }
        }

        guard let keyCode = mainKey else {
            throw InputError.invalidKey(keys.joined(separator: "+"))
        }

        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            // Press and release real modifier keys around the main key. Setting flags alone can
            // leave the modifier latched in the session after the shortcut finishes.
            let modifiers = Self.modifierKeys.filter { flags.contains($0.flag) }
            var held: CGEventFlags = []
            for modifier in modifiers {
                held.insert(modifier.flag)
                postModifier(modifier.keyCode, keyDown: true, flags: held)
            }
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            usleep(25_000)
            up.post(tap: .cghidEventTap)
            for modifier in modifiers.reversed() {
                usleep(8_000)
                held.remove(modifier.flag)
                postModifier(modifier.keyCode, keyDown: false, flags: held)
            }
        }
    }

    private func postModifier(_ keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        if keyDown { usleep(8_000) }
    }

    func openApp(_ name: String) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", name]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "Failed to open \(name)"
            throw InputError.commandFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return "Opened application: \(name)"
    }

    func runShell(_ command: String, timeoutSeconds: TimeInterval = 20) -> (exitCode: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", command]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe

        do {
            try proc.run()
        } catch {
            return (-1, "Failed to launch shell: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if proc.isRunning {
            proc.terminate()
            return (-1, "Command timed out after \(Int(timeoutSeconds))s")
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        var text = String(data: data, encoding: .utf8) ?? ""
        if text.count > 4000 {
            text = String(text.prefix(4000)) + "\n... [truncated]"
        }
        return (proc.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static let modifierKeys: [(flag: CGEventFlags, keyCode: CGKeyCode)] = [
        (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55)
    ]

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "f17": 64, "f18": 79, "f19": 80, "f20": 90,
        "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101,
        "f11": 103, "f13": 105, "f16": 106, "f14": 107, "f10": 109, "f12": 111, "f15": 113,
        "home": 115, "pageup": 116, "forwarddelete": 117, "f4": 118, "end": 119,
        "f2": 120, "pagedown": 121, "f1": 122,
        "left": 123, "right": 124, "down": 125, "up": 126
    ]
}
