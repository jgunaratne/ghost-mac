import AppKit
import GhostMacShared

enum KeyEventMapper {
    static func map(_ event: NSEvent) -> ManualInputRequest? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modKeys: [String] = []
        if mods.contains(.command) { modKeys.append("command") }
        if mods.contains(.control) { modKeys.append("control") }
        if mods.contains(.option) { modKeys.append("option") }
        if mods.contains(.shift) { modKeys.append("shift") }

        let specialByKeyCode: [UInt16: String] = [
            36: "return", 76: "return",
            48: "tab",
            49: "space",
            51: "delete",
            53: "escape",
            117: "forwarddelete",
            123: "left", 124: "right", 125: "down", 126: "up",
            115: "home", 116: "pageup", 119: "end", 121: "pagedown",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
            98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12"
        ]

        if let special = specialByKeyCode[event.keyCode] {
            if special == "space" && modKeys.isEmpty {
                return ManualInputRequest(action: "type", text: " ", pressEnter: false)
            }
            return ManualInputRequest(action: "key", keys: modKeys + [special])
        }

        // Modifier shortcut like Cmd+C, Cmd+V, Cmd+A, Cmd+Shift+[, Ctrl+C
        if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) {
            if let raw = event.charactersIgnoringModifiers?.lowercased(), !raw.isEmpty {
                // NSEvent.charactersIgnoringModifiers still applies Shift to punctuation/digits;
                // normalize back to the unshifted key name expected by InputController.keyCodeMap.
                let unshifted: [String: String] = [
                    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5",
                    "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
                    "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\",
                    ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/",
                    "~": "`"
                ]
                let ch = unshifted[raw] ?? raw
                return ManualInputRequest(action: "key", keys: modKeys + [ch])
            }
            return nil
        }

        // Regular typed character (handles Shift/uppercase/punctuation cleanly)
        if let chars = event.characters, !chars.isEmpty {
            return ManualInputRequest(action: "type", text: chars, pressEnter: false)
        }
        return nil
    }
}
