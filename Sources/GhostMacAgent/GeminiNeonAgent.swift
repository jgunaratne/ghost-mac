import Foundation
import GhostMacShared

struct AgentConfigFile: Codable {
    var apiKey: String
    var model: String
    var autoApprove: Bool?
    var maxSteps: Int?
}

@MainActor
final class GeminiNeonAgent: ObservableObject {
    static let shared = GeminiNeonAgent()

    @Published var state: AgentRunState = .idle
    @Published var model: String = GhostMacDefaults.defaultModel
    @Published var apiKey: String = ""
    @Published var autoApprove: Bool = false
    @Published var currentPrompt: String? = nil
    @Published var stepCount: Int = 0
    @Published var maxSteps: Int = GhostMacDefaults.defaultMaxSteps
    @Published var configuredMaxSteps: Int = GhostMacDefaults.defaultMaxSteps
    @Published var lastSummary: String? = nil
    @Published var logs: [AgentLogEntry] = []

    // Muse-style features: Task Inbox, Sentinel Approvals, Recurring Schedules
    @Published var activeTaskId: UUID? = nil
    @Published var tasks: [GhostMacTaskRecord] = []
    @Published var pendingApproval: PendingApproval? = nil
    @Published var schedules: [ScheduledTask] = []

    private var activeTask: Task<Void, Never>?
    private var approvalContinuation: CheckedContinuation<(approved: Bool, note: String?), Never>?
    private var taskHistories: [UUID: [[String: Any]]] = [:]
    private var scheduleTimer: Timer?

    private let configFilePath: String
    private let tasksFilePath: String
    private let schedulesFilePath: String

    private let jsonEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let jsonDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init() {
        let dir = GhostMacDefaults.configDirPath
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        self.configFilePath = (dir as NSString).appendingPathComponent("agent-config.json")
        self.tasksFilePath = (dir as NSString).appendingPathComponent("tasks.json")
        self.schedulesFilePath = (dir as NSString).appendingPathComponent("schedules.json")
        loadConfig()
        loadTasks()
        loadSchedules()
        startScheduleLoop()
    }

    var hasApiKey: Bool {
        !effectiveApiKey.isEmpty
    }

    var effectiveApiKey: String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (ProcessInfo.processInfo.environment["GEMINI_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func loadConfig() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: configFilePath)),
           let cfg = try? JSONDecoder().decode(AgentConfigFile.self, from: data) {
            self.apiKey = cfg.apiKey
            if !cfg.model.isEmpty {
                self.model = cfg.model
            }
            self.autoApprove = cfg.autoApprove ?? false
            if let ms = cfg.maxSteps {
                self.configuredMaxSteps = GhostMacDefaults.clampMaxSteps(ms)
                self.maxSteps = self.configuredMaxSteps
            }
        }
    }

    func saveConfig(apiKey: String? = nil, model: String? = nil, autoApprove: Bool? = nil, maxSteps: Int? = nil) {
        if let key = apiKey {
            self.apiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let m = model, !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.model = m.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let auto = autoApprove {
            self.autoApprove = auto
        }
        if let ms = maxSteps {
            self.configuredMaxSteps = GhostMacDefaults.clampMaxSteps(ms)
            if state != .running && state != .awaitingApproval {
                self.maxSteps = self.configuredMaxSteps
            }
        }
        let cfg = AgentConfigFile(
            apiKey: self.apiKey,
            model: self.model,
            autoApprove: self.autoApprove,
            maxSteps: self.configuredMaxSteps
        )
        if let data = try? JSONEncoder().encode(cfg) {
            try? data.write(to: URL(fileURLWithPath: configFilePath), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFilePath)
        }
        appendLog(
            kind: .info,
            title: "Configuration updated",
            detail: "Model: \(self.model) • Max Steps: \(self.configuredMaxSteps) • Auto-Approve: \(self.autoApprove ? "On" : "Off")"
        )
    }

    // MARK: - Persistent Tasks & Schedules

    private func loadTasks() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: tasksFilePath)),
              var loaded = try? jsonDecoder.decode([GhostMacTaskRecord].self, from: data) else {
            return
        }
        for i in loaded.indices where loaded[i].state == .running || loaded[i].state == .awaitingApproval {
            loaded[i].state = .idle
        }
        self.tasks = loaded
        if let latest = loaded.first {
            self.activeTaskId = latest.id
            self.logs = latest.logs
            self.lastSummary = latest.lastSummary
            self.currentPrompt = latest.title
        }
    }

    private func saveTasks() {
        let trimmed = Array(tasks.prefix(25))
        if let data = try? jsonEncoder.encode(trimmed) {
            try? data.write(to: URL(fileURLWithPath: tasksFilePath), options: .atomic)
        }
    }

    private func loadSchedules() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: schedulesFilePath)),
              let loaded = try? jsonDecoder.decode([ScheduledTask].self, from: data) else {
            return
        }
        self.schedules = loaded
    }

    private func saveSchedules() {
        if let data = try? jsonEncoder.encode(schedules) {
            try? data.write(to: URL(fileURLWithPath: schedulesFilePath), options: .atomic)
        }
    }

    func addSchedule(name: String, prompt: String, intervalMinutes: Int) -> ScheduledTask {
        let item = ScheduledTask(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(prompt.prefix(32)) : name,
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            intervalMinutes: max(1, intervalMinutes),
            enabled: true
        )
        schedules.insert(item, at: 0)
        saveSchedules()
        return item
    }

    func toggleSchedule(id: UUID, enabled: Bool) -> Bool {
        guard let idx = schedules.firstIndex(where: { $0.id == id }) else { return false }
        schedules[idx].enabled = enabled
        if enabled {
            schedules[idx].nextRunAt = Date().addingTimeInterval(TimeInterval(schedules[idx].intervalMinutes * 60))
        }
        saveSchedules()
        return true
    }

    func deleteSchedule(id: UUID) -> Bool {
        let before = schedules.count
        schedules.removeAll { $0.id == id }
        saveSchedules()
        return schedules.count < before
    }

    private func startScheduleLoop() {
        scheduleTimer?.invalidate()
        scheduleTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkDueSchedules()
            }
        }
    }

    private func checkDueSchedules() {
        guard state == .idle, hasApiKey else { return }
        let now = Date()
        for idx in schedules.indices {
            guard schedules[idx].enabled else { continue }
            let due = schedules[idx].nextRunAt ?? now
            if now >= due {
                let sched = schedules[idx]
                schedules[idx].lastRunAt = now
                schedules[idx].nextRunAt = now.addingTimeInterval(TimeInterval(sched.intervalMinutes * 60))
                saveSchedules()
                _ = startPrompt("[Scheduled: \(sched.name)] \(sched.prompt)")
                return
            }
        }
    }

    // MARK: - Health & Status

    func health() -> AgentHealth {
        let size = ScreenCaptureService.shared.mainDisplayLogicalSize()
        return AgentHealth(
            hostname: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
            state: state,
            model: model,
            hasApiKey: hasApiKey,
            screenRecordingGranted: ScreenCaptureService.shared.hasPermission(),
            accessibilityGranted: InputController.shared.hasAccessibilityPermission(),
            displayWidth: size.width,
            displayHeight: size.height,
            currentPrompt: currentPrompt,
            stepCount: stepCount,
            autoApprove: autoApprove,
            maxSteps: configuredMaxSteps
        )
    }

    func statusResponse() -> AgentStatusResponse {
        AgentStatusResponse(
            state: state,
            model: model,
            currentPrompt: currentPrompt,
            stepCount: stepCount,
            maxSteps: maxSteps,
            lastSummary: lastSummary,
            logs: logs,
            activeTaskId: activeTaskId,
            pendingApproval: pendingApproval,
            tasks: Array(tasks.prefix(20)),
            schedules: schedules
        )
    }

    func appendLog(kind: LogEntryKind, title: String, detail: String? = nil) {
        let entry = AgentLogEntry(kind: kind, title: title, detail: detail)
        logs.append(entry)
        if logs.count > 120 {
            logs.removeFirst(logs.count - 120)
        }
        if let tid = activeTaskId, let idx = tasks.firstIndex(where: { $0.id == tid }) {
            tasks[idx].logs.append(entry)
            if tasks[idx].logs.count > 60 {
                tasks[idx].logs.removeFirst(tasks[idx].logs.count - 60)
            }
            tasks[idx].updatedAt = Date()
            saveTasks()
        }
    }

    private func appendMessage(role: String, text: String, taskId: UUID) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[idx].messages.append(TaskMessage(role: role, text: text))
        tasks[idx].updatedAt = Date()
        saveTasks()
    }

    private func setTaskState(_ newState: AgentRunState, taskId: UUID, summary: String? = nil) {
        self.state = newState
        if let idx = tasks.firstIndex(where: { $0.id == taskId }) {
            tasks[idx].state = newState
            tasks[idx].updatedAt = Date()
            if let summary {
                tasks[idx].lastSummary = summary
            }
            saveTasks()
        }
    }

    // MARK: - Approvals (Sentinel Guardrail)

    func resolveApproval(id: UUID, approved: Bool, note: String? = nil) -> SimpleResponse {
        guard let pending = pendingApproval, pending.id == id else {
            return SimpleResponse(ok: false, message: "No matching pending approval.")
        }
        pendingApproval = nil
        if let tid = activeTaskId {
            setTaskState(.running, taskId: tid)
        } else {
            state = .running
        }
        appendLog(
            kind: .info,
            title: approved ? "Approved: \(pending.title)" : "Denied: \(pending.title)",
            detail: note
        )
        let cont = approvalContinuation
        approvalContinuation = nil
        cont?.resume(returning: (approved, note))
        return SimpleResponse(ok: true, message: approved ? "Approved" : "Denied")
    }

    private func waitForApproval(title: String, detail: String, toolName: String, taskId: UUID) async -> (approved: Bool, note: String?) {
        if autoApprove {
            appendLog(kind: .info, title: "Auto-approved: \(title)", detail: detail)
            return (true, "Auto-approved by user settings.")
        }
        let req = PendingApproval(title: title, detail: detail, toolName: toolName)
        self.pendingApproval = req
        setTaskState(.awaitingApproval, taskId: taskId)
        appendLog(kind: .info, title: "Awaiting approval: \(title)", detail: detail)

        return await withCheckedContinuation { continuation in
            self.approvalContinuation = continuation
        }
    }

    // MARK: - Start / Follow-up / Stop

    func stop() {
        guard state == .running || state == .awaitingApproval else { return }
        state = .stopping
        if let cont = approvalContinuation {
            approvalContinuation = nil
            pendingApproval = nil
            cont.resume(returning: (false, "Stopped by user"))
        }
        activeTask?.cancel()
        activeTask = nil
        appendLog(kind: .info, title: "Task stopped by user")
        if let tid = activeTaskId {
            setTaskState(.idle, taskId: tid)
        } else {
            state = .idle
        }
    }

    func startPrompt(_ prompt: String, modelOverride: String? = nil, maxStepsOverride: Int? = nil) -> SimpleResponse {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return SimpleResponse(ok: false, message: "Prompt cannot be empty.")
        }
        let key = effectiveApiKey
        guard !key.isEmpty else {
            appendLog(kind: .error, title: "Missing Gemini API key", detail: "Set your Gemini API key in Settings.")
            return SimpleResponse(ok: false, message: "Gemini API key is not configured on this Mac.")
        }

        cancelActiveTaskSilently()

        let runModel = (modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? modelOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
            : self.model
        let stepsLimit = GhostMacDefaults.clampMaxSteps(maxStepsOverride ?? configuredMaxSteps)

        let taskRecord = GhostMacTaskRecord(
            title: trimmedPrompt,
            state: .running,
            model: runModel,
            messages: [TaskMessage(role: "user", text: trimmedPrompt)]
        )
        self.tasks.insert(taskRecord, at: 0)
        if self.tasks.count > 25 {
            self.tasks = Array(self.tasks.prefix(25))
        }
        saveTasks()

        self.model = runModel
        self.activeTaskId = taskRecord.id
        self.currentPrompt = trimmedPrompt
        self.stepCount = 0
        self.maxSteps = stepsLimit
        self.lastSummary = nil
        self.logs = []
        self.state = .running

        appendLog(kind: .info, title: "Starting \(runModel)", detail: trimmedPrompt)

        let tid = taskRecord.id
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.runLoop(taskId: tid, prompt: trimmedPrompt, isFollowUp: false, model: runModel, apiKey: key, maxSteps: stepsLimit)
        }

        return SimpleResponse(ok: true, message: "Started task on \(runModel)")
    }

    func continueTask(taskId: UUID?, message: String, maxStepsOverride: Int? = nil) -> SimpleResponse {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SimpleResponse(ok: false, message: "Message cannot be empty.")
        }
        let targetId = taskId ?? activeTaskId ?? tasks.first?.id
        guard let tid = targetId, let idx = tasks.firstIndex(where: { $0.id == tid }) else {
            return startPrompt(trimmed, maxStepsOverride: maxStepsOverride)
        }
        let key = effectiveApiKey
        guard !key.isEmpty else {
            return SimpleResponse(ok: false, message: "Gemini API key is not configured on this Mac.")
        }

        cancelActiveTaskSilently()

        let runModel = self.model
        let stepsLimit = GhostMacDefaults.clampMaxSteps(maxStepsOverride ?? configuredMaxSteps)

        // Move task to top of inbox
        var record = tasks.remove(at: idx)
        record.messages.append(TaskMessage(role: "user", text: trimmed))
        record.state = .running
        record.updatedAt = Date()
        tasks.insert(record, at: 0)
        saveTasks()

        self.activeTaskId = tid
        self.currentPrompt = record.title
        self.stepCount = 0
        self.maxSteps = stepsLimit
        self.logs = record.logs
        self.state = .running

        appendLog(kind: .info, title: "Follow-up", detail: trimmed)

        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.runLoop(taskId: tid, prompt: trimmed, isFollowUp: true, model: runModel, apiKey: key, maxSteps: stepsLimit)
        }

        return SimpleResponse(ok: true, message: "Continuing task on \(runModel)")
    }

    private func cancelActiveTaskSilently() {
        if let cont = approvalContinuation {
            approvalContinuation = nil
            pendingApproval = nil
            cont.resume(returning: (false, "Superseded by new task"))
        }
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - Gemini Neon Agent Loop

    private func runLoop(taskId: UUID, prompt: String, isFollowUp: Bool, model: String, apiKey: String, maxSteps: Int) async {
        defer {
            if self.state == .running || self.state == .stopping || self.state == .awaitingApproval {
                self.setTaskState(.idle, taskId: taskId)
            }
            self.pendingApproval = nil
            self.activeTask = nil
        }

        var contents: [[String: Any]] = isFollowUp ? (taskHistories[taskId] ?? []) : []

        // If continuing a task whose in-memory history was cleared (e.g. after restart), seed from saved messages
        if isFollowUp && contents.isEmpty, let rec = tasks.first(where: { $0.id == taskId }) {
            let priorMessages = rec.messages.dropLast()
            for msg in priorMessages {
                contents.append([
                    "role": msg.role == "user" ? "user" : "model",
                    "parts": [["text": msg.text]]
                ])
            }
        }

        let promptText = isFollowUp
            ? "Follow-up from user: \(prompt)\n\nInspect the latest screenshot below and continue completing the user's request."
            : "User request: \(prompt)\n\nInspect the current macOS screen below and use the provided tools to complete the user's request. When done, reply with a concise summary."

        var userParts: [[String: Any]] = [["text": promptText]]

        if let jpeg = try? await ScreenCaptureService.shared.captureJPEG(maxWidth: 1280, quality: 0.72) {
            userParts.append([
                "inlineData": [
                    "mimeType": "image/jpeg",
                    "data": jpeg.base64EncodedString()
                ]
            ])
        } else {
            appendLog(kind: .info, title: "Screenshot unavailable", detail: "Screen Recording permission not granted; GUI vision unavailable until enabled.")
        }

        contents.append([
            "role": "user",
            "parts": userParts
        ])

        var autoContinueCount = 0

        for step in 1...maxSteps {
            if Task.isCancelled { return }
            self.stepCount = step

            do {
                let responseJSON = try await GeminiAPIClient.generateContent(model: model, apiKey: apiKey, contents: contents)
                if Task.isCancelled { return }

                guard let candidates = responseJSON["candidates"] as? [[String: Any]],
                      let firstCandidate = candidates.first else {
                    let blockReason = (responseJSON["promptFeedback"] as? [String: Any])?["blockReason"] as? String
                    let errMsg = GeminiAPIClient.extractErrorMessage(from: responseJSON)
                        ?? blockReason.map { "Blocked by model: \($0)" }
                        ?? "No candidates returned from \(model)."
                    appendLog(kind: .error, title: "Model error", detail: errMsg)
                    setTaskState(.error, taskId: taskId)
                    return
                }

                let finishReason = (firstCandidate["finishReason"] as? String) ?? "UNKNOWN"
                guard let modelContent = firstCandidate["content"] as? [String: Any],
                      let parts = modelContent["parts"] as? [[String: Any]],
                      !parts.isEmpty else {
                    appendLog(kind: .info, title: "Retrying step \(step)", detail: "Empty parts (finishReason=\(finishReason))")
                    contents.append([
                        "role": "user",
                        "parts": [["text": "Your previous response contained no output (finishReason: \(finishReason)). Please either invoke one of the available tools with valid arguments or reply with a concise final summary."]]
                    ])
                    continue
                }

                // Append raw model content verbatim to preserve thoughtSignature and tool calls
                contents.append(modelContent)

                var functionCalls: [(name: String, args: [String: Any])] = []
                var textChunks: [String] = []

                for part in parts {
                    if let text = part["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let isThought = (part["thought"] as? Bool) == true
                        if isThought {
                            appendLog(kind: .thought, title: "Thinking", detail: String(text.prefix(240)))
                        } else {
                            textChunks.append(text)
                        }
                    }
                    if let fc = part["functionCall"] as? [String: Any],
                       let name = fc["name"] as? String {
                        let args = fc["args"] as? [String: Any] ?? [:]
                        functionCalls.append((name: name, args: args))
                    }
                }

                if functionCalls.isEmpty {
                    let summary = textChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if autoContinueCount < 3 && Self.looksLikeIncompleteUpdate(summary) {
                        autoContinueCount += 1
                        appendLog(kind: .info, title: "Auto-continuing", detail: "Model paused mid-task; nudging to keep going.")
                        contents.append([
                            "role": "user",
                            "parts": [["text": "Keep going autonomously—do not pause to ask or narrate. Call the next tool to finish the goal, call wait(2) if a page is still loading, or call request_approval if you genuinely need the user to sign in, enter 2FA, or approve a risky action."]]
                        ])
                        continue
                    }
                    let finalSummary = summary.isEmpty ? "Completed." : summary
                    self.lastSummary = finalSummary
                    appendMessage(role: "assistant", text: finalSummary, taskId: taskId)
                    appendLog(kind: .result, title: "Completed", detail: finalSummary)
                    pruneOldScreenshots(in: &contents, keepLast: 2)
                    taskHistories[taskId] = contents
                    setTaskState(.idle, taskId: taskId, summary: finalSummary)
                    return
                }

                if !textChunks.isEmpty {
                    appendLog(kind: .thought, title: "Step \(step)", detail: textChunks.joined(separator: " "))
                }

                var responseParts: [[String: Any]] = []
                for call in functionCalls {
                    if Task.isCancelled { return }

                    // Sentinel Guardrail: explicit request_approval tool OR risky shell command
                    if call.name == "request_approval" {
                        let title = (call.args["title"] as? String) ?? "Approval required"
                        let reason = (call.args["reason"] as? String) ?? "Gemini Neon is requesting confirmation before proceeding."
                        let decision = await waitForApproval(title: title, detail: reason, toolName: call.name, taskId: taskId)
                        if Task.isCancelled { return }
                        responseParts.append([
                            "functionResponse": [
                                "name": call.name,
                                "response": [
                                    "approved": decision.approved,
                                    "note": decision.note ?? (decision.approved ? "User approved." : "User denied.")
                                ]
                            ]
                        ])
                        continue
                    }

                    if call.name == "type_secret", let secretKey = call.args["key"] as? String {
                        let decision = await waitForApproval(
                            title: "Type secret '\(secretKey)'",
                            detail: "GhostMacAgent will type the value of '\(secretKey)' from ~/.ghostmac/secrets.json into the focused field.",
                            toolName: "type_secret",
                            taskId: taskId
                        )
                        if Task.isCancelled { return }
                        if !decision.approved {
                            responseParts.append([
                                "functionResponse": [
                                    "name": call.name,
                                    "response": ["ok": false, "error": "User denied typing secret '\(secretKey)'."]
                                ]
                            ])
                            continue
                        }
                    }

                    if call.name == "run_shell", let cmd = call.args["command"] as? String, Self.isRiskyShellCommand(cmd) {
                        let decision = await waitForApproval(
                            title: "Approve shell command",
                            detail: cmd,
                            toolName: "run_shell",
                            taskId: taskId
                        )
                        if Task.isCancelled { return }
                        if !decision.approved {
                            responseParts.append([
                                "functionResponse": [
                                    "name": call.name,
                                    "response": ["ok": false, "error": "User denied this command. Do not retry it without asking."]
                                ]
                            ])
                            continue
                        }
                    }

                    let argSummary = GeminiAPIClient.formatArgs(call.args)
                    appendLog(kind: .action, title: call.name, detail: argSummary)

                    let toolResult = await executeTool(name: call.name, args: call.args)
                    responseParts.append([
                        "functionResponse": [
                            "name": call.name,
                            "response": toolResult
                        ]
                    ])
                }

                let hasGUIAction = functionCalls.contains { $0.name != "run_shell" && $0.name != "request_approval" }
                try? await Task.sleep(nanoseconds: hasGUIAction ? 600_000_000 : 250_000_000)
                if Task.isCancelled { return }

                if let jpeg = try? await ScreenCaptureService.shared.captureJPEG(maxWidth: 1280, quality: 0.70) {
                    responseParts.append([
                        "inlineData": [
                            "mimeType": "image/jpeg",
                            "data": jpeg.base64EncodedString()
                        ]
                    ])
                }

                contents.append([
                    "role": "user",
                    "parts": responseParts
                ])

                pruneOldScreenshots(in: &contents, keepLast: 3)
                taskHistories[taskId] = contents

            } catch is CancellationError {
                return
            } catch {
                appendLog(kind: .error, title: "Request failed", detail: error.localizedDescription)
                setTaskState(.error, taskId: taskId)
                return
            }
        }

        let limitMsg = "Reached step limit (\(maxSteps)). Reply with a follow-up if you want me to continue."
        appendLog(kind: .info, title: "Reached max steps (\(maxSteps))", detail: limitMsg)
        appendMessage(role: "assistant", text: limitMsg, taskId: taskId)
        self.lastSummary = limitMsg
        taskHistories[taskId] = contents
        setTaskState(.idle, taskId: taskId, summary: limitMsg)
    }

    private nonisolated static func looksLikeIncompleteUpdate(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.isEmpty { return true }
        let markers = [
            "would you like me to", "should i continue", "shall i continue",
            "should i proceed", "let me know if you want me to", "let me know when",
            "next, i will", "next i will", "i will now ", "i'll now ",
            "waiting for the page", "still loading", "once it loads",
            "click continue", "type continue"
        ]
        return markers.contains { lower.contains($0) }
    }

    private nonisolated static func isRiskyShellCommand(_ cmd: String) -> Bool {
        let lower = cmd.lowercased()
        let patterns = [
            "rm -rf", "rm -fr", "sudo ", "shutdown", "reboot", "diskutil erase",
            "mkfs", "dd if=", "killall ", "launchctl unload", "launchctl bootout",
            "osascript", "curl -x post", "curl -x delete", "curl --request post"
        ]
        return patterns.contains { lower.contains($0) }
    }

    private func pruneOldScreenshots(in contents: inout [[String: Any]], keepLast: Int) {
        var imageIndices: [Int] = []
        for idx in contents.indices {
            if let parts = contents[idx]["parts"] as? [[String: Any]],
               parts.contains(where: { $0["inlineData"] != nil }) {
                imageIndices.append(idx)
            }
        }
        guard imageIndices.count > keepLast else { return }
        let toStrip = imageIndices.dropLast(keepLast)
        for idx in toStrip {
            if var parts = contents[idx]["parts"] as? [[String: Any]] {
                parts.removeAll(where: { $0["inlineData"] != nil })
                if parts.isEmpty {
                    parts = [["text": "[previous screenshot omitted]"]]
                }
                contents[idx]["parts"] = parts
            }
        }
    }

    private func executeTool(name: String, args: [String: Any]) async -> [String: Any] {
        await Task.detached(priority: .userInitiated) {
            do {
                switch name {
                case "click_at":
                    let x = GeminiAPIClient.doubleArg(args["x"]) ?? 500
                    let y = GeminiAPIClient.doubleArg(args["y"]) ?? 500
                    let button = (args["button"] as? String) ?? "left"
                    let clicks = GeminiAPIClient.intArg(args["click_count"]) ?? 1
                    try InputController.shared.clickAt(normX: x, normY: y, button: button, clickCount: clicks)
                    return ["ok": true, "message": "Clicked \(button) (\(clicks)x) at (\(Int(x)), \(Int(y)))"]

                case "move_mouse":
                    let x = GeminiAPIClient.doubleArg(args["x"]) ?? 500
                    let y = GeminiAPIClient.doubleArg(args["y"]) ?? 500
                    try InputController.shared.moveMouse(normX: x, normY: y)
                    return ["ok": true, "message": "Moved mouse to (\(Int(x)), \(Int(y)))"]

                case "drag_and_drop":
                    let fx = GeminiAPIClient.doubleArg(args["from_x"]) ?? 0
                    let fy = GeminiAPIClient.doubleArg(args["from_y"]) ?? 0
                    let tx = GeminiAPIClient.doubleArg(args["to_x"]) ?? 0
                    let ty = GeminiAPIClient.doubleArg(args["to_y"]) ?? 0
                    try InputController.shared.dragAndDrop(fromX: fx, fromY: fy, toX: tx, toY: ty)
                    return ["ok": true, "message": "Dragged from (\(Int(fx)), \(Int(fy))) to (\(Int(tx)), \(Int(ty)))"]

                case "type_text":
                    let text = (args["text"] as? String) ?? ""
                    let pressEnter = (args["press_enter"] as? Bool) ?? false
                    try InputController.shared.typeText(text, pressEnter: pressEnter)
                    return ["ok": true, "message": "Typed text (\(text.count) chars, enter=\(pressEnter))"]

                case "press_key":
                    let keys = (args["keys"] as? [String]) ?? []
                    try InputController.shared.pressKey(keys: keys)
                    return ["ok": true, "message": "Pressed \(keys.joined(separator: "+"))"]

                case "scroll":
                    let x = GeminiAPIClient.doubleArg(args["x"]) ?? 500
                    let y = GeminiAPIClient.doubleArg(args["y"]) ?? 500
                    let dx = Int32(GeminiAPIClient.intArg(args["delta_x"]) ?? 0)
                    let dy = Int32(GeminiAPIClient.intArg(args["delta_y"]) ?? -3)
                    try InputController.shared.scroll(normX: x, normY: y, deltaX: dx, deltaY: dy)
                    return ["ok": true, "message": "Scrolled (\(dx), \(dy)) at (\(Int(x)), \(Int(y)))"]

                case "open_app":
                    let appName = (args["name"] as? String) ?? ""
                    let msg = try InputController.shared.openApp(appName)
                    return ["ok": true, "message": msg]

                case "run_shell":
                    let cmd = (args["command"] as? String) ?? ""
                    let res = InputController.shared.runShell(cmd)
                    let out = res.output.isEmpty ? "(no output)" : res.output
                    return ["ok": res.exitCode == 0, "exitCode": Int(res.exitCode), "output": out]

                case "wait":
                    let seconds = max(0.2, min(10.0, GeminiAPIClient.doubleArg(args["seconds"]) ?? 1.0))
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    return ["ok": true, "message": "Waited \(seconds)s"]

                case "screenshot":
                    return ["ok": true, "message": "Captured fresh screenshot"]

                case "remember":
                    let fact = (args["fact"] as? String) ?? ""
                    let msg = AgentBrainStore.shared.appendMemory(fact)
                    return ["ok": true, "message": msg]

                case "read_skill":
                    let skillName = (args["name"] as? String) ?? ""
                    if let content = AgentBrainStore.shared.readSkill(name: skillName) {
                        return ["ok": true, "name": skillName, "content": content]
                    }
                    return ["ok": false, "error": "Skill '\(skillName)' not found in ~/.ghostmac/skills/"]

                case "save_skill":
                    let skillName = (args["name"] as? String) ?? ""
                    let content = (args["content"] as? String) ?? ""
                    let msg = AgentBrainStore.shared.saveSkill(name: skillName, content: content)
                    return ["ok": true, "message": msg]

                case "type_secret":
                    let key = (args["key"] as? String) ?? ""
                    let pressEnter = (args["press_enter"] as? Bool) ?? false
                    guard let secretVal = AgentBrainStore.shared.secretValue(forKey: key), !secretVal.isEmpty else {
                        return ["ok": false, "error": "Secret key '\(key)' not found in ~/.ghostmac/secrets.json"]
                    }
                    try InputController.shared.typeText(secretVal, pressEnter: pressEnter)
                    return ["ok": true, "message": "Typed secret '\(key)' (enter=\(pressEnter))"]

                default:
                    return ["ok": false, "error": "Unknown tool: \(name)"]
                }
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }
        }.value
    }
}
