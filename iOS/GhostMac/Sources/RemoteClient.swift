import Foundation
import GhostMacShared
import UIKit
import UserNotifications

@MainActor
final class RemoteClient: ObservableObject {
    @Published var profiles: [MacProfile] = []
    @Published var activeProfileId: UUID?

    @Published var profileName: String
    @Published var serverURL: String
    @Published var token: String
    @Published var provider: ModelProvider
    @Published var model: String
    @Published var lmStudioBaseURL: String
    @Published var maxSteps: Int
    @Published var autoApprove: Bool = false
    @Published var availableLMStudioModels: [AvailableModel] = []
    @Published var isLoadingModels = false
    @Published var modelsError: String?

    private var geminiModel: String
    private var lmStudioModel: String

    @Published var isConnected = false
    @Published var health: AgentHealth?
    @Published var status: AgentStatusResponse?
    @Published var fallbackImage: UIImage?
    @Published var screenError: String?
    @Published var connectionError: String?
    @Published var feedbackMessage: String?
    @Published var isSendingPrompt = false
    @Published var isCompacting = false
    @Published var selectedTaskId: UUID?
    @Published var isComposingNewChat = false
    @Published var selectedTaskDetail: GhostMacTaskRecord?

    let videoStream = H264VideoStreamClient()

    private var pollTask: Task<Void, Never>?
    private var lastNotifiedApprovalId: UUID?
    private var lastObservedState: AgentRunState = .idle
    private let session: URLSession
    private let decoder: JSONDecoder
    private var inputQueue: [ManualInputRequest] = []
    private var inputDrainTask: Task<Void, Never>?

    init() {
        let defaults = UserDefaults.standard
        var bundled: PairingPayload?
        if let url = Bundle.main.url(forResource: "Defaults", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            bundled = try? JSONDecoder().decode(PairingPayload.self, from: data)
        }

        var loadedProfiles: [MacProfile] = []
        if let data = defaults.data(forKey: "ios.ghostmac.profiles"),
           let decoded = try? JSONDecoder().decode([MacProfile].self, from: data),
           !decoded.isEmpty {
            loadedProfiles = decoded
        } else {
            let savedURL = defaults.string(forKey: "ios.studio.serverURL") ?? ""
            let initialURL = (!savedURL.isEmpty && savedURL != "http://\(GhostMacDefaults.defaultHost):\(GhostMacDefaults.defaultPort)")
                ? savedURL
                : (bundled?.serverURL ?? "http://\(GhostMacDefaults.defaultHost):\(GhostMacDefaults.defaultPort)")
            let savedToken = defaults.string(forKey: "ios.studio.token") ?? ""
            let initialToken = !savedToken.isEmpty ? savedToken : (bundled?.token ?? "")
            let initialModel = defaults.string(forKey: "ios.studio.model") ?? bundled?.model ?? GhostMacDefaults.defaultModel
            loadedProfiles = [
                MacProfile(
                    name: bundled?.name ?? "Work Mac",
                    serverURL: initialURL,
                    token: initialToken,
                    model: initialModel,
                    provider: bundled?.provider,
                    lmStudioBaseURL: bundled?.lmStudioBaseURL
                )
            ]
        }

        // This phone is always in the device list, next to the saved Macs.
        if !loadedProfiles.contains(where: { $0.serverURL == PhoneAgentLink.baseURL }) {
            loadedProfiles.append(MacProfile(
                name: "This \(UIDevice.current.model)",
                serverURL: PhoneAgentLink.baseURL,
                token: "",
                provider: .gemini
            ))
        }

        let savedActiveStr = defaults.string(forKey: "ios.ghostmac.activeProfileId") ?? ""
        let active = loadedProfiles.first(where: { $0.id.uuidString == savedActiveStr }) ?? loadedProfiles[0]

        self.profiles = loadedProfiles
        self.activeProfileId = active.id
        self.profileName = active.name
        self.serverURL = active.serverURL
        self.token = active.serverURL == PhoneAgentLink.baseURL
            ? PhoneAgentLink.token()
            : (active.token.isEmpty ? (bundled?.token ?? "") : active.token)
        let activeProvider = active.provider ?? GhostMacDefaults.defaultProvider
        self.provider = activeProvider
        self.model = active.model
        self.lmStudioBaseURL = active.lmStudioBaseURL ?? GhostMacDefaults.defaultLMStudioBaseURL
        self.geminiModel = active.geminiModel ?? (activeProvider == .gemini ? active.model : GhostMacDefaults.defaultModel)
        self.lmStudioModel = active.lmStudioModel ?? (activeProvider == .lmStudio ? active.model : GhostMacDefaults.defaultLMStudioModel)
        self.maxSteps = GhostMacDefaults.clampMaxSteps(active.maxSteps ?? GhostMacDefaults.defaultMaxSteps)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        self.session = URLSession(configuration: cfg)

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        persistProfiles()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// True when the selected device is the phone this app is running on.
    var isThisPhone: Bool { serverURL == PhoneAgentLink.baseURL }

    func isPhone(_ profile: MacProfile) -> Bool { profile.serverURL == PhoneAgentLink.baseURL }

    /// The on-device helper starts when it's needed, so this phone is ready without a connection.
    var canSend: Bool { isConnected || isThisPhone }

    var activeProfileName: String {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? displayHostName : trimmed
    }

    private func persistProfiles() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: "ios.ghostmac.profiles")
        }
        if let activeProfileId {
            defaults.set(activeProfileId.uuidString, forKey: "ios.ghostmac.activeProfileId")
        }
    }

    func selectProfile(_ id: UUID) {
        guard let target = profiles.first(where: { $0.id == id }) else { return }
        activeProfileId = target.id
        profileName = target.name
        serverURL = target.serverURL
        token = isPhone(target) ? PhoneAgentLink.token() : target.token
        let targetProvider = target.provider ?? GhostMacDefaults.defaultProvider
        provider = targetProvider
        model = target.model
        lmStudioBaseURL = target.lmStudioBaseURL ?? GhostMacDefaults.defaultLMStudioBaseURL
        geminiModel = target.geminiModel ?? (targetProvider == .gemini ? target.model : GhostMacDefaults.defaultModel)
        lmStudioModel = target.lmStudioModel ?? (targetProvider == .lmStudio ? target.model : GhostMacDefaults.defaultLMStudioModel)
        availableLMStudioModels = []
        modelsError = nil
        maxSteps = GhostMacDefaults.clampMaxSteps(target.maxSteps ?? GhostMacDefaults.defaultMaxSteps)
        persistProfiles()

        // Drop keystrokes meant for the previous Mac.
        inputQueue.removeAll()
        inputDrainTask?.cancel()
        inputDrainTask = nil

        isConnected = false
        health = nil
        status = nil
        fallbackImage = nil
        screenError = nil
        connectionError = nil
        feedbackMessage = nil
        selectedTaskId = nil
        isComposingNewChat = false
        selectedTaskDetail = nil
        isCompacting = false
        lastNotifiedApprovalId = nil
        lastObservedState = .idle

        startPolling()
    }

    func addNewProfile(
        name: String,
        serverURL: String,
        token: String,
        model: String = GhostMacDefaults.defaultModel,
        maxSteps: Int = GhostMacDefaults.defaultMaxSteps,
        provider: ModelProvider = GhostMacDefaults.defaultProvider,
        lmStudioBaseURL: String = GhostMacDefaults.defaultLMStudioBaseURL
    ) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = GhostMacURL.normalizeHTTPBase(serverURL)
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? provider.defaultModel : model.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLMURL = GhostMacURL.normalizeOpenAIBase(lmStudioBaseURL)
        let profile = MacProfile(
            name: cleanName.isEmpty ? (URL(string: cleanURL)?.host ?? "Mac") : cleanName,
            serverURL: cleanURL,
            token: cleanToken,
            model: cleanModel,
            maxSteps: GhostMacDefaults.clampMaxSteps(maxSteps),
            provider: provider,
            lmStudioBaseURL: cleanLMURL,
            geminiModel: provider == .gemini ? cleanModel : GhostMacDefaults.defaultModel,
            lmStudioModel: provider == .lmStudio ? cleanModel : GhostMacDefaults.defaultLMStudioModel
        )
        profiles.append(profile)
        persistProfiles()
        selectProfile(profile.id)
    }

    func deleteProfile(_ id: UUID) {
        guard let target = profiles.first(where: { $0.id == id }), !isPhone(target),
              profiles.filter({ !isPhone($0) }).count > 1 else { return }
        profiles.removeAll { $0.id == id }
        persistProfiles()
        if activeProfileId == id, let first = profiles.first {
            selectProfile(first.id)
        }
    }

    private func handleNotifications(for newStatus: AgentStatusResponse) {
        let needsApproval = newStatus.pendingApproval != nil
        UNUserNotificationCenter.current().setBadgeCount(needsApproval ? 1 : 0) { _ in }

        if let approval = newStatus.pendingApproval, approval.id != lastNotifiedApprovalId {
            lastNotifiedApprovalId = approval.id
            let content = UNMutableNotificationContent()
            content.title = "GhostMac Needs Your Approval"
            content.body = "\(approval.title) — \(approval.detail)"
            content.sound = .default
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        } else if !needsApproval {
            lastNotifiedApprovalId = nil
        }

        if lastObservedState == .running && newStatus.state == .idle,
           let summary = newStatus.lastSummary, !summary.isEmpty {
            let content = UNMutableNotificationContent()
            content.title = "GhostMac Task Completed"
            content.body = String(summary.prefix(160))
            content.sound = .default
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        }
        lastObservedState = newStatus.state
    }

    var normalizedBaseURL: String {
        GhostMacURL.normalizeHTTPBase(serverURL)
    }

    var displayHostName: String {
        URL(string: normalizedBaseURL)?.host ?? serverURL
    }

    func setProvider(_ newProvider: ModelProvider) {
        guard newProvider != provider else { return }
        let current = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty {
            switch provider {
            case .gemini: geminiModel = current
            case .lmStudio: lmStudioModel = current
            }
        }
        provider = newProvider
        model = newProvider == .gemini ? geminiModel : lmStudioModel
    }

    func saveSettings() {
        let normalized = normalizedBaseURL
        serverURL = normalized
        let cleanName = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? provider.defaultModel : model.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLMURL = GhostMacURL.normalizeOpenAIBase(lmStudioBaseURL)
        model = cleanModel
        lmStudioBaseURL = cleanLMURL
        switch provider {
        case .gemini: geminiModel = cleanModel
        case .lmStudio: lmStudioModel = cleanModel
        }
        let cleanMaxSteps = GhostMacDefaults.clampMaxSteps(maxSteps)
        maxSteps = cleanMaxSteps
        if let activeId = activeProfileId, let idx = profiles.firstIndex(where: { $0.id == activeId }) {
            profiles[idx].name = cleanName.isEmpty ? displayHostName : cleanName
            profiles[idx].serverURL = normalized
            profiles[idx].token = isThisPhone ? "" : cleanToken
            profiles[idx].model = cleanModel
            profiles[idx].maxSteps = cleanMaxSteps
            profiles[idx].provider = provider
            profiles[idx].lmStudioBaseURL = cleanLMURL
            profiles[idx].geminiModel = geminiModel
            profiles[idx].lmStudioModel = lmStudioModel
        }
        persistProfiles()
    }

    func applyPairingJSON(_ jsonString: String) -> Bool {
        guard let data = jsonString.data(using: .utf8),
              let payload = try? JSONDecoder().decode(PairingPayload.self, from: data) else {
            return false
        }
        let normalized = GhostMacURL.normalizeHTTPBase(payload.serverURL)
        if let existing = profiles.firstIndex(where: { GhostMacURL.normalizeHTTPBase($0.serverURL) == normalized }) {
            profiles[existing].token = payload.token
            profiles[existing].model = payload.model
            if let p = payload.provider {
                profiles[existing].provider = p
                if p == .gemini {
                    profiles[existing].geminiModel = payload.model
                } else {
                    profiles[existing].lmStudioModel = payload.model
                }
            }
            if let lmURL = payload.lmStudioBaseURL, !lmURL.isEmpty {
                profiles[existing].lmStudioBaseURL = GhostMacURL.normalizeOpenAIBase(lmURL)
            }
            if let n = payload.name, !n.isEmpty {
                profiles[existing].name = n
            }
            persistProfiles()
            selectProfile(profiles[existing].id)
        } else {
            addNewProfile(
                name: payload.name ?? (URL(string: normalized)?.host ?? "Mac"),
                serverURL: normalized,
                token: payload.token,
                model: payload.model,
                provider: payload.provider ?? GhostMacDefaults.defaultProvider,
                lmStudioBaseURL: payload.lmStudioBaseURL ?? GhostMacDefaults.defaultLMStudioBaseURL
            )
        }
        return true
    }

    func startPolling() {
        stopPolling()
        if !isThisPhone {
            videoStream.connect(httpBaseURL: normalizedBaseURL, token: token)
        }
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshAll()
                let isRunning = (self.status?.state == .running) || (self.health?.state == .running)
                let intervalNs: UInt64 = isRunning ? 900_000_000 : 2_000_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        videoStream.disconnect()
    }

    func refreshAll() async {
        await fetchHealth()
        if isConnected {
            await fetchStatus()
            if isThisPhone {
                await fetchFallbackScreen()
            } else if health?.screenRecordingGranted == true {
                if !videoStream.isStreaming {
                    videoStream.connectIfNeeded(httpBaseURL: normalizedBaseURL, token: token)
                    await fetchFallbackScreen()
                }
            } else {
                screenError = "Screen Recording not granted on \(displayHostName)."
            }
        }
    }

    private func makeRequest(path: String, method: String = "GET", body: Data? = nil) -> URLRequest? {
        guard let url = URL(string: normalizedBaseURL + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func fetchHealth() async {
        guard let req = makeRequest(path: "/health") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 200 {
                let h = try decoder.decode(AgentHealth.self, from: data)
                self.health = h
                if let remoteAuto = h.autoApprove {
                    self.autoApprove = remoteAuto
                }
                if let activeId = self.activeProfileId,
                   let idx = self.profiles.firstIndex(where: { $0.id == activeId }),
                   self.profiles[idx].provider == nil,
                   let remoteProvider = h.provider {
                    self.provider = remoteProvider
                    self.profiles[idx].provider = remoteProvider
                    if let remoteLMURL = h.lmStudioBaseURL, !remoteLMURL.isEmpty {
                        self.lmStudioBaseURL = remoteLMURL
                        self.profiles[idx].lmStudioBaseURL = remoteLMURL
                    }
                    if remoteProvider == .lmStudio, !h.model.isEmpty {
                        self.model = h.model
                        self.lmStudioModel = h.model
                        self.profiles[idx].model = h.model
                        self.profiles[idx].lmStudioModel = h.model
                    }
                    self.persistProfiles()
                }
                self.isConnected = true
                self.connectionError = nil
            } else if http.statusCode == 401 {
                self.isConnected = false
                self.connectionError = "Auth token mismatch (401). Scan QR or update token."
            } else {
                self.isConnected = false
                self.connectionError = "HTTP \(http.statusCode)"
            }
        } catch {
            self.isConnected = false
            self.connectionError = "Cannot reach \(displayHostName)"
        }
    }

    var displayedTask: GhostMacTaskRecord? {
        guard !isComposingNewChat else { return nil }
        let targetId = selectedTaskId ?? status?.activeTaskId
        if let targetId {
            if let detail = selectedTaskDetail, detail.id == targetId {
                return detail
            }
            if let found = status?.tasks.first(where: { $0.id == targetId }) {
                return found
            }
        }
        if let first = status?.tasks.first {
            if let detail = selectedTaskDetail, detail.id == first.id {
                return detail
            }
            return first
        }
        return nil
    }

    func startNewChat() {
        isComposingNewChat = true
        selectedTaskId = nil
        selectedTaskDetail = nil
        feedbackMessage = nil
    }

    func selectTask(_ id: UUID) {
        isComposingNewChat = false
        selectedTaskId = id
        feedbackMessage = nil
        if let full = status?.tasks.first(where: { $0.id == id && $0.isSummaryOnly != true }) {
            selectedTaskDetail = full
        } else if selectedTaskDetail?.id != id {
            selectedTaskDetail = nil
        }
        Task { await fetchTaskDetail(id) }
    }

    func fetchTaskDetail(_ id: UUID) async {
        guard let req = makeRequest(path: "/tasks?id=\(id.uuidString)") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let record = try? decoder.decode(GhostMacTaskRecord.self, from: data) {
                if !isComposingNewChat && (selectedTaskId == nil || selectedTaskId == id) {
                    self.selectedTaskDetail = record
                }
            }
        } catch {}
    }

    func deleteTask(_ id: UUID) async {
        guard let req = makeRequest(path: "/tasks?id=\(id.uuidString)", method: "DELETE") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                if http.statusCode == 404 {
                    feedbackMessage = "Update the agent on \(activeProfileName) to delete chats."
                    return
                }
                if let res = try? decoder.decode(SimpleResponse.self, from: data), !res.ok {
                    feedbackMessage = res.message
                    return
                }
            }
            if selectedTaskId == id { selectedTaskId = nil }
            if selectedTaskDetail?.id == id { selectedTaskDetail = nil }
            await fetchStatus()
        } catch {
            feedbackMessage = "Failed to delete chat: \(error.localizedDescription)"
        }
    }

    func compactTask(_ id: UUID? = nil) async {
        isCompacting = true
        feedbackMessage = nil
        defer { isCompacting = false }
        let targetId = id ?? displayedTask?.id
        let payload = TaskCompactRequest(taskId: targetId)
        guard let body = try? JSONEncoder().encode(payload),
              var req = makeRequest(path: "/tasks/compact", method: "POST", body: body) else { return }
        req.timeoutInterval = 180
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
                feedbackMessage = "Update the agent on \(activeProfileName) to compact context."
                return
            }
            if let res = try? decoder.decode(SimpleResponse.self, from: data) {
                feedbackMessage = res.message
            }
            await fetchStatus()
        } catch {
            feedbackMessage = "Compaction failed: \(error.localizedDescription)"
        }
    }

    func fetchStatus() async {
        var path = "/status?compact=1"
        if !isComposingNewChat, let tid = selectedTaskId ?? status?.activeTaskId {
            path += "&taskId=\(tid.uuidString)"
        }
        guard let req = makeRequest(path: path) else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                let decoded = try decoder.decode(AgentStatusResponse.self, from: data)
                self.status = decoded
                syncSelectedTask(from: decoded)
                handleNotifications(for: decoded)
            }
        } catch {}
    }

    private func syncSelectedTask(from decoded: AgentStatusResponse) {
        guard !isComposingNewChat else { return }
        if let selectedId = selectedTaskId, !decoded.tasks.contains(where: { $0.id == selectedId }) {
            selectedTaskId = nil
            selectedTaskDetail = nil
        }
        let desiredId = selectedTaskId ?? decoded.activeTaskId ?? decoded.tasks.first?.id
        guard let desiredId else {
            selectedTaskDetail = nil
            return
        }
        if let sel = decoded.selectedTask, sel.id == desiredId {
            selectedTaskDetail = sel
        } else if let full = decoded.tasks.first(where: { $0.id == desiredId && $0.isSummaryOnly != true }) {
            selectedTaskDetail = full
        } else if selectedTaskDetail?.id != desiredId {
            Task { await fetchTaskDetail(desiredId) }
        }
    }

    func fetchFallbackScreen() async {
        guard let req = makeRequest(path: "/screen?width=1920&quality=0.85") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200, let img = UIImage(data: data) {
                self.fallbackImage = img
                self.screenError = nil
            }
        } catch {}
    }

    func sendPrompt(_ prompt: String) async {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSendingPrompt = true
        feedbackMessage = nil
        defer { isSendingPrompt = false }
        guard await prepareDevice() else { return }

        let payload = PromptRequest(prompt: trimmed, model: model, maxSteps: GhostMacDefaults.clampMaxSteps(maxSteps), provider: provider)
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/prompt", method: "POST", body: body) else { return }

        do {
            let (data, _) = try await session.data(for: req)
            var ok = true
            if let res = try? decoder.decode(SimpleResponse.self, from: data) {
                feedbackMessage = res.ok ? nil : res.message
                ok = res.ok
            }
            if ok {
                isComposingNewChat = false
                selectedTaskId = nil
                selectedTaskDetail = nil
            }
            await refreshAll()
        } catch {
            feedbackMessage = "Failed to send prompt: \(error.localizedDescription)"
        }
    }

    func sendFollowUp(_ message: String, taskId: UUID? = nil) async {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSendingPrompt = true
        feedbackMessage = nil
        defer { isSendingPrompt = false }
        guard await prepareDevice() else { return }

        let payload = FollowUpRequest(taskId: taskId ?? selectedTaskId ?? status?.activeTaskId, message: trimmed, maxSteps: GhostMacDefaults.clampMaxSteps(maxSteps))
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/followup", method: "POST", body: body) else { return }

        do {
            let (data, _) = try await session.data(for: req)
            var ok = true
            if let res = try? decoder.decode(SimpleResponse.self, from: data) {
                feedbackMessage = res.ok ? nil : res.message
                ok = res.ok
            }
            if ok {
                isComposingNewChat = false
                if let tid = payload.taskId {
                    selectedTaskId = tid
                }
            }
            await refreshAll()
        } catch {
            feedbackMessage = "Failed to send follow-up: \(error.localizedDescription)"
        }
    }

    func sendApproval(id: UUID, approved: Bool, note: String? = nil) async {
        let payload = ApprovalDecisionRequest(approvalId: id, approved: approved, note: note)
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/approve", method: "POST", body: body) else { return }
        _ = try? await session.data(for: req)
        await refreshAll()
    }

    func createSchedule(name: String, prompt: String, intervalMinutes: Int) async {
        let payload = ScheduleCreateRequest(name: name, prompt: prompt, intervalMinutes: intervalMinutes)
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/schedules", method: "POST", body: body) else { return }
        _ = try? await session.data(for: req)
        await refreshAll()
    }

    func toggleSchedule(id: UUID, enabled: Bool) async {
        let payload = ScheduleToggleRequest(id: id, enabled: enabled)
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/schedules/toggle", method: "POST", body: body) else { return }
        _ = try? await session.data(for: req)
        await refreshAll()
    }

    func deleteSchedule(id: UUID) async {
        guard let req = makeRequest(path: "/schedules?id=\(id.uuidString)", method: "DELETE") else { return }
        _ = try? await session.data(for: req)
        await refreshAll()
    }

    func stopTask() async {
        guard let req = makeRequest(path: "/stop", method: "POST") else { return }
        _ = try? await session.data(for: req)
        await refreshAll()
    }

    /// Queues manual input events so rapid typing and key combos arrive in strict FIFO order.
    func enqueueInput(_ input: ManualInputRequest) {
        if input.action == "type",
           input.pressEnter != true,
           let newText = input.text,
           let last = inputQueue.last,
           last.action == "type",
           last.pressEnter != true,
           let lastText = last.text {
            inputQueue[inputQueue.count - 1] = ManualInputRequest(
                action: "type",
                text: lastText + newText,
                pressEnter: false
            )
        } else {
            inputQueue.append(input)
        }

        if inputDrainTask == nil {
            inputDrainTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled, !self.inputQueue.isEmpty {
                    let next = self.inputQueue.removeFirst()
                    await self.sendInput(next)
                }
                // A cancelled drain has already been replaced; don't clear its successor.
                guard !Task.isCancelled else { return }
                self.inputDrainTask = nil
            }
        }
    }

    func sendInput(_ input: ManualInputRequest) async {
        guard let body = try? JSONEncoder().encode(input),
              let req = makeRequest(path: "/input", method: "POST", body: body) else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200,
               let res = try? decoder.decode(SimpleResponse.self, from: data) {
                feedbackMessage = res.message
            }
        } catch {
            guard !Task.isCancelled else { return }
            feedbackMessage = "Input failed: \(error.localizedDescription)"
        }
    }

    func saveRemoteSecrets(_ secrets: [String: String]) async -> Bool {
        guard !secrets.isEmpty,
              let body = try? JSONEncoder().encode(secrets),
              let req = makeRequest(path: "/secrets", method: "POST", body: body) else { return false }
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    func fetchLMStudioModels(baseURL: String? = nil) async {
        isLoadingModels = true
        modelsError = nil
        defer { isLoadingModels = false }

        let target = GhostMacURL.normalizeOpenAIBase(baseURL ?? lmStudioBaseURL)
        let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? target
        guard var req = makeRequest(path: "/models?baseURL=\(encoded)") else {
            modelsError = "Invalid server URL."
            return
        }
        req.timeoutInterval = 60 // the agent may need to start LM Studio first
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 200, let decoded = try? decoder.decode(AvailableModelsResponse.self, from: data) {
                if decoded.ok {
                    availableLMStudioModels = decoded.models
                    if decoded.models.isEmpty {
                        modelsError = "No chat models found in LM Studio."
                    }
                } else {
                    availableLMStudioModels = []
                    modelsError = decoded.error ?? "Could not list LM Studio models."
                }
            } else if http.statusCode == 404 {
                modelsError = "Update GhostMacAgent on \(displayHostName) to browse LM Studio models."
            } else {
                modelsError = "Could not fetch models (HTTP \(http.statusCode))."
            }
        } catch {
            modelsError = "Could not reach \(displayHostName) to list LM Studio models."
        }
    }

    /// Starts the helper app if this phone is selected and it isn't running yet.
    private func prepareDevice() async -> Bool {
        guard isThisPhone else { return true }
        guard !PhoneAgentLink.apiKey.isEmpty else {
            feedbackMessage = "Add your Gemini API key in Settings to use this phone."
            return false
        }
        await fetchHealth()
        if !isConnected {
            guard await UIApplication.shared.open(PhoneAgentLink.launchURL) else {
                feedbackMessage = "GhostMac Helper isn't installed. Install it from a Mac with scripts/install-iphone.sh."
                return false
            }
            // The helper takes the screen for a moment, then hands it back.
            for _ in 0..<40 where !isConnected {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if UIApplication.shared.applicationState == .active { await fetchHealth() }
            }
        }
        guard isConnected else {
            feedbackMessage = "GhostMac Helper couldn't start. If this phone has restarted, connect it once to a Mac with Xcode, then try again."
            return false
        }
        await sendPhoneSettings()
        return true
    }

    private func sendPhoneSettings() async {
        let update = ConfigUpdateRequest(model: model, autoApprove: autoApprove, maxSteps: maxSteps)
        guard let body = try? JSONEncoder().encode(update),
              let request = makeRequest(path: "/config", method: "POST", body: body) else { return }
        _ = try? await session.data(for: request)
    }

    func pushRemoteConfig(
        apiKey: String?,
        model: String,
        autoApprove: Bool? = nil,
        maxSteps: Int? = nil,
        lmStudioApiKey: String? = nil
    ) async -> String {
        if let maxSteps {
            self.maxSteps = GhostMacDefaults.clampMaxSteps(maxSteps)
        }
        self.model = model
        saveSettings()
        if isThisPhone {
            if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                PhoneAgentLink.apiKey = key
            }
            if let autoApprove { self.autoApprove = autoApprove }
            if isConnected { await sendPhoneSettings() }
            return "Saved on this phone"
        }
        videoStream.connect(httpBaseURL: normalizedBaseURL, token: token)
        let keyToSend = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? apiKey : nil
        let lmKeyToSend = (lmStudioApiKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? lmStudioApiKey : nil
        let payload = ConfigUpdateRequest(
            apiKey: keyToSend,
            model: self.model,
            autoApprove: autoApprove ?? self.autoApprove,
            maxSteps: self.maxSteps,
            provider: self.provider,
            lmStudioBaseURL: self.lmStudioBaseURL,
            lmStudioApiKey: lmKeyToSend
        )
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/config", method: "POST", body: body) else {
            return "Invalid server URL"
        }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                await fetchHealth()
                return "Saved to \(displayHostName)"
            }
            if let res = try? decoder.decode(SimpleResponse.self, from: data) {
                return res.message
            }
            return "Failed to save remote config"
        } catch {
            return "Could not reach \(displayHostName)"
        }
    }
}
