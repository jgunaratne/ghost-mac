import Foundation
import GhostMacShared

struct AgentConfigFile: Codable {
    var apiKey: String
    var model: String
    var autoApprove: Bool?
}

@MainActor
final class GeminiNeonAgent: ObservableObject {
    static let shared = GeminiNeonAgent()

    @Published var state: AgentRunState = .idle
    @Published var model: String = StudioControlDefaults.defaultModel
    @Published var apiKey: String = ""
    @Published var autoApprove: Bool = false
    @Published var currentPrompt: String? = nil
    @Published var stepCount: Int = 0
    @Published var maxSteps: Int = StudioControlDefaults.defaultMaxSteps
    @Published var lastSummary: String? = nil
    @Published var logs: [AgentLogEntry] = []

    // Muse-style features: Task Inbox, Sentinel Approvals, Recurring Schedules
    @Published var activeTaskId: UUID? = nil
    @Published var tasks: [StudioTaskRecord] = []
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
        let dir = StudioControlDefaults.configDirPath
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
        }
    }

    func saveConfig(apiKey: String? = nil, model: String? = nil, autoApprove: Bool? = nil) {
        if let key = apiKey {
            self.apiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let m = model, !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.model = m.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let auto = autoApprove {
            self.autoApprove = auto
        }
        let cfg = AgentConfigFile(apiKey: self.apiKey, model: self.model, autoApprove: self.autoApprove)
        if let data = try? JSONEncoder().encode(cfg) {
            try? data.write(to: URL(fileURLWithPath: configFilePath), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFilePath)
        }
        appendLog(kind: .info, title: "Configuration updated", detail: "Model: \(self.model) • Auto-Approve: \(self.autoApprove ? "On" : "Off")")
    }

    // MARK: - Persistent Tasks & Schedules

    private func loadTasks() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: tasksFilePath)),
              var loaded = try? jsonDecoder.decode([StudioTaskRecord].self, from: data) else {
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
            autoApprove: autoApprove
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
        let stepsLimit = max(1, min(100, maxStepsOverride ?? StudioControlDefaults.defaultMaxSteps))

        let taskRecord = StudioTaskRecord(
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

    func continueTask(taskId: UUID?, message: String) -> SimpleResponse {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SimpleResponse(ok: false, message: "Message cannot be empty.")
        }
        let targetId = taskId ?? activeTaskId ?? tasks.first?.id
        guard let tid = targetId, let idx = tasks.firstIndex(where: { $0.id == tid }) else {
            return startPrompt(trimmed)
        }
        let key = effectiveApiKey
        guard !key.isEmpty else {
            return SimpleResponse(ok: false, message: "Gemini API key is not configured on this Mac.")
        }

        cancelActiveTaskSilently()

        let runModel = self.model
        let stepsLimit = StudioControlDefaults.defaultMaxSteps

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
                let responseJSON = try await callGemini(model: model, apiKey: apiKey, contents: contents)
                if Task.isCancelled { return }

                guard let candidates = responseJSON["candidates"] as? [[String: Any]],
                      let firstCandidate = candidates.first else {
                    let blockReason = (responseJSON["promptFeedback"] as? [String: Any])?["blockReason"] as? String
                    let errMsg = extractErrorMessage(from: responseJSON)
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

                    let argSummary = Self.formatArgs(call.args)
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
                    let x = Self.doubleArg(args["x"]) ?? 500
                    let y = Self.doubleArg(args["y"]) ?? 500
                    let button = (args["button"] as? String) ?? "left"
                    let clicks = Self.intArg(args["click_count"]) ?? 1
                    try InputController.shared.clickAt(normX: x, normY: y, button: button, clickCount: clicks)
                    return ["ok": true, "message": "Clicked \(button) (\(clicks)x) at (\(Int(x)), \(Int(y)))"]

                case "move_mouse":
                    let x = Self.doubleArg(args["x"]) ?? 500
                    let y = Self.doubleArg(args["y"]) ?? 500
                    try InputController.shared.moveMouse(normX: x, normY: y)
                    return ["ok": true, "message": "Moved mouse to (\(Int(x)), \(Int(y)))"]

                case "drag_and_drop":
                    let fx = Self.doubleArg(args["from_x"]) ?? 0
                    let fy = Self.doubleArg(args["from_y"]) ?? 0
                    let tx = Self.doubleArg(args["to_x"]) ?? 0
                    let ty = Self.doubleArg(args["to_y"]) ?? 0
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
                    let x = Self.doubleArg(args["x"]) ?? 500
                    let y = Self.doubleArg(args["y"]) ?? 500
                    let dx = Int32(Self.intArg(args["delta_x"]) ?? 0)
                    let dy = Int32(Self.intArg(args["delta_y"]) ?? -3)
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
                    let seconds = max(0.2, min(10.0, Self.doubleArg(args["seconds"]) ?? 1.0))
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    return ["ok": true, "message": "Waited \(seconds)s"]

                case "screenshot":
                    return ["ok": true, "message": "Captured fresh screenshot"]

                default:
                    return ["ok": false, "error": "Unknown tool: \(name)"]
                }
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }
        }.value
    }

    private func callGemini(model: String, apiKey: String, contents: [[String: Any]]) async throws -> [String: Any] {
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent?key=\(apiKey)") else {
            throw NSError(domain: "GhostMacAgent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini endpoint URL"])
        }

        let systemText = """
        You are Gemini Neon, a fully autonomous personal AI agent controlling a macOS computer on behalf of the user.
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

        var generationConfig: [String: Any] = [
            "temperature": 0.2,
            "maxOutputTokens": 4096
        ]
        if model.hasPrefix("gemini-4") || model.hasPrefix("gemini-3") {
            generationConfig["thinkingConfig"] = [
                "thinkingLevel": "low"
            ]
        }

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemText]]
            ],
            "contents": contents,
            "tools": [
                ["functionDeclarations": Self.toolDeclarations]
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

    private func extractErrorMessage(from json: [String: Any]) -> String? {
        if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
            return msg
        }
        return nil
    }

    private nonisolated static func doubleArg(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private nonisolated static func intArg(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d.rounded()) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private nonisolated static func formatArgs(_ args: [String: Any]) -> String {
        let pairs = args.keys.sorted().map { k -> String in
            let v = args[k] ?? ""
            let s = "\(v)"
            return "\(k)=\(s.count > 60 ? String(s.prefix(60)) + "…" : s)"
        }
        return pairs.joined(separator: ", ")
    }

    private static let toolDeclarations: [[String: Any]] = [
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
        ]
    ]
}
