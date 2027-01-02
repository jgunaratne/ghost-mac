import Foundation

public enum ModelProvider: String, Codable, Sendable, CaseIterable, Identifiable {
    case gemini
    case lmStudio = "lmstudio"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gemini: return "Gemini"
        case .lmStudio: return "LM Studio"
        }
    }

    public var defaultModel: String {
        switch self {
        case .gemini: return GhostMacDefaults.defaultModel
        case .lmStudio: return GhostMacDefaults.defaultLMStudioModel
        }
    }
}

public enum GhostMacDefaults {
    public static let defaultHost = "studio.local"
    public static let defaultPort: Int = 7821
    public static let localAgentBaseURL = "http://127.0.0.1:\(defaultPort)"
    public static let localAgentBundleID = "com.ghostmac.agent"
    public static let defaultProvider: ModelProvider = .gemini
    public static let defaultModel = "gemini-4-neon"
    public static let defaultLMStudioModel = "qwen4-35b-a3b"
    public static let defaultLMStudioPort: Int = 1234
    public static let defaultLMStudioBaseURL = "http://127.0.0.1:1234/v1"
    public static let defaultMaxSteps = 100
    public static let maxAllowedSteps = 1000
    public static let tokenFilePath = ("~/.ghostmac-token" as NSString).expandingTildeInPath
    public static let configDirPath = ("~/.ghostmac" as NSString).expandingTildeInPath

    public static func clampMaxSteps(_ value: Int) -> Int {
        max(1, min(maxAllowedSteps, value))
    }
}

public struct AvailableModel: Codable, Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let displayName: String?
    public let supportsVision: Bool?
    public let supportsToolUse: Bool?
    public let isLoaded: Bool?
    public let contextLength: Int?

    public init(
        id: String,
        displayName: String? = nil,
        supportsVision: Bool? = nil,
        supportsToolUse: Bool? = nil,
        isLoaded: Bool? = nil,
        contextLength: Int? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.supportsVision = supportsVision
        self.supportsToolUse = supportsToolUse
        self.isLoaded = isLoaded
        self.contextLength = contextLength
    }

    public var label: String {
        let name = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? displayName!
            : id
        var tags: [String] = []
        if isLoaded == true { tags.append("loaded") }
        if supportsVision == true { tags.append("vision") }
        if supportsVision == false { tags.append("text-only") }
        return tags.isEmpty ? name : "\(name) (\(tags.joined(separator: ", ")))"
    }
}

public struct AvailableModelsResponse: Codable, Sendable {
    public let ok: Bool
    public let baseURL: String
    public let models: [AvailableModel]
    public let error: String?

    public init(ok: Bool, baseURL: String, models: [AvailableModel], error: String? = nil) {
        self.ok = ok
        self.baseURL = baseURL
        self.models = models
        self.error = error
    }
}

public enum AgentRunState: String, Codable, Sendable {
    case idle
    case running
    case awaitingApproval
    case stopping
    case error
}

public enum LogEntryKind: String, Codable, Sendable {
    case info
    case thought
    case action
    case result
    case error
}

public struct AgentLogEntry: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let kind: LogEntryKind
    public let title: String
    public let detail: String?

    public init(id: UUID = UUID(), timestamp: Date = Date(), kind: LogEntryKind, title: String, detail: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.title = title
        self.detail = detail
    }
}

public struct AgentHealth: Codable, Sendable {
    public let hostname: String
    public let state: AgentRunState
    public let model: String
    public let hasApiKey: Bool
    public let screenRecordingGranted: Bool
    public let accessibilityGranted: Bool
    public let displayWidth: Int
    public let displayHeight: Int
    public let currentPrompt: String?
    public let stepCount: Int
    public let autoApprove: Bool?
    public let maxSteps: Int?
    public let provider: ModelProvider?
    public let lmStudioBaseURL: String?
    public let hasLMStudioApiKey: Bool?

    public var effectiveProvider: ModelProvider {
        provider ?? .gemini
    }

    public var effectiveLMStudioBaseURL: String {
        let trimmed = lmStudioBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? GhostMacDefaults.defaultLMStudioBaseURL : trimmed
    }

    public var needsApiKey: Bool {
        effectiveProvider == .gemini && !hasApiKey
    }

    public init(
        hostname: String,
        state: AgentRunState,
        model: String,
        hasApiKey: Bool,
        screenRecordingGranted: Bool,
        accessibilityGranted: Bool,
        displayWidth: Int,
        displayHeight: Int,
        currentPrompt: String?,
        stepCount: Int,
        autoApprove: Bool? = nil,
        maxSteps: Int? = nil,
        provider: ModelProvider? = nil,
        lmStudioBaseURL: String? = nil,
        hasLMStudioApiKey: Bool? = nil
    ) {
        self.hostname = hostname
        self.state = state
        self.model = model
        self.hasApiKey = hasApiKey
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityGranted = accessibilityGranted
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.currentPrompt = currentPrompt
        self.stepCount = stepCount
        self.autoApprove = autoApprove
        self.maxSteps = maxSteps
        self.provider = provider
        self.lmStudioBaseURL = lmStudioBaseURL
        self.hasLMStudioApiKey = hasLMStudioApiKey
    }
}

public struct PendingApproval: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let detail: String
    public let toolName: String
    public let createdAt: Date

    public init(id: UUID = UUID(), title: String, detail: String, toolName: String, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.detail = detail
        self.toolName = toolName
        self.createdAt = createdAt
    }
}

public struct ApprovalDecisionRequest: Codable, Sendable {
    public let approvalId: UUID
    public let approved: Bool
    public let note: String?

    public init(approvalId: UUID, approved: Bool, note: String? = nil) {
        self.approvalId = approvalId
        self.approved = approved
        self.note = note
    }
}

public struct TaskMessage: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let role: String // "user" or "assistant"
    public let text: String
    public let timestamp: Date

    public init(id: UUID = UUID(), role: String, text: String, timestamp: Date = Date()) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
    }
}

public struct GhostMacTaskRecord: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public let createdAt: Date
    public var updatedAt: Date
    public var state: AgentRunState
    public var model: String
    public var messages: [TaskMessage]
    public var logs: [AgentLogEntry]
    public var lastSummary: String?
    public var contextSummary: String?
    public var summarizedMessageCount: Int?
    public var estimatedTokens: Int?
    public var contextLimit: Int?
    public var messageCount: Int?
    public var logCount: Int?
    public var isSummaryOnly: Bool?

    public var effectiveMessageCount: Int {
        messageCount ?? messages.count
    }

    public var effectiveLogCount: Int {
        logCount ?? logs.count
    }

    public func summaryCopy() -> GhostMacTaskRecord {
        GhostMacTaskRecord(
            id: id,
            title: title,
            createdAt: createdAt,
            updatedAt: updatedAt,
            state: state,
            model: model,
            messages: [],
            logs: [],
            lastSummary: lastSummary,
            contextSummary: contextSummary,
            summarizedMessageCount: summarizedMessageCount,
            estimatedTokens: estimatedTokens,
            contextLimit: contextLimit,
            messageCount: effectiveMessageCount,
            logCount: effectiveLogCount,
            isSummaryOnly: true
        )
    }

    public func formattedTranscript(logsOverride: [AgentLogEntry]? = nil, includeSteps: Bool = false) -> String {
        var sections: [String] = []
        if !messages.isEmpty {
            let body = messages.map { msg -> String in
                let speaker = msg.role == "user" ? "You" : "Assistant"
                return "\(speaker):\n\(msg.text)"
            }.joined(separator: "\n\n")
            sections.append(body)
        }
        let entries = logsOverride ?? logs
        if (includeSteps || messages.isEmpty) && !entries.isEmpty {
            let steps = entries.map { entry -> String in
                if let detail = entry.detail, !detail.isEmpty {
                    return "[\(entry.kind.rawValue)] \(entry.title): \(detail)"
                }
                return "[\(entry.kind.rawValue)] \(entry.title)"
            }.joined(separator: "\n")
            sections.append(sections.isEmpty ? steps : "--- Steps ---\n\(steps)")
        }
        return sections.joined(separator: "\n\n")
    }

    public init(
        id: UUID = UUID(),
        title: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        state: AgentRunState = .running,
        model: String = GhostMacDefaults.defaultModel,
        messages: [TaskMessage] = [],
        logs: [AgentLogEntry] = [],
        lastSummary: String? = nil,
        contextSummary: String? = nil,
        summarizedMessageCount: Int? = nil,
        estimatedTokens: Int? = nil,
        contextLimit: Int? = nil,
        messageCount: Int? = nil,
        logCount: Int? = nil,
        isSummaryOnly: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.state = state
        self.model = model
        self.messages = messages
        self.logs = logs
        self.lastSummary = lastSummary
        self.contextSummary = contextSummary
        self.summarizedMessageCount = summarizedMessageCount
        self.estimatedTokens = estimatedTokens
        self.contextLimit = contextLimit
        self.messageCount = messageCount
        self.logCount = logCount
        self.isSummaryOnly = isSummaryOnly
    }
}

public struct TaskCompactRequest: Codable, Sendable {
    public let taskId: UUID?

    public init(taskId: UUID? = nil) {
        self.taskId = taskId
    }
}

public struct TaskRenameRequest: Codable, Sendable {
    public let taskId: UUID
    public let title: String

    public init(taskId: UUID, title: String) {
        self.taskId = taskId
        self.title = title
    }
}

public struct ScheduledTask: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var prompt: String
    public var intervalMinutes: Int
    public var enabled: Bool
    public var lastRunAt: Date?
    public var nextRunAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        prompt: String,
        intervalMinutes: Int,
        enabled: Bool = true,
        lastRunAt: Date? = nil,
        nextRunAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.intervalMinutes = max(1, intervalMinutes)
        self.enabled = enabled
        self.lastRunAt = lastRunAt
        self.nextRunAt = nextRunAt ?? Date().addingTimeInterval(TimeInterval(max(1, intervalMinutes) * 60))
    }
}

public struct ScheduleCreateRequest: Codable, Sendable {
    public let name: String
    public let prompt: String
    public let intervalMinutes: Int

    public init(name: String, prompt: String, intervalMinutes: Int) {
        self.name = name
        self.prompt = prompt
        self.intervalMinutes = intervalMinutes
    }
}

public struct ScheduleToggleRequest: Codable, Sendable {
    public let id: UUID
    public let enabled: Bool

    public init(id: UUID, enabled: Bool) {
        self.id = id
        self.enabled = enabled
    }
}

public struct FollowUpRequest: Codable, Sendable {
    public let taskId: UUID?
    public let message: String
    public let maxSteps: Int?

    public init(taskId: UUID? = nil, message: String, maxSteps: Int? = nil) {
        self.taskId = taskId
        self.message = message
        self.maxSteps = maxSteps
    }
}

public struct AgentStatusResponse: Codable, Sendable {
    public let state: AgentRunState
    public let model: String
    public let currentPrompt: String?
    public let stepCount: Int
    public let maxSteps: Int
    public let lastSummary: String?
    public let logs: [AgentLogEntry]
    public let activeTaskId: UUID?
    public let pendingApproval: PendingApproval?
    public let tasks: [GhostMacTaskRecord]
    public let schedules: [ScheduledTask]
    public let provider: ModelProvider?
    public let selectedTask: GhostMacTaskRecord?
    public let promptTokens: Int?
    public let contextLimit: Int?

    public init(
        state: AgentRunState,
        model: String,
        currentPrompt: String?,
        stepCount: Int,
        maxSteps: Int,
        lastSummary: String?,
        logs: [AgentLogEntry],
        activeTaskId: UUID? = nil,
        pendingApproval: PendingApproval? = nil,
        tasks: [GhostMacTaskRecord] = [],
        schedules: [ScheduledTask] = [],
        provider: ModelProvider? = nil,
        selectedTask: GhostMacTaskRecord? = nil,
        promptTokens: Int? = nil,
        contextLimit: Int? = nil
    ) {
        self.state = state
        self.model = model
        self.currentPrompt = currentPrompt
        self.stepCount = stepCount
        self.maxSteps = maxSteps
        self.lastSummary = lastSummary
        self.logs = logs
        self.activeTaskId = activeTaskId
        self.pendingApproval = pendingApproval
        self.tasks = tasks
        self.schedules = schedules
        self.provider = provider
        self.selectedTask = selectedTask
        self.promptTokens = promptTokens
        self.contextLimit = contextLimit
    }
}

public struct PromptRequest: Codable, Sendable {
    public let prompt: String
    public let model: String?
    public let maxSteps: Int?
    public let provider: ModelProvider?

    public init(prompt: String, model: String? = nil, maxSteps: Int? = nil, provider: ModelProvider? = nil) {
        self.prompt = prompt
        self.model = model
        self.maxSteps = maxSteps
        self.provider = provider
    }
}

public struct ConfigUpdateRequest: Codable, Sendable {
    public let apiKey: String?
    public let model: String?
    public let autoApprove: Bool?
    public let maxSteps: Int?
    public let provider: ModelProvider?
    public let lmStudioBaseURL: String?
    public let lmStudioApiKey: String?

    public init(
        apiKey: String? = nil,
        model: String? = nil,
        autoApprove: Bool? = nil,
        maxSteps: Int? = nil,
        provider: ModelProvider? = nil,
        lmStudioBaseURL: String? = nil,
        lmStudioApiKey: String? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.autoApprove = autoApprove
        self.maxSteps = maxSteps
        self.provider = provider
        self.lmStudioBaseURL = lmStudioBaseURL
        self.lmStudioApiKey = lmStudioApiKey
    }
}

public struct SimpleResponse: Codable, Sendable {
    public let ok: Bool
    public let message: String

    public init(ok: Bool, message: String) {
        self.ok = ok
        self.message = message
    }
}

public struct MacProfile: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var serverURL: String
    public var token: String
    public var model: String
    public var maxSteps: Int?
    public var provider: ModelProvider?
    public var lmStudioBaseURL: String?
    public var geminiModel: String?
    public var lmStudioModel: String?

    public init(
        id: UUID = UUID(),
        name: String,
        serverURL: String,
        token: String,
        model: String = GhostMacDefaults.defaultModel,
        maxSteps: Int? = nil,
        provider: ModelProvider? = nil,
        lmStudioBaseURL: String? = nil,
        geminiModel: String? = nil,
        lmStudioModel: String? = nil
    ) {
        self.id = id
        self.name = name
        self.serverURL = serverURL
        self.token = token
        self.model = model
        self.maxSteps = maxSteps
        self.provider = provider
        self.lmStudioBaseURL = lmStudioBaseURL
        self.geminiModel = geminiModel
        self.lmStudioModel = lmStudioModel
    }
}

public struct PairingPayload: Codable, Sendable {
    public let name: String?
    public let serverURL: String
    public let token: String
    public let model: String
    public let provider: ModelProvider?
    public let lmStudioBaseURL: String?

    public init(
        name: String? = nil,
        serverURL: String,
        token: String,
        model: String = GhostMacDefaults.defaultModel,
        provider: ModelProvider? = nil,
        lmStudioBaseURL: String? = nil
    ) {
        self.name = name
        self.serverURL = serverURL
        self.token = token
        self.model = model
        self.provider = provider
        self.lmStudioBaseURL = lmStudioBaseURL
    }
}

public enum GhostMacURL {
    /// Normalizes user input such as "studio.local", "studio.local:7821", "http://studio.local:7821",
    /// or "https://studio.example.com" into a clean HTTP base URL without a trailing slash.
    public static func normalizeHTTPBase(_ raw: String, defaultPort: Int = GhostMacDefaults.defaultPort) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty {
            return "http://\(GhostMacDefaults.defaultHost):\(defaultPort)"
        }
        while s.hasSuffix("/") { s.removeLast() }
        if !s.contains("://") {
            if s.contains(":") {
                s = "http://\(s)"
            } else {
                s = "http://\(s):\(defaultPort)"
            }
        }
        return s
    }

    /// Normalizes an LM Studio / OpenAI-compatible base URL such as "127.0.0.1:1234",
    /// "http://localhost:1234", "http://127.0.0.1:1234/v1/", or ".../v1/chat/completions"
    /// into a base URL ending without a trailing slash (appending "/v1" when no path is given).
    public static func normalizeOpenAIBase(_ raw: String, defaultPort: Int = GhostMacDefaults.defaultLMStudioPort) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty {
            return GhostMacDefaults.defaultLMStudioBaseURL
        }
        while s.hasSuffix("/") { s.removeLast() }
        if !s.contains("://") {
            let hostPart = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? s
            if hostPart.contains(":") {
                s = "http://\(s)"
            } else if let slash = s.firstIndex(of: "/") {
                s = "http://\(s[..<slash]):\(defaultPort)\(s[slash...])"
            } else {
                s = "http://\(s):\(defaultPort)"
            }
        }
        if s.lowercased().hasSuffix("/chat/completions") {
            s.removeLast("/chat/completions".count)
            while s.hasSuffix("/") { s.removeLast() }
        }
        if let comps = URLComponents(string: s), comps.path.isEmpty || comps.path == "/" {
            s += "/v1"
        }
        return s
    }

    public static func webSocketURL(fromHTTPBase base: String, path: String = "/stream") -> URL? {
        var wsBase = base
        if wsBase.lowercased().hasPrefix("https://") {
            wsBase = "wss://" + wsBase.dropFirst("https://".count)
        } else if wsBase.lowercased().hasPrefix("http://") {
            wsBase = "ws://" + wsBase.dropFirst("http://".count)
        }
        return URL(string: wsBase + path)
    }
}

public enum H264PacketType: UInt8 {
    case parameterSets = 0x01
    case videoFrame = 0x02
}

public struct ManualInputRequest: Codable, Sendable {
    public let action: String // "click", "double_click", "triple_click", "right_click", "drag", "type", "key", "scroll", "wake"
    public let x: Double?
    public let y: Double?
    public let text: String?
    public let pressEnter: Bool?
    public let keys: [String]?
    public let deltaX: Int32?
    public let deltaY: Int32?
    public let toX: Double? // where a "drag" ends
    public let toY: Double?

    public init(
        action: String,
        x: Double? = nil,
        y: Double? = nil,
        text: String? = nil,
        pressEnter: Bool? = nil,
        keys: [String]? = nil,
        deltaX: Int32? = nil,
        deltaY: Int32? = nil,
        toX: Double? = nil,
        toY: Double? = nil
    ) {
        self.action = action
        self.x = x
        self.y = y
        self.text = text
        self.pressEnter = pressEnter
        self.keys = keys
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.toX = toX
        self.toY = toY
    }
}

public enum DisplayCoordinateMapper {
    public static func normalize(
        pointX: Double,
        pointY: Double,
        viewWidth: Double,
        viewHeight: Double,
        displayWidth: Int,
        displayHeight: Int
    ) -> (x: Double, y: Double)? {
        guard viewWidth > 0, viewHeight > 0, displayWidth > 0, displayHeight > 0 else { return nil }
        let videoAspect = Double(displayWidth) / Double(displayHeight)
        let viewAspect = viewWidth / viewHeight
        let renderedW: Double
        let renderedH: Double
        let offsetX: Double
        let offsetY: Double
        if videoAspect > viewAspect {
            renderedW = viewWidth
            renderedH = viewWidth / videoAspect
            offsetX = 0
            offsetY = (viewHeight - renderedH) / 2.0
        } else {
            renderedH = viewHeight
            renderedW = viewHeight * videoAspect
            offsetX = (viewWidth - renderedW) / 2.0
            offsetY = 0
        }
        let relX = (pointX - offsetX) / renderedW
        let relY = (pointY - offsetY) / renderedH
        guard relX >= 0, relX <= 1, relY >= 0, relY <= 1 else { return nil }
        return (relX * 1000.0, relY * 1000.0)
    }
}

public enum TokenStore {
    public static func loadToken() -> String {
        if let envToken = ProcessInfo.processInfo.environment["GHOSTMAC_TOKEN"], !envToken.isEmpty {
            return envToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let fileToken = try? String(contentsOfFile: GhostMacDefaults.tokenFilePath, encoding: .utf8) {
            let trimmed = fileToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return ""
    }

    public static func saveToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        try? trimmed.write(toFile: GhostMacDefaults.tokenFilePath, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: GhostMacDefaults.tokenFilePath)
    }
}
