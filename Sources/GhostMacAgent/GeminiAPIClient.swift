import Foundation
import GhostMacShared

struct AgentToolCall {
    let id: String
    let name: String
    let args: [String: Any]
    let parseError: String?

    init(id: String, name: String, args: [String: Any], parseError: String? = nil) {
        self.id = id
        self.name = name
        self.args = args
        self.parseError = parseError
    }
}

struct AgentTurnResponse {
    let thoughts: [String]
    let textChunks: [String]
    let toolCalls: [AgentToolCall]
    let finishReason: String
    let rawAssistantMessage: [String: Any]?
    let promptTokens: Int?

    init(
        thoughts: [String],
        textChunks: [String],
        toolCalls: [AgentToolCall],
        finishReason: String,
        rawAssistantMessage: [String: Any]?,
        promptTokens: Int? = nil
    ) {
        self.thoughts = thoughts
        self.textChunks = textChunks
        self.toolCalls = toolCalls
        self.finishReason = finishReason
        self.rawAssistantMessage = rawAssistantMessage
        self.promptTokens = promptTokens
    }

    var isEmpty: Bool {
        thoughts.isEmpty && textChunks.isEmpty && toolCalls.isEmpty
    }
}

enum GeminiAPIClient {
    static func systemInstruction(for provider: ModelProvider) -> String {
        let agentName = provider == .gemini ? "Gemini Neon" : "GhostMac"
        return """
        You are \(agentName), a fully autonomous personal AI agent controlling a macOS computer on behalf of the user.
        \(systemInstructionBody)
        """
    }

    static func buildFullSystemPrompt(for provider: ModelProvider) -> String {
        let base = systemInstruction(for: provider)
        let extraContext = AgentBrainStore.shared.buildSystemContextBlock()
        return extraContext.isEmpty ? base : base + "\n\n" + extraContext
    }

    private static let systemInstructionBody = """
    You receive screenshots of the primary macOS display. All x and y coordinates are normalized integers from 0 to 1000, where (0, 0) is the top-left corner of the screen and (1000, 1000) is the bottom-right corner.

    Autonomy & Execution Rules:
    - Work end-to-end autonomously until the user's ENTIRE goal is 100% completed.
    - NEVER stop mid-task just to narrate progress or ask "should I continue?" or "would you like me to proceed?" for routine navigation, clicking, searching, or reading. Keep calling tools until you have the final answer or completed result.
    - If a web page, app, or dialog is still loading, call wait(2) and inspect the fresh screenshot instead of stopping.
    - Prefer open_app or run_shell when they are faster and more reliable than clicking through menus.
    - Use click_at, type_text, press_key, scroll, and drag_and_drop for GUI interactions.
    - HUMAN-IN-THE-LOOP HANDOFF: Call request_approval(title, reason) ONLY when you genuinely need the user to:
      (a) sign in, enter a password/2FA code, or solve a CAPTCHA directly on screen, OR
      (b) approve a high-impact irreversible action (making a purchase, sending an email/message, deleting important files, changing security settings).
      When the user approves/continues, immediately inspect the updated screenshot and finish the rest of the task autonomously.
    - On macOS, Spotlight is command+space, copy is command+c, paste is command+v, new tab is command+t, address bar is command+l.
    - Only stop calling tools and return your concise final summary once the task is completely done.
    """

    static func generateContent(model: String, apiKey: String, contents: [[String: Any]]) async throws -> [String: Any] {
        // Google's id for Gemini 4 Helium has no version in it.
        let model = model == "gemini-4-helium" ? "gemini-helium" : model
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent?key=\(apiKey)") else {
            throw NSError(domain: "GhostMacAgent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini endpoint URL"])
        }

        var generationConfig: [String: Any] = [
            "temperature": 0.2,
            "maxOutputTokens": 4096
        ]
        if model.hasPrefix("gemini-4") || model == "gemini-helium" || model.hasPrefix("gemini-3") {
            generationConfig["thinkingConfig"] = [
                "thinkingLevel": "low"
            ]
        }

        let fullSystemPrompt = buildFullSystemPrompt(for: .gemini)

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": fullSystemPrompt]]
            ],
            "contents": contents,
            "tools": [
                ["functionDeclarations": toolDeclarations]
            ],
            "generationConfig": generationConfig
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = extractErrorMessage(from: json) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "GeminiAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return json
    }

    static func summarize(model: String, apiKey: String, prompt: String) async throws -> String {
        let model = model == "gemini-4-helium" ? "gemini-helium" : model
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent?key=\(apiKey)") else {
            throw NSError(domain: "GhostMacAgent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini endpoint URL"])
        }
        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": "You produce concise, accurate summaries of agent conversation history. Preserve concrete facts, paths, URLs, and decisions."]]
            ],
            "contents": [
                ["role": "user", "parts": [["text": prompt]]]
            ],
            "generationConfig": [
                "temperature": 0.1,
                "maxOutputTokens": 1024
            ]
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = extractErrorMessage(from: json) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "GeminiAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        guard let candidates = json["candidates"] as? [[String: Any]],
              let parts = (candidates.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] else {
            throw NSError(domain: "GeminiAPI", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty summary response"])
        }
        let text = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            throw NSError(domain: "GeminiAPI", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty summary response"])
        }
        return text
    }

    static func extractErrorMessage(from json: [String: Any]) -> String? {
        if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
            return msg
        }
        return nil
    }

    static func doubleArg(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    /// Reads a required 0-1000 screen coordinate. Throws rather than guessing, so a malformed
    /// tool call is reported back to the model instead of clicking somewhere unintended.
    static func coordinate(_ args: [String: Any], _ key: String) throws -> Double {
        guard let value = doubleArg(args[key]), value.isFinite, (0...1000).contains(value) else {
            let received = args[key].map { String("\($0)".prefix(60)) } ?? "nothing"
            throw NSError(domain: "GhostMacAgent", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "Invalid '\(key)': expected a single number from 0 to 1000, received \(received). No action was taken."
            ])
        }
        return value
    }

    static func intArg(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d.rounded()) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    static func formatArgs(_ args: [String: Any]) -> String {
        let pairs = args.keys.sorted().map { k -> String in
            let v = args[k] ?? ""
            let s = "\(v)"
            return "\(k)=\(s.count > 60 ? String(s.prefix(60)) + "…" : s)"
        }
        return pairs.joined(separator: ", ")
    }

    static let toolDeclarations: [[String: Any]] = [
        [
            "name": "click_at",
            "description": "Click the mouse at normalized coordinates (0-1000) on the screen.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "x": ["type": "NUMBER", "description": "Horizontal coordinate 0..1000 (0=left, 1000=right)"],
                    "y": ["type": "NUMBER", "description": "Vertical coordinate 0..1000 (0=top, 1000=bottom)"],
                    "button": ["type": "STRING", "description": "Mouse button: 'left' or 'right' (default 'left')"],
                    "click_count": ["type": "INTEGER", "description": "1 for single click, 2 for double click"]
                ],
                "required": ["x", "y"]
            ]
        ],
        [
            "name": "move_mouse",
            "description": "Move the mouse cursor to normalized coordinates (0-1000).",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "x": ["type": "NUMBER"],
                    "y": ["type": "NUMBER"]
                ],
                "required": ["x", "y"]
            ]
        ],
        [
            "name": "drag_and_drop",
            "description": "Drag from (from_x, from_y) to (to_x, to_y) in normalized coordinates (0-1000).",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "from_x": ["type": "NUMBER"],
                    "from_y": ["type": "NUMBER"],
                    "to_x": ["type": "NUMBER"],
                    "to_y": ["type": "NUMBER"]
                ],
                "required": ["from_x", "from_y", "to_x", "to_y"]
            ]
        ],
        [
            "name": "type_text",
            "description": "Type text into the currently focused field.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "text": ["type": "STRING", "description": "Text to type"],
                    "press_enter": ["type": "BOOLEAN", "description": "Press Return after typing"]
                ],
                "required": ["text"]
            ]
        ],
        [
            "name": "press_key",
            "description": "Press a key or keyboard shortcut, e.g. ['command', 'space'], ['return'], ['escape'].",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "keys": [
                        "type": "ARRAY",
                        "items": ["type": "STRING"],
                        "description": "List of modifiers and key name (command, shift, option, control, return, escape, tab, space, delete, up, down, left, right, a-z, 0-9, f1-f12)"
                    ]
                ],
                "required": ["keys"]
            ]
        ],
        [
            "name": "scroll",
            "description": "Scroll at normalized coordinates (x, y). Negative delta_y scrolls down, positive scrolls up.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "x": ["type": "NUMBER"],
                    "y": ["type": "NUMBER"],
                    "delta_x": ["type": "INTEGER"],
                    "delta_y": ["type": "INTEGER"]
                ],
                "required": ["x", "y", "delta_y"]
            ]
        ],
        [
            "name": "open_app",
            "description": "Launch or activate a macOS application by name (e.g. 'Safari', 'Google Chrome', 'Terminal', 'Notes').",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "name": ["type": "STRING"]
                ],
                "required": ["name"]
            ]
        ],
        [
            "name": "run_shell",
            "description": "Run a zsh shell command on this Mac and return its output.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "command": ["type": "STRING"]
                ],
                "required": ["command"]
            ]
        ],
        [
            "name": "request_approval",
            "description": "Pause execution and ask the user to approve a high-impact action (purchase, sending an email/message, deleting files, submitting an irreversible form).",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "title": ["type": "STRING", "description": "Short summary of the action requiring approval"],
                    "reason": ["type": "STRING", "description": "Details of what will happen if approved"]
                ],
                "required": ["title", "reason"]
            ]
        ],
        [
            "name": "wait",
            "description": "Wait for a short duration (0.2 to 10 seconds) for UI updates.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "seconds": ["type": "NUMBER"]
                ],
                "required": ["seconds"]
            ]
        ],
        [
            "name": "screenshot",
            "description": "Take a fresh screenshot without performing any action.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "reason": ["type": "STRING", "description": "Optional reason for capturing a screenshot"]
                ]
            ]
        ],
        [
            "name": "remember",
            "description": "Save a durable preference, workflow note, or fact to persistent memory (~/.ghostmac/memory.md). Never store raw passwords in memory.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "fact": ["type": "STRING", "description": "Concise fact or preference to remember across future tasks"]
                ],
                "required": ["fact"]
            ]
        ],
        [
            "name": "read_skill",
            "description": "Read the full Markdown instructions of a custom skill from ~/.ghostmac/skills/<name>.md.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "name": ["type": "STRING", "description": "Skill name (without .md extension)"]
                ],
                "required": ["name"]
            ]
        ],
        [
            "name": "save_skill",
            "description": "Create or update a reusable custom skill at ~/.ghostmac/skills/<name>.md.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "name": ["type": "STRING", "description": "Short kebab-case skill name (e.g. check-bank, morning-briefing)"],
                    "content": ["type": "STRING", "description": "Markdown instructions for the skill"]
                ],
                "required": ["name", "content"]
            ]
        ],
        [
            "name": "type_secret",
            "description": "Securely type a secret stored in ~/.ghostmac/secrets.json by key name into the currently focused field without ever exposing the secret value.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "key": ["type": "STRING", "description": "Key name from the Local Secrets Vault"],
                    "press_enter": ["type": "BOOLEAN", "description": "Press Return after typing the secret"]
                ],
                "required": ["key"]
            ]
        ]
    ]
}
