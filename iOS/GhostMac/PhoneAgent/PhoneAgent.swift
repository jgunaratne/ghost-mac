import Foundation
import GhostMacShared

/// Runs one task at a time: look at the screen, ask Gemini what to do, do it, repeat.
@MainActor
final class PhoneAgent {
    private struct Settings: Codable {
        var model = GhostMacDefaults.defaultModel
        var autoApprove = false
        var maxSteps = 60
    }

    let device = PhoneDevice()
    private(set) var lastScreenshot: Data?
    private(set) var shouldExit = false

    private var settings = Settings()
    private var state: AgentRunState = .idle
    private var stepCount = 0
    private var maxSteps = 60
    private var tasks: [GhostMacTaskRecord] = []
    private var activeTaskID: UUID?
    private var pendingApproval: PendingApproval?
    private var approval: CheckedContinuation<(approved: Bool, note: String?), Never>?
    private var histories: [UUID: [[String: Any]]] = [:]
    private var run: Task<Void, Never>?
    private var awaitingStatusPickup = false
    private var exitTask: Task<Void, Never>?

    private let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

    init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: folder.appendingPathComponent("settings.json")),
           let saved = try? JSONDecoder().decode(Settings.self, from: data) {
            settings = saved
        }
        if let data = try? Data(contentsOf: folder.appendingPathComponent("tasks.json")),
           let saved = try? JSONDecoder().decode([GhostMacTaskRecord].self, from: data) {
            tasks = saved.map { task in
                var task = task
                if task.state != .error { task.state = .idle }
                return task
            }
            activeTaskID = tasks.first?.id
        }
    }

    // MARK: - Requests from GhostMac

    func health() -> AgentHealth {
        AgentHealth(
            hostname: "This iPhone", state: state, model: settings.model, hasApiKey: !PhoneAgentLink.apiKey.isEmpty,
            screenRecordingGranted: true, accessibilityGranted: true,
            displayWidth: Int(device.screenSize.width), displayHeight: Int(device.screenSize.height),
            currentPrompt: activeTask?.title, stepCount: stepCount,
            autoApprove: settings.autoApprove, maxSteps: settings.maxSteps, provider: .gemini
        )
    }

    func status(compact: Bool = false, requestedTaskID: UUID? = nil) -> AgentStatusResponse {
        if awaitingStatusPickup, state != .running, state != .awaitingApproval {
            awaitingStatusPickup = false
            scheduleExit(after: 0.8)
        }
        if compact {
            let targetID = requestedTaskID ?? activeTaskID
            return AgentStatusResponse(
                state: state, model: settings.model, currentPrompt: activeTask?.title, stepCount: stepCount, maxSteps: maxSteps,
                lastSummary: activeTask?.lastSummary, logs: activeTask?.logs ?? [], activeTaskId: activeTaskID,
                pendingApproval: pendingApproval, tasks: tasks.map { $0.summaryCopy() }, provider: .gemini,
                selectedTask: targetID.flatMap { taskRecord(id: $0) },
                promptTokens: activeTask?.estimatedTokens, contextLimit: activeTask?.contextLimit
            )
        }
        return AgentStatusResponse(
            state: state, model: settings.model, currentPrompt: activeTask?.title, stepCount: stepCount, maxSteps: maxSteps,
            lastSummary: activeTask?.lastSummary, logs: activeTask?.logs ?? [], activeTaskId: activeTaskID,
            pendingApproval: pendingApproval, tasks: tasks, provider: .gemini,
            selectedTask: nil,
            promptTokens: activeTask?.estimatedTokens, contextLimit: activeTask?.contextLimit
        )
    }

    func taskRecord(id: UUID) -> GhostMacTaskRecord? {
        guard var record = tasks.first(where: { $0.id == id }) else { return nil }
        record.isSummaryOnly = false
        record.messageCount = record.messages.count
        record.logCount = record.logs.count
        return record
    }

    func deleteTask(id: UUID) -> SimpleResponse {
        if activeTaskID == id && (state == .running || state == .awaitingApproval) {
            return SimpleResponse(ok: false, message: "Stop this chat before deleting it.")
        }
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            return SimpleResponse(ok: false, message: "Chat not found.")
        }
        tasks.remove(at: index)
        histories[id] = nil
        if activeTaskID == id {
            activeTaskID = tasks.first?.id
            stepCount = 0
        }
        saveTasks()
        return SimpleResponse(ok: true, message: "Deleted chat.")
    }

    func renameTask(id: UUID, title: String) -> SimpleResponse {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return SimpleResponse(ok: false, message: "Title cannot be empty.") }
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            return SimpleResponse(ok: false, message: "Chat not found.")
        }
        tasks[index].title = String(cleaned.prefix(120))
        tasks[index].updatedAt = Date()
        saveTasks()
        return SimpleResponse(ok: true, message: "Renamed chat.")
    }

    func compactTask(id: UUID?) async -> SimpleResponse {
        guard state != .running && state != .awaitingApproval else {
            return SimpleResponse(ok: false, message: "Stop the running chat before compacting.")
        }
        guard let targetID = id ?? activeTaskID ?? tasks.first?.id,
              let index = tasks.firstIndex(where: { $0.id == targetID }) else {
            return SimpleResponse(ok: false, message: "No chat selected.")
        }
        let key = PhoneAgentLink.apiKey
        guard !key.isEmpty else { return SimpleResponse(ok: false, message: "Add your Gemini API key in Settings first.") }
        let record = tasks[index]
        let transcript: String
        if let stored = histories[targetID], !stored.isEmpty {
            transcript = ContextManager.renderTranscriptForSummary(stored, provider: .gemini)
        } else {
            let start = min(record.summarizedMessageCount ?? 0, record.messages.count)
            transcript = ContextManager.renderMessagesForSummary(Array(record.messages[start...]))
        }
        guard transcript.count >= 250 || (histories[targetID]?.count ?? 0) > 4 else {
            return SimpleResponse(ok: true, message: "Chat context is already compact.")
        }
        let prompt = ContextManager.buildSummarizationPrompt(existingSummary: record.contextSummary, transcript: transcript)
        do {
            let summary = try await PhoneGemini.summarize(model: settings.model, apiKey: key, prompt: prompt)
            let compacted = ContextManager.applyCompaction(summary: summary, keptTail: [], provider: .gemini)
            let est = ContextManager.estimateTokens(in: compacted, provider: .gemini)
            let limit = ContextManager.defaultGeminiContextBudget
            histories[targetID] = compacted
            update(targetID) { task in
                task.contextSummary = summary
                task.summarizedMessageCount = task.messages.count
                task.estimatedTokens = est
                task.contextLimit = limit
            }
            return SimpleResponse(ok: true, message: "Compacted to ~\(ContextManager.formatTokenCount(est)) tokens.")
        } catch {
            return SimpleResponse(ok: false, message: "Compaction failed: \(error.localizedDescription)")
        }
    }

    func configure(_ update: ConfigUpdateRequest) {
        if let model = update.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty { settings.model = model }
        if let autoApprove = update.autoApprove { settings.autoApprove = autoApprove }
        if let steps = update.maxSteps { settings.maxSteps = GhostMacDefaults.clampMaxSteps(steps) }
        save(settings, as: "settings.json")
    }

    func start(prompt: String, taskID: UUID?, model: String?, maxSteps limit: Int?) -> SimpleResponse {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return SimpleResponse(ok: false, message: "Prompt cannot be empty.") }
        guard state != .running && state != .awaitingApproval else {
            return SimpleResponse(ok: false, message: "A chat is currently running. Stop it before starting or switching chats.")
        }
        let key = PhoneAgentLink.apiKey
        guard !key.isEmpty else { return SimpleResponse(ok: false, message: "Add your Gemini API key in Settings first.") }

        cancelExit()
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty { settings.model = model }
        maxSteps = GhostMacDefaults.clampMaxSteps(limit ?? settings.maxSteps)
        stepCount = 0
        state = .running

        let message = TaskMessage(role: "user", text: text)
        var record: GhostMacTaskRecord
        let isFollowUp: Bool
        if let taskID, let index = tasks.firstIndex(where: { $0.id == taskID }) {
            record = tasks.remove(at: index)
            record.messages.append(message)
            isFollowUp = true
        } else {
            record = GhostMacTaskRecord(title: text, model: settings.model, messages: [message])
            isFollowUp = false
        }
        record.state = .running
        record.updatedAt = Date()
        tasks.insert(record, at: 0)
        for dropped in tasks.dropFirst(25) { histories[dropped.id] = nil }
        tasks = Array(tasks.prefix(25))
        activeTaskID = record.id
        saveTasks()

        let id = record.id
        let model = settings.model
        let steps = maxSteps
        run = Task { [weak self] in
            await self?.work(on: id, prompt: text, isFollowUp: isFollowUp, model: model, key: key, limit: steps)
        }
        return SimpleResponse(ok: true, message: "Started on this iPhone")
    }

    func stop() {
        guard state == .running || state == .awaitingApproval else { return }
        log(.info, "Stopped by you")
        cancelRun()
        finish(.idle, summary: nil, id: activeTaskID)
    }

    func resolve(_ decision: ApprovalDecisionRequest) -> SimpleResponse {
        guard let pending = pendingApproval, pending.id == decision.approvalId, let approval else {
            return SimpleResponse(ok: false, message: "That request is no longer waiting.")
        }
        pendingApproval = nil
        self.approval = nil
        setState(.running)
        log(.info, (decision.approved ? "Approved: " : "Denied: ") + pending.title)
        approval.resume(returning: (decision.approved, decision.note))
        return SimpleResponse(ok: true, message: decision.approved ? "Approved" : "Denied")
    }

    // MARK: - Agent loop

    private func work(on id: UUID, prompt: String, isFollowUp: Bool, model: String, key: String, limit: Int) async {
        var contents = isFollowUp ? (histories[id] ?? priorMessages(of: id)) : []
        var turnStartIndex = contents.count
        var actionRecap: [String] = []
        let ctxLimit = ContextManager.defaultGeminiContextBudget
        // Let GhostMac receive its reply before it goes to the background.
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard !Task.isCancelled else { return }
        if isFollowUp { device.returnToWork() } else { device.goHome() }
        await pause(1.3)

        contents.append(turn(text: (isFollowUp ? "Follow-up from the user: " : "The user's request: ") + prompt + "\n\nThis is the phone's screen now."))
        var lastPromptTokens = ContextManager.estimateTokens(in: contents, provider: .gemini)
        update(id) { $0.estimatedTokens = lastPromptTokens; $0.contextLimit = ctxLimit }

        for step in 1...limit {
            await waitWhileGhostMacIsOpen()
            guard !Task.isCancelled else { return }
            stepCount = step
            if ContextManager.shouldCompact(promptTokens: lastPromptTokens, limit: ctxLimit, historyCount: contents.count) {
                if await compactInPlace(id: id, contents: &contents, model: model, key: key, aggressive: false) {
                    turnStartIndex = min(2, contents.count)
                    lastPromptTokens = ContextManager.estimateTokens(in: contents, provider: .gemini)
                    update(id) { $0.estimatedTokens = lastPromptTokens; $0.contextLimit = ctxLimit }
                }
            }
            do {
                let json: [String: Any]
                do {
                    json = try await askGemini(model: model, key: key, contents: contents)
                } catch let firstError where ContextManager.isContextLengthError(firstError) && contents.count >= 4 {
                    guard await compactInPlace(id: id, contents: &contents, model: model, key: key, aggressive: true) else { throw firstError }
                    turnStartIndex = min(2, contents.count)
                    lastPromptTokens = ContextManager.estimateTokens(in: contents, provider: .gemini)
                    json = try await askGemini(model: model, key: key, contents: contents)
                }
                guard !Task.isCancelled else { return }
                if let pt = ((json["usageMetadata"] as? [String: Any])?["promptTokenCount"] as? NSNumber)?.intValue {
                    lastPromptTokens = pt
                    update(id) { $0.estimatedTokens = pt; $0.contextLimit = ctxLimit }
                }
                guard let candidate = (json["candidates"] as? [[String: Any]])?.first else {
                    let reason = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String
                    throw PhoneGemini.failure(reason.map { "Gemini blocked this request: \($0)." } ?? "Gemini returned no answer.")
                }
                guard let content = candidate["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]], !parts.isEmpty else {
                    contents.append(["role": "user", "parts": [["text": "That reply was empty. Call a tool, or give your final summary."]]])
                    continue
                }
                contents.append(content)

                let text = parts.filter { ($0["thought"] as? Bool) != true }.compactMap { $0["text"] as? String }
                    .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                let calls = parts.compactMap { $0["functionCall"] as? [String: Any] }
                if calls.isEmpty {
                    let summary = text.isEmpty ? "Done." : text
                    contents = ContextManager.collapseCompletedTurn(
                        history: contents,
                        turnStartIndex: turnStartIndex,
                        userPrompt: prompt,
                        assistantSummary: summary,
                        actionRecap: actionRecap,
                        provider: .gemini
                    )
                    histories[id] = contents
                    let est = ContextManager.estimateTokens(in: contents, provider: .gemini)
                    update(id) { $0.estimatedTokens = est; $0.contextLimit = ctxLimit }
                    log(.result, "Completed", summary)
                    append(TaskMessage(role: "assistant", text: summary), to: id)
                    finish(.idle, summary: summary, id: id)
                    bringGhostMacForward()
                    return
                }
                if !text.isEmpty { log(.thought, "Step \(step)", text) }

                var replies: [[String: Any]] = []
                for call in calls {
                    await waitWhileGhostMacIsOpen()
                    guard !Task.isCancelled else { return }
                    let name = call["name"] as? String ?? ""
                    let args = call["args"] as? [String: Any] ?? [:]
                    if name == "open_app", let app = args["name"] as? String, !app.isEmpty {
                        actionRecap.append("open_app(\(app))")
                    } else if !name.isEmpty {
                        actionRecap.append(name)
                    }
                    let result = await perform(name, args)
                    guard !Task.isCancelled else { return }
                    var reply: [String: Any] = ["name": name, "response": result]
                    if let callID = call["id"] { reply["id"] = callID }
                    replies.append(["functionResponse": reply])
                }
                await pause(0.9)
                await waitWhileGhostMacIsOpen()
                guard !Task.isCancelled else { return }
                contents.append(turn(parts: replies))
                ContextManager.ageOutOldToolOutputs(in: &contents, provider: .gemini, keepRecentEntries: 10, maxOutputChars: 500)
                let pruned = ContextManager.pruneScreenshotsBatched(in: &contents, provider: .gemini, highWater: 6, keepAfterPrune: 2)
                let est = ContextManager.estimateTokens(in: contents, provider: .gemini)
                lastPromptTokens = pruned ? est : max(lastPromptTokens, est)
                update(id) { $0.estimatedTokens = lastPromptTokens; $0.contextLimit = ctxLimit }
                histories[id] = contents
            } catch {
                guard !Task.isCancelled else { return }
                log(.error, "Task failed", error.localizedDescription)
                append(TaskMessage(role: "assistant", text: "I couldn't finish: \(error.localizedDescription)"), to: id)
                finish(.error, summary: error.localizedDescription, id: id)
                bringGhostMacForward()
                return
            }
        }
        let message = "Stopped after \(limit) steps. Send a follow-up to continue."
        ContextManager.ageOutOldToolOutputs(in: &contents, provider: .gemini)
        ContextManager.pruneScreenshots(in: &contents, provider: .gemini, keepLast: 2)
        histories[id] = contents
        let est = ContextManager.estimateTokens(in: contents, provider: .gemini)
        update(id) { $0.estimatedTokens = est; $0.contextLimit = ctxLimit }
        append(TaskMessage(role: "assistant", text: message), to: id)
        finish(.idle, summary: message, id: id)
        bringGhostMacForward()
    }

    private func compactInPlace(id: UUID, contents: inout [[String: Any]], model: String, key: String, aggressive: Bool) async -> Bool {
        guard let split = ContextManager.findSafeSplitIndex(in: contents, provider: .gemini, keepRecentEntries: aggressive ? 2 : 6),
              split >= 2, split < contents.count else { return false }
        let prefix = Array(contents[0..<split])
        var tail = Array(contents[split...])
        ContextManager.pruneScreenshots(in: &tail, provider: .gemini, keepLast: aggressive ? 1 : 2)
        let existing = tasks.first(where: { $0.id == id })?.contextSummary
        let transcript = ContextManager.renderTranscriptForSummary(prefix, provider: .gemini, maxChars: aggressive ? 10_000 : 20_000)
        let prompt = ContextManager.buildSummarizationPrompt(existingSummary: existing, transcript: transcript)
        let summaryText: String
        do {
            summaryText = try await PhoneGemini.summarize(model: model, apiKey: key, prompt: prompt)
        } catch {
            guard aggressive else { return false }
            summaryText = existing ?? "Earlier steps omitted to stay within context limit."
        }
        contents = ContextManager.applyCompaction(summary: summaryText, keptTail: tail, provider: .gemini)
        histories[id] = contents
        update(id) { task in
            task.contextSummary = summaryText
            task.summarizedMessageCount = max(task.summarizedMessageCount ?? 0, max(0, task.messages.count - 1))
        }
        log(.info, "Compacted context", "Summarized \(split) earlier entries.")
        return true
    }

    /// Phones change networks often, so a dropped connection gets a second and third try.
    private func askGemini(model: String, key: String, contents: [[String: Any]]) async throws -> [String: Any] {
        for attempt in 1...2 {
            do {
                return try await PhoneGemini.generate(model: model, apiKey: key, contents: contents)
            } catch let error as URLError where error.code != .cancelled {
                log(.info, "Connection problem", "Trying again. \(error.localizedDescription)")
                await pause(Double(attempt) * 2)
                if Task.isCancelled { throw CancellationError() }
            }
        }
        return try await PhoneGemini.generate(model: model, apiKey: key, contents: contents)
    }

    private func perform(_ name: String, _ args: [String: Any]) async -> [String: Any] {
        if name == "request_approval" {
            return await askUser(title: args["title"] as? String ?? "Approval needed", reason: args["reason"] as? String ?? "")
        }
        // Typed text can be private, so only its length is logged.
        let shown = args.keys.sorted().map { $0 == "text" ? "text=(\((args[$0] as? String ?? "").count) characters)" : "\($0)=\(args[$0] ?? "")" }
        log(.action, name, shown.joined(separator: ", "))
        do {
            switch name {
            case "tap":
                try device.touch(from: point(args, "x", "y"))
            case "double_tap":
                try device.touch(from: point(args, "x", "y"), taps: 2)
            case "long_press":
                try device.touch(from: point(args, "x", "y"), hold: seconds(args, default: 1, in: 0.5...5))
            case "swipe":
                try device.touch(from: point(args, "from_x", "from_y"), to: point(args, "to_x", "to_y"), hold: 0.02, move: seconds(args, default: 0.35, in: 0.1...3))
            case "type_text":
                try device.type((args["text"] as? String ?? "") + ((args["press_return"] as? Bool) == true ? "\n" : ""))
            case "delete_text":
                let count = min(max((args["count"] as? NSNumber)?.intValue ?? 1, 1), 200)
                try device.type(String(repeating: "\u{8}", count: count))
            case "go_home":
                device.goHome()
            case "open_app":
                return ["ok": true, "message": try await device.open(app: args["name"] as? String ?? "")]
            case "open_url":
                return ["ok": true, "message": try device.open(url: args["url"] as? String ?? "")]
            case "wait":
                await pause(seconds(args, default: 1, in: 0.2...10))
            default:
                return ["ok": false, "error": "Unknown tool: \(name)"]
            }
            return ["ok": true]
        } catch {
            log(.error, name, error.localizedDescription)
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private func askUser(title: String, reason: String) async -> [String: Any] {
        if settings.autoApprove {
            log(.info, "Auto-approved: \(title)", reason)
            return ["approved": true, "note": "Approved by the user's settings."]
        }
        device.rememberFrontApp()
        setState(.awaitingApproval)
        pendingApproval = PendingApproval(title: title, detail: reason, toolName: "request_approval")
        log(.info, "Waiting for you: \(title)", reason)
        bringGhostMacForward()
        let decision = await withCheckedContinuation { approval = $0 }
        guard !Task.isCancelled else { return [:] }
        if device.isGhostMacInFront {
            try? await Task.sleep(nanoseconds: 500_000_000)
            device.returnToWork()
            await pause(1.2)
        }
        return ["approved": decision.approved, "note": decision.note ?? (decision.approved ? "The user approved. Check the screen before continuing." : "The user declined.")]
    }

    /// Opening GhostMac during a task pauses it, so there is always a way to reach Stop.
    private func waitWhileGhostMacIsOpen() async {
        guard device.isGhostMacInFront else { return }
        log(.info, "Paused", "Leave GhostMac to let the task continue.")
        while !Task.isCancelled, device.isGhostMacInFront {
            await pause(0.7)
        }
        if !Task.isCancelled {
            log(.info, "Resumed")
            await pause(0.8)
        }
    }

    // MARK: - Conversation

    private func turn(text: String) -> [String: Any] {
        turn(parts: [["text": text]])
    }

    private func turn(parts: [[String: Any]]) -> [String: Any] {
        var parts = parts
        lastScreenshot = device.screenshot()
        if let lastScreenshot {
            parts.append(["inlineData": ["mimeType": "image/jpeg", "data": lastScreenshot.base64EncodedString()]])
        }
        return ["role": "user", "parts": parts]
    }

    private func pruned(_ contents: [[String: Any]], keep: Int) -> [[String: Any]] {
        var contents = contents
        let withImages = contents.indices.filter { index in
            (contents[index]["parts"] as? [[String: Any]])?.contains { $0["inlineData"] != nil } == true
        }
        for index in withImages.dropLast(keep) {
            var parts = contents[index]["parts"] as? [[String: Any]] ?? []
            parts.removeAll { $0["inlineData"] != nil }
            contents[index]["parts"] = parts.isEmpty ? [["text": "[earlier screenshot removed]"]] : parts
        }
        return contents
    }

    private func priorMessages(of id: UUID) -> [[String: Any]] {
        guard let record = tasks.first(where: { $0.id == id }) else { return [] }
        return ContextManager.rebuildHistoryFromRecord(record, provider: .gemini, excludingLastUserMessage: true)
    }

    // MARK: - State

    private var activeTask: GhostMacTaskRecord? { tasks.first { $0.id == activeTaskID } }

    private func cancelRun() {
        run?.cancel()
        run = nil
        pendingApproval = nil
        approval?.resume(returning: (false, nil))
        approval = nil
    }

    private func bringGhostMacForward() {
        if !device.isGhostMacInFront { device.showGhostMac() }
    }

    private func finish(_ newState: AgentRunState, summary: String?, id: UUID?) {
        state = newState
        update(id) { task in
            task.state = newState
            if let summary { task.lastSummary = summary }
        }
        awaitingStatusPickup = true
        scheduleExit(after: 6.0)
    }

    private func cancelExit() {
        awaitingStatusPickup = false
        exitTask?.cancel()
        exitTask = nil
    }

    private func scheduleExit(after seconds: Double) {
        exitTask?.cancel()
        exitTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.state != .running, self.state != .awaitingApproval else { return }
            self.shouldExit = true
        }
    }

    private func setState(_ newState: AgentRunState) {
        state = newState
        update(activeTaskID) { $0.state = newState }
    }

    private func log(_ kind: LogEntryKind, _ title: String, _ detail: String? = nil) {
        update(activeTaskID) { task in
            task.logs.append(AgentLogEntry(kind: kind, title: title, detail: detail))
            task.logs = Array(task.logs.suffix(80))
        }
    }

    private func append(_ message: TaskMessage, to id: UUID) {
        update(id) { $0.messages.append(message) }
    }

    private func update(_ id: UUID?, _ change: (inout GhostMacTaskRecord) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[index])
        tasks[index].updatedAt = Date()
        saveTasks()
    }

    private func saveTasks() {
        save(tasks, as: "tasks.json")
    }

    private func save<T: Encodable>(_ value: T, as name: String) {
        try? JSONEncoder().encode(value).write(to: folder.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // MARK: - Arguments

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func point(_ args: [String: Any], _ xKey: String, _ yKey: String) throws -> CGPoint {
        func value(_ key: String) throws -> Double {
            guard let number = (args[key] as? NSNumber)?.doubleValue, (0...1000).contains(number) else {
                throw PhoneGemini.failure("'\(key)' must be a number from 0 to 1000. No action was taken.")
            }
            return number
        }
        return CGPoint(x: try value(xKey), y: try value(yKey))
    }

    private func seconds(_ args: [String: Any], default fallback: Double, in range: ClosedRange<Double>) -> Double {
        min(max((args["seconds"] as? NSNumber)?.doubleValue ?? fallback, range.lowerBound), range.upperBound)
    }
}
