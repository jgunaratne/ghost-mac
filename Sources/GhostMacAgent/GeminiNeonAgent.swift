import Foundation
import GhostMacShared

struct AgentConfigFile: Codable {
    var apiKey: String
    var model: String
    var autoApprove: Bool?
    var maxSteps: Int?
    var provider: ModelProvider?
    var lmStudioBaseURL: String?
    var lmStudioApiKey: String?
    var geminiModel: String?
    var lmStudioModel: String?
}

@MainActor
final class GeminiNeonAgent: ObservableObject {
    static let shared = GeminiNeonAgent()

    private struct StoredHistory {
        let provider: ModelProvider
        let entries: [[String: Any]]
    }

    @Published var state: AgentRunState = .idle
    @Published var provider: ModelProvider = GhostMacDefaults.defaultProvider
    @Published var model: String = GhostMacDefaults.defaultModel
    @Published var geminiModel: String = GhostMacDefaults.defaultModel
    @Published var lmStudioModel: String = GhostMacDefaults.defaultLMStudioModel
    @Published var apiKey: String = ""
    @Published var lmStudioBaseURL: String = GhostMacDefaults.defaultLMStudioBaseURL
    @Published var lmStudioApiKey: String = ""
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
    private var taskHistories: [UUID: StoredHistory] = [:]
    private var detectedContextLengths: [String: Int] = [:]
    private var dirtyTaskIds: Set<UUID> = []
    private var pendingSaveTask: Task<Void, Never>?
    private var scheduleTimer: Timer?

    private let configFilePath: String
    private let tasksFilePath: String
    private let chatsDirPath: String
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
        let chatsDir = (dir as NSString).appendingPathComponent("chats")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: chatsDir, withIntermediateDirectories: true)
        self.configFilePath = (dir as NSString).appendingPathComponent("agent-config.json")
        self.tasksFilePath = (dir as NSString).appendingPathComponent("tasks.json")
        self.chatsDirPath = chatsDir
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

    var hasLMStudioApiKey: Bool {
        !effectiveLMStudioApiKey.isEmpty
    }

    var effectiveLMStudioApiKey: String {
        let trimmed = lmStudioApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (ProcessInfo.processInfo.environment["LMSTUDIO_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isProviderConfigured: Bool {
        switch provider {
        case .gemini:
            return hasApiKey
        case .lmStudio:
            return !lmStudioBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func rememberedModel(for targetProvider: ModelProvider) -> String {
        switch targetProvider {
        case .gemini: return geminiModel
        case .lmStudio: return lmStudioModel
        }
    }

    private func recordModel(_ value: String, for targetProvider: ModelProvider) {
        switch targetProvider {
        case .gemini: geminiModel = value
        case .lmStudio: lmStudioModel = value
        }
    }

    func loadConfig() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: configFilePath)),
           let cfg = try? JSONDecoder().decode(AgentConfigFile.self, from: data) {
            self.apiKey = cfg.apiKey
            self.provider = cfg.provider ?? .gemini
            if let gm = cfg.geminiModel?.trimmingCharacters(in: .whitespacesAndNewlines), !gm.isEmpty {
                self.geminiModel = gm
            }
            if let lm = cfg.lmStudioModel?.trimmingCharacters(in: .whitespacesAndNewlines), !lm.isEmpty {
                self.lmStudioModel = lm
            }
            let savedModel = cfg.model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !savedModel.isEmpty {
                self.model = savedModel
                recordModel(savedModel, for: self.provider)
            } else {
                self.model = rememberedModel(for: self.provider)
            }
            if let base = cfg.lmStudioBaseURL, !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.lmStudioBaseURL = GhostMacURL.normalizeOpenAIBase(base)
            }
            self.lmStudioApiKey = cfg.lmStudioApiKey ?? ""
            self.autoApprove = cfg.autoApprove ?? false
            if let ms = cfg.maxSteps {
                self.configuredMaxSteps = GhostMacDefaults.clampMaxSteps(ms)
                self.maxSteps = self.configuredMaxSteps
            }
        }
    }

    func saveConfig(
        apiKey: String? = nil,
        model: String? = nil,
        autoApprove: Bool? = nil,
        maxSteps: Int? = nil,
        provider: ModelProvider? = nil,
        lmStudioBaseURL: String? = nil,
        lmStudioApiKey: String? = nil
    ) {
        if let key = apiKey {
            self.apiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let providerChanged = provider != nil && provider != self.provider
        if let p = provider {
            self.provider = p
        }
        if let m = model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            self.model = m
            recordModel(m, for: self.provider)
        } else if providerChanged {
            self.model = rememberedModel(for: self.provider)
        }
        if let base = lmStudioBaseURL {
            self.lmStudioBaseURL = GhostMacURL.normalizeOpenAIBase(base)
        }
        if let lmKey = lmStudioApiKey {
            self.lmStudioApiKey = lmKey.trimmingCharacters(in: .whitespacesAndNewlines)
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
            maxSteps: self.configuredMaxSteps,
            provider: self.provider,
            lmStudioBaseURL: self.lmStudioBaseURL,
            lmStudioApiKey: self.lmStudioApiKey.isEmpty ? nil : self.lmStudioApiKey,
            geminiModel: self.geminiModel,
            lmStudioModel: self.lmStudioModel
        )
        if let data = try? JSONEncoder().encode(cfg) {
            try? data.write(to: URL(fileURLWithPath: configFilePath), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFilePath)
        }
        appendLog(
            kind: .info,
            title: "Configuration updated",
            detail: "Provider: \(self.provider.displayName) • Model: \(self.model) • Max Steps: \(self.configuredMaxSteps) • Auto-Approve: \(self.autoApprove ? "On" : "Off")"
        )
    }

    // MARK: - Persistent Tasks & Schedules

    private func chatFileURL(for id: UUID) -> URL {
        URL(fileURLWithPath: (chatsDirPath as NSString).appendingPathComponent("\(id.uuidString).json"))
    }

    private func loadTasks() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: tasksFilePath)),
              var loaded = try? jsonDecoder.decode([GhostMacTaskRecord].self, from: data) else {
            return
        }
        let fm = FileManager.default
        var needsMigrationFlush = false
        for i in loaded.indices {
            let fileURL = chatFileURL(for: loaded[i].id)
            if fm.fileExists(atPath: fileURL.path),
               let chatData = try? Data(contentsOf: fileURL),
               var full = try? jsonDecoder.decode(GhostMacTaskRecord.self, from: chatData) {
                full.isSummaryOnly = false
                loaded[i] = full
            } else if loaded[i].isSummaryOnly != true {
                // Legacy single-file tasks.json record: migrate into per-chat file.
                loaded[i].isSummaryOnly = false
                dirtyTaskIds.insert(loaded[i].id)
                needsMigrationFlush = true
            }
            if loaded[i].state == .running || loaded[i].state == .awaitingApproval {
                loaded[i].state = .idle
                dirtyTaskIds.insert(loaded[i].id)
            }
        }
        self.tasks = loaded
        if let latest = loaded.first {
            self.activeTaskId = latest.id
            self.logs = latest.logs
            self.lastSummary = latest.lastSummary
            self.currentPrompt = latest.title
        }
        if needsMigrationFlush {
            flushTasksToDisk()
        }
    }

    private func saveTasks(dirtyId: UUID? = nil, immediate: Bool = true) {
        if let dirtyId {
            dirtyTaskIds.insert(dirtyId)
        }
        if tasks.count > 25 {
            let dropped = tasks.dropFirst(25)
            for old in dropped {
                taskHistories[old.id] = nil
                dirtyTaskIds.remove(old.id)
                try? FileManager.default.removeItem(at: chatFileURL(for: old.id))
            }
            tasks = Array(tasks.prefix(25))
        }
        if immediate {
            pendingSaveTask?.cancel()
            pendingSaveTask = nil
            flushTasksToDisk()
        } else if pendingSaveTask == nil {
            pendingSaveTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                self?.pendingSaveTask = nil
                self?.flushTasksToDisk()
            }
        }
    }

    private func flushTasksToDisk() {
        let toWrite = dirtyTaskIds
        dirtyTaskIds.removeAll()
        for id in toWrite {
            guard var record = tasks.first(where: { $0.id == id }) else { continue }
            record.isSummaryOnly = false
            record.messageCount = record.messages.count
            record.logCount = record.logs.count
            if let data = try? jsonEncoder.encode(record) {
                try? data.write(to: chatFileURL(for: id), options: .atomic)
            }
        }
        let index = Array(tasks.prefix(25)).map { $0.summaryCopy() }
        if let data = try? jsonEncoder.encode(index) {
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
        guard state == .idle, isProviderConfigured else { return }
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
            maxSteps: configuredMaxSteps,
            provider: provider,
            lmStudioBaseURL: lmStudioBaseURL,
            hasLMStudioApiKey: hasLMStudioApiKey
        )
    }

    func effectiveContextLimit(for targetProvider: ModelProvider, model targetModel: String, lmStudioURL: String? = nil) -> Int {
        let url = lmStudioURL ?? self.lmStudioBaseURL
        let key = "\(GhostMacURL.normalizeOpenAIBase(url))|\(targetModel)"
        let detected = detectedContextLengths[key]
        let defaultLM = LMStudioLauncher.contextLength(physicalMemory: ProcessInfo.processInfo.physicalMemory)
        return ContextManager.contextLimit(provider: targetProvider, detectedLimit: detected, defaultLMStudioLimit: defaultLM)
    }

    func taskRecord(id: UUID) -> GhostMacTaskRecord? {
        guard var record = tasks.first(where: { $0.id == id }) else { return nil }
        record.isSummaryOnly = false
        record.messageCount = record.messages.count
        record.logCount = record.logs.count
        return record
    }

    func deleteTask(id: UUID) -> SimpleResponse {
        if activeTaskId == id && (state == .running || state == .awaitingApproval) {
            return SimpleResponse(ok: false, message: "Stop this chat before deleting it.")
        }
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else {
            return SimpleResponse(ok: false, message: "Chat not found.")
        }
        tasks.remove(at: idx)
        taskHistories[id] = nil
        dirtyTaskIds.remove(id)
        try? FileManager.default.removeItem(at: chatFileURL(for: id))
        if activeTaskId == id {
            if let next = tasks.first {
                activeTaskId = next.id
                logs = next.logs
                lastSummary = next.lastSummary
                currentPrompt = next.title
            } else {
                activeTaskId = nil
                logs = []
                lastSummary = nil
                currentPrompt = nil
            }
            stepCount = 0
        }
        saveTasks(immediate: true)
        return SimpleResponse(ok: true, message: "Deleted chat.")
    }

    func renameTask(id: UUID, title: String) -> SimpleResponse {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return SimpleResponse(ok: false, message: "Title cannot be empty.")
        }
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else {
            return SimpleResponse(ok: false, message: "Chat not found.")
        }
        tasks[idx].title = String(cleaned.prefix(120))
        tasks[idx].updatedAt = Date()
        if activeTaskId == id {
            currentPrompt = tasks[idx].title
        }
        saveTasks(dirtyId: id, immediate: true)
        return SimpleResponse(ok: true, message: "Renamed chat.")
    }

    func compactTask(id: UUID?) async -> SimpleResponse {
        guard state != .running && state != .awaitingApproval else {
            return SimpleResponse(ok: false, message: "Stop the running chat before compacting.")
        }
        let targetId = id ?? activeTaskId ?? tasks.first?.id
        guard let tid = targetId, let idx = tasks.firstIndex(where: { $0.id == tid }) else {
            return SimpleResponse(ok: false, message: "No chat selected.")
        }
        guard isProviderConfigured else {
            return SimpleResponse(ok: false, message: "Provider is not configured.")
        }

        let record = tasks[idx]
        let runProvider = self.provider
        let runModel = self.model
        let key = effectiveApiKey
        let lmURL = GhostMacURL.normalizeOpenAIBase(self.lmStudioBaseURL)
        let lmKey = effectiveLMStudioApiKey

        let transcript: String
        if let stored = taskHistories[tid], stored.provider == runProvider, !stored.entries.isEmpty {
            transcript = ContextManager.renderTranscriptForSummary(stored.entries, provider: runProvider)
        } else {
            let start = min(record.summarizedMessageCount ?? 0, record.messages.count)
            transcript = ContextManager.renderMessagesForSummary(Array(record.messages[start...]))
        }
        guard transcript.count >= 250 || (taskHistories[tid]?.entries.count ?? 0) > 4 else {
            return SimpleResponse(ok: true, message: "Chat context is already compact.")
        }

        if runProvider == .lmStudio {
            do {
                if let ctx = try await LMStudioLauncher.shared.prepare(baseURL: lmURL, apiKey: lmKey, model: runModel) {
                    detectedContextLengths["\(lmURL)|\(runModel)"] = ctx
                }
            } catch {
                return SimpleResponse(ok: false, message: "LM Studio is not ready: \(error.localizedDescription)")
            }
        }

        let prompt = ContextManager.buildSummarizationPrompt(existingSummary: record.contextSummary, transcript: transcript)
        do {
            let summary = try await requestSummary(
                provider: runProvider,
                model: runModel,
                apiKey: key,
                lmStudioBaseURL: lmURL,
                lmStudioApiKey: lmKey,
                prompt: prompt
            )
            guard let curIdx = tasks.firstIndex(where: { $0.id == tid }) else {
                return SimpleResponse(ok: false, message: "Chat was deleted.")
            }
            let compacted = ContextManager.applyCompaction(summary: summary, keptTail: [], provider: runProvider)
            let est = ContextManager.estimateTokens(in: compacted, provider: runProvider)
            let limit = effectiveContextLimit(for: runProvider, model: runModel, lmStudioURL: lmURL)

            tasks[curIdx].contextSummary = summary
            tasks[curIdx].summarizedMessageCount = tasks[curIdx].messages.count
            tasks[curIdx].estimatedTokens = est
            tasks[curIdx].contextLimit = limit
            tasks[curIdx].updatedAt = Date()
            taskHistories[tid] = StoredHistory(provider: runProvider, entries: compacted)
            let entry = AgentLogEntry(kind: .info, title: "Context compacted", detail: "Estimated ~\(ContextManager.formatTokenCount(est)) tokens.")
            tasks[curIdx].logs.append(entry)
            if tasks[curIdx].logs.count > 60 {
                tasks[curIdx].logs.removeFirst(tasks[curIdx].logs.count - 60)
            }
            if activeTaskId == tid {
                logs.append(entry)
                if logs.count > 120 { logs.removeFirst(logs.count - 120) }
            }
            saveTasks(dirtyId: tid, immediate: true)
            return SimpleResponse(ok: true, message: "Compacted to ~\(ContextManager.formatTokenCount(est)) tokens.")
        } catch {
            return SimpleResponse(ok: false, message: "Compaction failed: \(error.localizedDescription)")
        }
    }

    private func updateTaskTokenStats(taskId: UUID, tokens: Int, limit: Int) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[idx].estimatedTokens = tokens
        tasks[idx].contextLimit = limit
    }

    func statusResponse(compact: Bool = false, requestedTaskId: UUID? = nil) -> AgentStatusResponse {
        let slice = Array(tasks.prefix(20))
        let activeRec = activeTaskId.flatMap { id in tasks.first(where: { $0.id == id }) }
        if compact {
            let summaries = slice.map { $0.summaryCopy() }
            let targetId = requestedTaskId ?? activeTaskId
            let selected = targetId.flatMap { taskRecord(id: $0) }
            return AgentStatusResponse(
                state: state,
                model: model,
                currentPrompt: currentPrompt,
                stepCount: stepCount,
                maxSteps: maxSteps,
                lastSummary: lastSummary,
                logs: logs,
                activeTaskId: activeTaskId,
                pendingApproval: pendingApproval,
                tasks: summaries,
                schedules: schedules,
                provider: provider,
                selectedTask: selected,
                promptTokens: activeRec?.estimatedTokens,
                contextLimit: activeRec?.contextLimit
            )
        }
        return AgentStatusResponse(
            state: state,
            model: model,
            currentPrompt: currentPrompt,
            stepCount: stepCount,
            maxSteps: maxSteps,
            lastSummary: lastSummary,
            logs: logs,
            activeTaskId: activeTaskId,
            pendingApproval: pendingApproval,
            tasks: slice,
            schedules: schedules,
            provider: provider,
            selectedTask: nil,
            promptTokens: activeRec?.estimatedTokens,
            contextLimit: activeRec?.contextLimit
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
            saveTasks(dirtyId: tid, immediate: false)
        }
    }

    private func appendMessage(role: String, text: String, taskId: UUID) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[idx].messages.append(TaskMessage(role: role, text: text))
        tasks[idx].updatedAt = Date()
        saveTasks(dirtyId: taskId, immediate: true)
    }

    private func setTaskState(_ newState: AgentRunState, taskId: UUID, summary: String? = nil) {
        self.state = newState
        if let idx = tasks.firstIndex(where: { $0.id == taskId }) {
            tasks[idx].state = newState
            tasks[idx].updatedAt = Date()
            if let summary {
                tasks[idx].lastSummary = summary
            }
            saveTasks(dirtyId: taskId, immediate: true)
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

    func startPrompt(
        _ prompt: String,
        modelOverride: String? = nil,
        maxStepsOverride: Int? = nil,
        providerOverride: ModelProvider? = nil
    ) -> SimpleResponse {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return SimpleResponse(ok: false, message: "Prompt cannot be empty.")
        }
        guard state != .running && state != .awaitingApproval else {
            return SimpleResponse(ok: false, message: "A chat is currently running. Stop it before starting a new chat.")
        }
        let runProvider = providerOverride ?? self.provider
        let key = effectiveApiKey
        if runProvider == .gemini && key.isEmpty {
            appendLog(kind: .error, title: "Missing Gemini API key", detail: "Set your Gemini API key in Settings, or switch the provider to LM Studio.")
            return SimpleResponse(ok: false, message: "Gemini API key is not configured on this Mac.")
        }
        let runLMStudioURL = GhostMacURL.normalizeOpenAIBase(self.lmStudioBaseURL)
        let runLMStudioKey = effectiveLMStudioApiKey

        let overrideModel = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let runModel: String
        if !overrideModel.isEmpty {
            runModel = overrideModel
        } else if runProvider == self.provider && !self.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            runModel = self.model
        } else {
            runModel = rememberedModel(for: runProvider)
        }
        let stepsLimit = GhostMacDefaults.clampMaxSteps(maxStepsOverride ?? configuredMaxSteps)
        let ctxLimit = effectiveContextLimit(for: runProvider, model: runModel, lmStudioURL: runLMStudioURL)

        let taskRecord = GhostMacTaskRecord(
            title: trimmedPrompt,
            state: .running,
            model: runModel,
            messages: [TaskMessage(role: "user", text: trimmedPrompt)],
            contextLimit: ctxLimit
        )
        self.tasks.insert(taskRecord, at: 0)
        saveTasks(dirtyId: taskRecord.id, immediate: true)

        self.provider = runProvider
        self.model = runModel
        recordModel(runModel, for: runProvider)
        self.activeTaskId = taskRecord.id
        self.currentPrompt = trimmedPrompt
        self.stepCount = 0
        self.maxSteps = stepsLimit
        self.lastSummary = nil
        self.logs = []
        self.state = .running

        appendLog(kind: .info, title: "Starting \(runModel) (\(runProvider.displayName))", detail: trimmedPrompt)

        let tid = taskRecord.id
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.runLoop(
                taskId: tid,
                prompt: trimmedPrompt,
                isFollowUp: false,
                provider: runProvider,
                model: runModel,
                apiKey: key,
                lmStudioBaseURL: runLMStudioURL,
                lmStudioApiKey: runLMStudioKey,
                maxSteps: stepsLimit
            )
        }

        return SimpleResponse(ok: true, message: "Started task on \(runModel)")
    }

    func continueTask(taskId: UUID?, message: String, maxStepsOverride: Int? = nil) -> SimpleResponse {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SimpleResponse(ok: false, message: "Message cannot be empty.")
        }
        guard state != .running && state != .awaitingApproval else {
            return SimpleResponse(ok: false, message: "A chat is currently running. Stop it before sending another message.")
        }
        let targetId = taskId ?? activeTaskId ?? tasks.first?.id
        guard let tid = targetId, let idx = tasks.firstIndex(where: { $0.id == tid }) else {
            return startPrompt(trimmed, maxStepsOverride: maxStepsOverride)
        }
        let runProvider = self.provider
        let key = effectiveApiKey
        if runProvider == .gemini && key.isEmpty {
            return SimpleResponse(ok: false, message: "Gemini API key is not configured on this Mac.")
        }
        let runLMStudioURL = GhostMacURL.normalizeOpenAIBase(self.lmStudioBaseURL)
        let runLMStudioKey = effectiveLMStudioApiKey

        let runModel = self.model
        let stepsLimit = GhostMacDefaults.clampMaxSteps(maxStepsOverride ?? configuredMaxSteps)

        // Move task to top of inbox
        var record = tasks.remove(at: idx)
        record.messages.append(TaskMessage(role: "user", text: trimmed))
        record.state = .running
        record.model = runModel
        record.updatedAt = Date()
        tasks.insert(record, at: 0)
        saveTasks(dirtyId: tid, immediate: true)

        self.activeTaskId = tid
        self.currentPrompt = record.title
        self.stepCount = 0
        self.maxSteps = stepsLimit
        self.logs = record.logs
        self.state = .running

        appendLog(kind: .info, title: "Follow-up", detail: trimmed)

        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.runLoop(
                taskId: tid,
                prompt: trimmed,
                isFollowUp: true,
                provider: runProvider,
                model: runModel,
                apiKey: key,
                lmStudioBaseURL: runLMStudioURL,
                lmStudioApiKey: runLMStudioKey,
                maxSteps: stepsLimit
            )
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

    // MARK: - Agent Loop

    private func runLoop(
        taskId: UUID,
        prompt: String,
        isFollowUp: Bool,
        provider: ModelProvider,
        model: String,
        apiKey: String,
        lmStudioBaseURL: String,
        lmStudioApiKey: String,
        maxSteps: Int
    ) async {
        defer {
            if Task.isCancelled {
                // Whoever cancelled this run already updated the shared state, which may now
                // belong to a newer run. Only tidy up this task's own inbox record.
                if self.activeTaskId != taskId,
                   let idx = self.tasks.firstIndex(where: { $0.id == taskId }),
                   self.tasks[idx].state != .idle {
                    self.tasks[idx].state = .idle
                    self.saveTasks(dirtyId: taskId, immediate: true)
                }
            } else {
                if self.state == .running || self.state == .stopping || self.state == .awaitingApproval {
                    self.setTaskState(.idle, taskId: taskId)
                }
                self.pendingApproval = nil
                self.activeTask = nil
            }
        }

        var history: [[String: Any]] = []
        if isFollowUp, let stored = taskHistories[taskId], stored.provider == provider {
            history = stored.entries
        }

        // If continuing a task whose in-memory history was cleared (e.g. after restart or provider switch),
        // seed from saved summary + unsummarized text messages in the active provider's format.
        if isFollowUp && history.isEmpty, let rec = tasks.first(where: { $0.id == taskId }) {
            history = ContextManager.rebuildHistoryFromRecord(rec, provider: provider, excludingLastUserMessage: true)
        }

        if provider == .lmStudio {
            appendLog(kind: .info, title: "Preparing \(model)", detail: "Loading a local model can take a minute.")
            do {
                if let detectedCtx = try await LMStudioLauncher.shared.prepare(baseURL: lmStudioBaseURL, apiKey: lmStudioApiKey, model: model) {
                    detectedContextLengths["\(lmStudioBaseURL)|\(model)"] = detectedCtx
                }
            } catch {
                if Task.isCancelled { return }
                appendLog(kind: .error, title: "LM Studio is not ready", detail: error.localizedDescription)
                setTaskState(.error, taskId: taskId)
                return
            }
            if Task.isCancelled { return }
        }

        let ctxLimit = effectiveContextLimit(for: provider, model: model, lmStudioURL: lmStudioBaseURL)
        var turnStartIndex = history.count

        let promptText = isFollowUp
            ? "Follow-up from user: \(prompt)\n\nInspect the latest screenshot below and continue completing the user's request."
            : "User request: \(prompt)\n\nInspect the current macOS screen below and use the provided tools to complete the user's request. When done, reply with a concise summary."

        let initialJPEG = try? await captureScreenshot(for: provider, quality: 0.72)
        if initialJPEG == nil {
            appendLog(kind: .info, title: "Screenshot unavailable", detail: "Screen Recording permission not granted; GUI vision unavailable until enabled.")
        }
        appendUserTurn(text: promptText, jpeg: initialJPEG, provider: provider, to: &history)

        var autoContinueCount = 0
        var actionRecap: [String] = []
        var lastPromptTokens = ContextManager.estimateTokens(in: history, provider: provider)
        updateTaskTokenStats(taskId: taskId, tokens: lastPromptTokens, limit: ctxLimit)
        let screenshotHighWater = provider == .lmStudio ? 4 : 6
        let screenshotKeepAfterPrune = 2

        for step in 1...maxSteps {
            if Task.isCancelled { return }
            self.stepCount = step

            if ContextManager.shouldCompact(promptTokens: lastPromptTokens, limit: ctxLimit, historyCount: history.count) {
                let compacted = await compactHistoryInPlace(
                    taskId: taskId,
                    history: &history,
                    provider: provider,
                    model: model,
                    apiKey: apiKey,
                    lmStudioBaseURL: lmStudioBaseURL,
                    lmStudioApiKey: lmStudioApiKey,
                    aggressive: false
                )
                if Task.isCancelled { return }
                if compacted {
                    turnStartIndex = min(2, history.count)
                    lastPromptTokens = ContextManager.estimateTokens(in: history, provider: provider)
                    updateTaskTokenStats(taskId: taskId, tokens: lastPromptTokens, limit: ctxLimit)
                }
            }

            do {
                let turn: AgentTurnResponse
                do {
                    turn = try await requestNextTurn(
                        provider: provider,
                        model: model,
                        apiKey: apiKey,
                        lmStudioBaseURL: lmStudioBaseURL,
                        lmStudioApiKey: lmStudioApiKey,
                        history: history
                    )
                } catch let firstError where ContextManager.isContextLengthError(firstError) && history.count >= 4 {
                    if Task.isCancelled { return }
                    appendLog(kind: .info, title: "Context limit reached", detail: "Compacting older history and retrying…")
                    let compacted = await compactHistoryInPlace(
                        taskId: taskId,
                        history: &history,
                        provider: provider,
                        model: model,
                        apiKey: apiKey,
                        lmStudioBaseURL: lmStudioBaseURL,
                        lmStudioApiKey: lmStudioApiKey,
                        aggressive: true
                    )
                    if Task.isCancelled { return }
                    guard compacted else { throw firstError }
                    turnStartIndex = min(2, history.count)
                    lastPromptTokens = ContextManager.estimateTokens(in: history, provider: provider)
                    updateTaskTokenStats(taskId: taskId, tokens: lastPromptTokens, limit: ctxLimit)
                    turn = try await requestNextTurn(
                        provider: provider,
                        model: model,
                        apiKey: apiKey,
                        lmStudioBaseURL: lmStudioBaseURL,
                        lmStudioApiKey: lmStudioApiKey,
                        history: history
                    )
                }
                if Task.isCancelled { return }

                if let pt = turn.promptTokens {
                    lastPromptTokens = pt
                    updateTaskTokenStats(taskId: taskId, tokens: pt, limit: ctxLimit)
                }

                for thought in turn.thoughts {
                    appendLog(kind: .thought, title: "Thinking", detail: String(thought.prefix(240)))
                }

                guard let assistantMessage = turn.rawAssistantMessage,
                      (!turn.textChunks.isEmpty || !turn.toolCalls.isEmpty) else {
                    appendLog(kind: .info, title: "Retrying step \(step)", detail: "Empty output (finishReason=\(turn.finishReason))")
                    appendUserTurn(
                        text: "Your previous response contained no tool call or final answer (finishReason: \(turn.finishReason)). Keep reasoning brief and either invoke one of the available tools with valid arguments or reply with a concise final summary.",
                        jpeg: nil,
                        provider: provider,
                        to: &history
                    )
                    continue
                }

                // Append assistant message (verbatim for Gemini to preserve thoughtSignature and tool calls).
                history.append(assistantMessage)

                let functionCalls = turn.toolCalls
                let textChunks = turn.textChunks

                if functionCalls.isEmpty {
                    let summary = textChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if autoContinueCount < 3 && Self.looksLikeIncompleteUpdate(summary) {
                        autoContinueCount += 1
                        appendLog(kind: .info, title: "Auto-continuing", detail: "Model paused mid-task; nudging to keep going.")
                        appendUserTurn(
                            text: "Keep going autonomously—do not pause to ask or narrate. Call the next tool to finish the goal, call wait(2) if a page is still loading, or call request_approval if you genuinely need the user to sign in, enter 2FA, or approve a risky action.",
                            jpeg: nil,
                            provider: provider,
                            to: &history
                        )
                        continue
                    }
                    let finalSummary = summary.isEmpty ? "Completed." : summary
                    self.lastSummary = finalSummary
                    appendMessage(role: "assistant", text: finalSummary, taskId: taskId)
                    appendLog(kind: .result, title: "Completed", detail: finalSummary)
                    // Collapse this completed turn's intermediate tool traces, screenshots, and reasoning
                    // so follow-ups keep the thread compact while preserving earlier context.
                    history = ContextManager.collapseCompletedTurn(
                        history: history,
                        turnStartIndex: turnStartIndex,
                        userPrompt: prompt,
                        assistantSummary: finalSummary,
                        actionRecap: actionRecap,
                        provider: provider
                    )
                    taskHistories[taskId] = StoredHistory(provider: provider, entries: history)
                    updateTaskTokenStats(
                        taskId: taskId,
                        tokens: ContextManager.estimateTokens(in: history, provider: provider),
                        limit: ctxLimit
                    )
                    setTaskState(.idle, taskId: taskId, summary: finalSummary)
                    return
                }

                if !textChunks.isEmpty {
                    appendLog(kind: .thought, title: "Step \(step)", detail: textChunks.joined(separator: " "))
                }

                var toolResults: [(call: AgentToolCall, response: [String: Any])] = []
                for call in functionCalls {
                    if Task.isCancelled { return }

                    if let parseError = call.parseError {
                        appendLog(kind: .error, title: "Invalid arguments: \(call.name)", detail: parseError)
                        toolResults.append((call, ["ok": false, "error": parseError]))
                        continue
                    }

                    // Sentinel Guardrail: explicit request_approval tool OR risky shell command
                    if call.name == "request_approval" {
                        let title = (call.args["title"] as? String) ?? "Approval required"
                        let reason = (call.args["reason"] as? String) ?? "The agent is requesting confirmation before proceeding."
                        let decision = await waitForApproval(title: title, detail: reason, toolName: call.name, taskId: taskId)
                        if Task.isCancelled { return }
                        toolResults.append((call, [
                            "approved": decision.approved,
                            "note": decision.note ?? (decision.approved ? "User approved." : "User denied.")
                        ]))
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
                            toolResults.append((call, ["ok": false, "error": "User denied typing secret '\(secretKey)'."]))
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
                            toolResults.append((call, ["ok": false, "error": "User denied this command. Do not retry it without asking."]))
                            continue
                        }
                    }

                    let argSummary = GeminiAPIClient.formatArgs(call.args)
                    appendLog(kind: .action, title: call.name, detail: argSummary)
                    if call.name == "open_app", let appName = call.args["name"] as? String, !appName.isEmpty {
                        actionRecap.append("open_app(\(appName))")
                    } else if call.name == "run_shell", let cmd = call.args["command"] as? String {
                        actionRecap.append("run_shell(\(String(cmd.prefix(32))))")
                    } else {
                        actionRecap.append(call.name)
                    }

                    let toolResult = await executeTool(name: call.name, args: call.args)
                    toolResults.append((call, toolResult))
                }

                let hasGUIAction = functionCalls.contains { $0.name != "run_shell" && $0.name != "request_approval" }
                try? await Task.sleep(nanoseconds: hasGUIAction ? 600_000_000 : 250_000_000)
                if Task.isCancelled { return }

                let nextJPEG = try? await captureScreenshot(for: provider, quality: 0.70)
                appendToolResults(toolResults, jpeg: nextJPEG, provider: provider, to: &history)

                ContextManager.ageOutOldToolOutputs(in: &history, provider: provider, keepRecentEntries: 10, maxOutputChars: 500)
                let pruned = ContextManager.pruneScreenshotsBatched(
                    in: &history,
                    provider: provider,
                    highWater: screenshotHighWater,
                    keepAfterPrune: screenshotKeepAfterPrune
                )
                let est = ContextManager.estimateTokens(in: history, provider: provider)
                lastPromptTokens = pruned ? est : max(lastPromptTokens, est)
                updateTaskTokenStats(taskId: taskId, tokens: lastPromptTokens, limit: ctxLimit)
                taskHistories[taskId] = StoredHistory(provider: provider, entries: history)

            } catch is CancellationError {
                return
            } catch {
                // URLSession reports cancellation as URLError.cancelled, not CancellationError.
                if Task.isCancelled { return }
                appendLog(kind: .error, title: "Request failed", detail: error.localizedDescription)
                setTaskState(.error, taskId: taskId)
                return
            }
        }

        let limitMsg = "Reached step limit (\(maxSteps)). Reply with a follow-up if you want me to continue."
        appendLog(kind: .info, title: "Reached max steps (\(maxSteps))", detail: limitMsg)
        appendMessage(role: "assistant", text: limitMsg, taskId: taskId)
        self.lastSummary = limitMsg
        ContextManager.ageOutOldToolOutputs(in: &history, provider: provider, keepRecentEntries: 8, maxOutputChars: 500)
        ContextManager.pruneScreenshots(in: &history, provider: provider, keepLast: 2)
        taskHistories[taskId] = StoredHistory(provider: provider, entries: history)
        updateTaskTokenStats(taskId: taskId, tokens: ContextManager.estimateTokens(in: history, provider: provider), limit: ctxLimit)
        setTaskState(.idle, taskId: taskId, summary: limitMsg)
    }

    private func compactHistoryInPlace(
        taskId: UUID,
        history: inout [[String: Any]],
        provider: ModelProvider,
        model: String,
        apiKey: String,
        lmStudioBaseURL: String,
        lmStudioApiKey: String,
        aggressive: Bool
    ) async -> Bool {
        let keepRecent = aggressive ? 2 : 6
        guard let split = ContextManager.findSafeSplitIndex(in: history, provider: provider, keepRecentEntries: keepRecent),
              split >= 2, split < history.count else {
            return false
        }
        let prefixEntries = Array(history[0..<split])
        var tailEntries = Array(history[split...])
        ContextManager.pruneScreenshots(in: &tailEntries, provider: provider, keepLast: aggressive ? 1 : 2)
        if aggressive {
            ContextManager.ageOutOldToolOutputs(in: &tailEntries, provider: provider, keepRecentEntries: 2, maxOutputChars: 300)
        }

        let existingSummary = tasks.first(where: { $0.id == taskId })?.contextSummary
        let transcript = ContextManager.renderTranscriptForSummary(
            prefixEntries,
            provider: provider,
            maxChars: aggressive ? 10_000 : 20_000
        )
        let prompt = ContextManager.buildSummarizationPrompt(existingSummary: existingSummary, transcript: transcript)

        let summaryText: String
        do {
            summaryText = try await requestSummary(
                provider: provider,
                model: model,
                apiKey: apiKey,
                lmStudioBaseURL: lmStudioBaseURL,
                lmStudioApiKey: lmStudioApiKey,
                prompt: prompt
            )
        } catch {
            if !aggressive {
                appendLog(kind: .info, title: "Auto-compaction skipped", detail: error.localizedDescription)
                return false
            }
            // Deterministic fallback so a context-length error can still recover.
            summaryText = existingSummary ?? "Earlier conversation steps were omitted to stay within the model's context limit."
        }

        history = ContextManager.applyCompaction(summary: summaryText, keptTail: tailEntries, provider: provider)
        taskHistories[taskId] = StoredHistory(provider: provider, entries: history)
        if let idx = tasks.firstIndex(where: { $0.id == taskId }) {
            tasks[idx].contextSummary = summaryText
            tasks[idx].summarizedMessageCount = max(tasks[idx].summarizedMessageCount ?? 0, max(0, tasks[idx].messages.count - 1))
            saveTasks(dirtyId: taskId, immediate: true)
        }
        let est = ContextManager.estimateTokens(in: history, provider: provider)
        appendLog(kind: .info, title: "Compacted context", detail: "Summarized \(split) earlier entries (~ \(ContextManager.formatTokenCount(est)) tokens remaining).")
        return true
    }

    private func requestSummary(
        provider: ModelProvider,
        model: String,
        apiKey: String,
        lmStudioBaseURL: String,
        lmStudioApiKey: String,
        prompt: String
    ) async throws -> String {
        switch provider {
        case .gemini:
            return try await GeminiAPIClient.summarize(model: model, apiKey: apiKey, prompt: prompt)
        case .lmStudio:
            return try await LMStudioAPIClient.summarize(baseURL: lmStudioBaseURL, apiKey: lmStudioApiKey, model: model, prompt: prompt)
        }
    }

    private func captureScreenshot(for provider: ModelProvider, quality: Double) async throws -> Data {
        switch provider {
        case .gemini:
            return try await ScreenCaptureService.shared.captureJPEG(maxWidth: 1280, quality: quality)
        case .lmStudio:
            // Local models such as Qwen 4 often answer in image pixels instead of the 0-1000 scale.
            // In a 1000x1000 frame the two are the same, so clicks land either way.
            return try await ScreenCaptureService.shared.captureJPEG(maxWidth: 1920, quality: quality, squareSide: 1000)
        }
    }

    private func requestNextTurn(
        provider: ModelProvider,
        model: String,
        apiKey: String,
        lmStudioBaseURL: String,
        lmStudioApiKey: String,
        history: [[String: Any]]
    ) async throws -> AgentTurnResponse {
        switch provider {
        case .lmStudio:
            return try await LMStudioAPIClient.chatCompletion(
                baseURL: lmStudioBaseURL,
                apiKey: lmStudioApiKey,
                model: model,
                messages: history
            )
        case .gemini:
            let responseJSON = try await GeminiAPIClient.generateContent(model: model, apiKey: apiKey, contents: history)
            guard let candidates = responseJSON["candidates"] as? [[String: Any]],
                  let firstCandidate = candidates.first else {
                let blockReason = (responseJSON["promptFeedback"] as? [String: Any])?["blockReason"] as? String
                let errMsg = GeminiAPIClient.extractErrorMessage(from: responseJSON)
                    ?? blockReason.map { "Blocked by model: \($0)" }
                    ?? "No candidates returned from \(model)."
                throw NSError(domain: "GeminiAPI", code: -2, userInfo: [NSLocalizedDescriptionKey: errMsg])
            }

            let finishReason = (firstCandidate["finishReason"] as? String) ?? "UNKNOWN"
            let promptTokens = GeminiAPIClient.intArg((responseJSON["usageMetadata"] as? [String: Any])?["promptTokenCount"])
            guard let modelContent = firstCandidate["content"] as? [String: Any],
                  let parts = modelContent["parts"] as? [[String: Any]],
                  !parts.isEmpty else {
                return AgentTurnResponse(
                    thoughts: [],
                    textChunks: [],
                    toolCalls: [],
                    finishReason: finishReason,
                    rawAssistantMessage: nil,
                    promptTokens: promptTokens
                )
            }

            var thoughts: [String] = []
            var textChunks: [String] = []
            var toolCalls: [AgentToolCall] = []
            for (index, part) in parts.enumerated() {
                if let text = part["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if (part["thought"] as? Bool) == true {
                        thoughts.append(text)
                    } else {
                        textChunks.append(text)
                    }
                }
                if let fc = part["functionCall"] as? [String: Any],
                   let name = fc["name"] as? String {
                    let args = fc["args"] as? [String: Any] ?? [:]
                    toolCalls.append(AgentToolCall(id: "gemini_\(index)", name: name, args: args))
                }
            }
            return AgentTurnResponse(
                thoughts: thoughts,
                textChunks: textChunks,
                toolCalls: toolCalls,
                finishReason: finishReason,
                rawAssistantMessage: modelContent,
                promptTokens: promptTokens
            )
        }
    }

    private func appendUserTurn(text: String, jpeg: Data?, provider: ModelProvider, to history: inout [[String: Any]]) {
        switch provider {
        case .gemini:
            var parts: [[String: Any]] = [["text": text]]
            if let jpeg {
                parts.append([
                    "inlineData": [
                        "mimeType": "image/jpeg",
                        "data": jpeg.base64EncodedString()
                    ]
                ])
            }
            history.append(["role": "user", "parts": parts])
        case .lmStudio:
            history.append(LMStudioAPIClient.makeUserMessage(text: text, jpeg: jpeg))
        }
    }

    private func appendToolResults(
        _ results: [(call: AgentToolCall, response: [String: Any])],
        jpeg: Data?,
        provider: ModelProvider,
        to history: inout [[String: Any]]
    ) {
        switch provider {
        case .gemini:
            var responseParts: [[String: Any]] = results.map { item in
                [
                    "functionResponse": [
                        "name": item.call.name,
                        "response": item.response
                    ]
                ]
            }
            if let jpeg {
                responseParts.append([
                    "inlineData": [
                        "mimeType": "image/jpeg",
                        "data": jpeg.base64EncodedString()
                    ]
                ])
            }
            history.append(["role": "user", "parts": responseParts])
        case .lmStudio:
            history.append(contentsOf: LMStudioAPIClient.makeToolResultMessages(results: results, jpeg: jpeg))
        }
    }

    private func pruneScreenshots(in history: inout [[String: Any]], provider: ModelProvider, keepLast: Int) {
        switch provider {
        case .gemini:
            pruneOldScreenshots(in: &history, keepLast: keepLast)
        case .lmStudio:
            LMStudioAPIClient.pruneOldScreenshots(in: &history, keepLast: keepLast)
        }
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
                    let x = try GeminiAPIClient.coordinate(args, "x")
                    let y = try GeminiAPIClient.coordinate(args, "y")
                    let button = (args["button"] as? String) ?? "left"
                    let clicks = GeminiAPIClient.intArg(args["click_count"]) ?? 1
                    try InputController.shared.clickAt(normX: x, normY: y, button: button, clickCount: clicks)
                    return ["ok": true, "message": "Clicked \(button) (\(clicks)x) at (\(Int(x)), \(Int(y)))"]

                case "move_mouse":
                    let x = try GeminiAPIClient.coordinate(args, "x")
                    let y = try GeminiAPIClient.coordinate(args, "y")
                    try InputController.shared.moveMouse(normX: x, normY: y)
                    return ["ok": true, "message": "Moved mouse to (\(Int(x)), \(Int(y)))"]

                case "drag_and_drop":
                    let fx = try GeminiAPIClient.coordinate(args, "from_x")
                    let fy = try GeminiAPIClient.coordinate(args, "from_y")
                    let tx = try GeminiAPIClient.coordinate(args, "to_x")
                    let ty = try GeminiAPIClient.coordinate(args, "to_y")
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
                    let x = try GeminiAPIClient.coordinate(args, "x")
                    let y = try GeminiAPIClient.coordinate(args, "y")
                    let dx = Int32(clamping: GeminiAPIClient.intArg(args["delta_x"]) ?? 0)
                    let dy = Int32(clamping: GeminiAPIClient.intArg(args["delta_y"]) ?? -3)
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
