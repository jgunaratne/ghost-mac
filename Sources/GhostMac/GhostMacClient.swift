import AppKit
import CoreImage.CIFilterBuiltins
import Foundation
import GhostMacShared
import Security
import UserNotifications

@MainActor
final class GhostMacClient: ObservableObject {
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
    @Published var isStartingLocalAgent = false
    @Published var health: AgentHealth?
    @Published var status: AgentStatusResponse?
    @Published var screenImage: NSImage?
    @Published var screenError: String?
    @Published var connectionError: String?
    @Published var feedbackMessage: String?
    @Published var isSendingPrompt = false
    @Published var isCompacting = false
    @Published var lastUpdated: Date?
    @Published var popoverInteractMode = true
    @Published var selectedTaskId: UUID?
    @Published var isComposingNewChat = false
    @Published var selectedTaskDetail: GhostMacTaskRecord?

    let videoStream = H264VideoStreamClient()

    private var pollTask: Task<Void, Never>?
    private var backgroundWatchTask: Task<Void, Never>?
    private var inputQueue: [ManualInputRequest] = []
    private var inputDrainTask: Task<Void, Never>?
    private var activeViewers = 0
    private var lastNotifiedApprovalId: UUID?
    private var lastObservedState: AgentRunState = .idle
    private let session: URLSession
    private let decoder: JSONDecoder

    init() {
        let defaults = UserDefaults.standard
        let fileToken = TokenStore.loadToken()

        var loadedProfiles: [MacProfile] = []
        if let data = defaults.data(forKey: "ghostmac.profiles"),
           let decoded = try? JSONDecoder().decode([MacProfile].self, from: data),
           !decoded.isEmpty {
            loadedProfiles = decoded
        } else {
            let initialURL: String
            if let savedURL = defaults.string(forKey: "studio.serverURL"), !savedURL.isEmpty {
                initialURL = savedURL
            } else {
                let legacyHost = defaults.string(forKey: "studio.host") ?? GhostMacDefaults.defaultHost
                let legacyPort = defaults.integer(forKey: "studio.port")
                let port = legacyPort > 0 ? legacyPort : GhostMacDefaults.defaultPort
                initialURL = "http://\(legacyHost):\(port)"
            }
            let savedToken = defaults.string(forKey: "studio.token") ?? ""
            let initialToken = savedToken.isEmpty ? fileToken : savedToken
            let initialModel = defaults.string(forKey: "studio.model") ?? GhostMacDefaults.defaultModel
            loadedProfiles = [
                MacProfile(name: "Work Mac", serverURL: initialURL, token: initialToken, model: initialModel)
            ]
        }

        // This Mac is always available in the device list alongside saved remote Macs.
        if !loadedProfiles.contains(where: { Self.isLocalServerURL($0.serverURL) }) {
            loadedProfiles.append(MacProfile(
                name: "This Mac",
                serverURL: GhostMacDefaults.localAgentBaseURL,
                token: ""
            ))
        }

        let savedActiveStr = defaults.string(forKey: "ghostmac.activeProfileId") ?? ""
        let active = loadedProfiles.first(where: { $0.id.uuidString == savedActiveStr }) ?? loadedProfiles[0]

        self.profiles = loadedProfiles
        self.activeProfileId = active.id
        self.profileName = active.name
        self.serverURL = active.serverURL
        self.token = Self.isLocalServerURL(active.serverURL)
            ? fileToken
            : (active.token.isEmpty ? fileToken : active.token)
        let activeProvider = active.provider ?? GhostMacDefaults.defaultProvider
        self.provider = activeProvider
        self.model = active.model
        self.lmStudioBaseURL = active.lmStudioBaseURL ?? GhostMacDefaults.defaultLMStudioBaseURL
        self.geminiModel = active.geminiModel ?? (activeProvider == .gemini ? active.model : GhostMacDefaults.defaultModel)
        self.lmStudioModel = active.lmStudioModel ?? (activeProvider == .lmStudio ? active.model : GhostMacDefaults.defaultLMStudioModel)
        self.maxSteps = GhostMacDefaults.clampMaxSteps(active.maxSteps ?? GhostMacDefaults.defaultMaxSteps)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 10
        self.session = URLSession(configuration: cfg)

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        persistProfiles()
        requestNotificationPermission()
        startBackgroundWatcher()
    }

    /// True when a server URL points to the local GhostMacAgent on this Mac.
    nonisolated static func isLocalServerURL(_ raw: String) -> Bool {
        let normalized = GhostMacURL.normalizeHTTPBase(raw).lowercased()
        let port = GhostMacDefaults.defaultPort
        return normalized == "http://127.0.0.1:\(port)" || normalized == "http://localhost:\(port)"
    }

    var isThisMac: Bool { Self.isLocalServerURL(serverURL) }

    func isThisMac(_ profile: MacProfile) -> Bool { Self.isLocalServerURL(profile.serverURL) }

    func localAgentAppURL() -> URL? {
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("GhostMacAgent.app"),
            URL(fileURLWithPath: "/Applications/GhostMacAgent.app")
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    var canLaunchLocalAgent: Bool { localAgentAppURL() != nil }

    /// For This Mac, the local agent is launched on demand if installed.
    var canSend: Bool { isConnected || (isThisMac && canLaunchLocalAgent) }

    /// Ensures the local GhostMacAgent.app is running and reachable when This Mac is selected.
    func ensureLocalAgentRunning() async -> Bool {
        guard isThisMac else { return isConnected }
        let fileToken = TokenStore.loadToken()
        if !fileToken.isEmpty {
            token = fileToken
        }
        await fetchHealth()
        if isConnected { return true }

        if token.isEmpty {
            var bytes = [UInt8](repeating: 0, count: 24)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let generated = bytes.map { String(format: "%02x", $0) }.joined()
            TokenStore.saveToken(generated)
            token = generated
        }

        if isStartingLocalAgent {
            for _ in 0..<20 where isStartingLocalAgent && !isConnected {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            return isConnected
        }

        let alreadyRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: GhostMacDefaults.localAgentBundleID).isEmpty
        if !alreadyRunning {
            guard let appURL = localAgentAppURL() else {
                connectionError = "GhostMacAgent.app is not installed. Run scripts/deploy.sh --local-only."
                return false
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            isStartingLocalAgent = true
            defer { isStartingLocalAgent = false }
            do {
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            } catch {
                connectionError = "Could not launch GhostMacAgent: \(error.localizedDescription)"
                return false
            }
            for _ in 0..<15 where !isConnected {
                try? await Task.sleep(nanoseconds: 400_000_000)
                await fetchHealth()
            }
        } else {
            isStartingLocalAgent = true
            defer { isStartingLocalAgent = false }
            for _ in 0..<10 where !isConnected {
                try? await Task.sleep(nanoseconds: 300_000_000)
                await fetchHealth()
            }
        }

        if !isConnected && connectionError == nil {
            connectionError = "Could not reach GhostMacAgent on this Mac."
        }
        return isConnected
    }

    var activeProfileName: String {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? displayHostName : trimmed
    }

    private func persistProfiles() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: "ghostmac.profiles")
        }
        if let activeProfileId {
            defaults.set(activeProfileId.uuidString, forKey: "ghostmac.activeProfileId")
        }
    }

    func selectProfile(_ id: UUID) {
        guard let target = profiles.first(where: { $0.id == id }) else { return }
        activeProfileId = target.id
        profileName = target.name
        serverURL = target.serverURL
        token = isThisMac(target) ? TokenStore.loadToken() : target.token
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

        // Reset live view state for the newly selected Mac
        inputQueue.removeAll()
        inputDrainTask?.cancel()
        inputDrainTask = nil
        isConnected = false
        health = nil
        status = nil
        screenImage = nil
        screenError = nil
        connectionError = nil
        feedbackMessage = nil
        selectedTaskId = nil
        isComposingNewChat = false
        selectedTaskDetail = nil
        isCompacting = false
        lastNotifiedApprovalId = nil
        lastObservedState = .idle

        if activeViewers > 0 {
            if isThisMac {
                videoStream.disconnect()
            } else {
                videoStream.connect(httpBaseURL: normalizedBaseURL, token: token)
            }
        }
        if isThisMac {
            Task { _ = await ensureLocalAgentRunning() }
        } else {
            Task { await refreshAll() }
        }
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
            token: cleanToken.isEmpty ? TokenStore.loadToken() : cleanToken,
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
        guard let target = profiles.first(where: { $0.id == id }), !isThisMac(target), profiles.count > 1 else { return }
        profiles.removeAll { $0.id == id }
        persistProfiles()
        if activeProfileId == id, let first = profiles.first {
            selectProfile(first.id)
        }
    }

    var needsAttention: Bool {
        status?.pendingApproval != nil || status?.state == .awaitingApproval
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func startBackgroundWatcher() {
        backgroundWatchTask?.cancel()
        backgroundWatchTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if self.activeViewers == 0 {
                    await self.fetchHealth()
                    if self.isConnected {
                        await self.fetchStatus()
                    }
                }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    private func postLocalNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func checkNotifications(for newStatus: AgentStatusResponse) {
        if let approval = newStatus.pendingApproval, approval.id != lastNotifiedApprovalId {
            lastNotifiedApprovalId = approval.id
            postLocalNotification(
                title: "GhostMac Needs Your Approval",
                body: "\(approval.title) — \(approval.detail)"
            )
            NSSound.beep()
        } else if newStatus.pendingApproval == nil {
            lastNotifiedApprovalId = nil
        }

        if lastObservedState == .running && newStatus.state == .idle,
           let summary = newStatus.lastSummary, !summary.isEmpty {
            postLocalNotification(
                title: "GhostMac Task Completed",
                body: String(summary.prefix(160))
            )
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

    func saveLocalSettings() {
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
            let local = isThisMac
            profiles[idx].name = cleanName.isEmpty ? (local ? "This Mac" : displayHostName) : cleanName
            profiles[idx].serverURL = local ? GhostMacDefaults.localAgentBaseURL : normalized
            profiles[idx].token = local ? "" : cleanToken
            profiles[idx].model = cleanModel
            profiles[idx].maxSteps = cleanMaxSteps
            profiles[idx].provider = provider
            profiles[idx].lmStudioBaseURL = cleanLMURL
            profiles[idx].geminiModel = geminiModel
            profiles[idx].lmStudioModel = lmStudioModel
        }
        persistProfiles()
    }

    func beginViewing() {
        activeViewers += 1
        if pollTask == nil {
            startPolling()
        }
        if isThisMac && !isConnected && !isStartingLocalAgent && canLaunchLocalAgent {
            Task { _ = await ensureLocalAgentRunning() }
        }
    }

    func endViewing() {
        activeViewers = max(0, activeViewers - 1)
        if activeViewers == 0 {
            stopPolling()
        }
    }

    func startPolling() {
        stopPolling()
        if !isThisMac {
            videoStream.connect(httpBaseURL: normalizedBaseURL, token: token)
        }
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshAll()
                let isRunning = (self.status?.state == .running) || (self.health?.state == .running)
                let intervalNs: UInt64 = isRunning ? 800_000_000 : 1_800_000_000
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
            if !isThisMac {
                if health?.screenRecordingGranted == true {
                    if !videoStream.isStreaming {
                        videoStream.connectIfNeeded(httpBaseURL: normalizedBaseURL, token: token)
                        await fetchScreenFallback()
                    }
                } else {
                    screenError = "Screen Recording permission not granted on \(displayHostName)."
                }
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
                self.connectionError = "Auth token mismatch (401). Check Settings."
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
        } catch {
            // Keep existing cached record or summary
        }
    }

    func deleteTask(_ id: UUID) async {
        guard let req = makeRequest(path: "/tasks?id=\(id.uuidString)", method: "DELETE") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                if http.statusCode == 404 {
                    feedbackMessage = "Update GhostMacAgent on \(displayHostName) to delete chats."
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

    func renameTask(_ id: UUID, title: String) async {
        let payload = TaskRenameRequest(taskId: id, title: title)
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/tasks/rename", method: "POST", body: body) else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
                feedbackMessage = "Update GhostMacAgent on \(displayHostName) to rename chats."
                return
            }
            if let res = try? decoder.decode(SimpleResponse.self, from: data), !res.ok {
                feedbackMessage = res.message
                return
            }
            await fetchStatus()
        } catch {
            feedbackMessage = "Failed to rename chat: \(error.localizedDescription)"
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
                feedbackMessage = "Update GhostMacAgent on \(displayHostName) to compact context."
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
                checkNotifications(for: decoded)
            }
        } catch {
            // Keep last known status
        }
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

    func fetchScreenFallback() async {
        guard let req = makeRequest(path: "/screen?width=1920&quality=0.85") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 200, let img = NSImage(data: data) {
                self.screenImage = img
                self.screenError = nil
                self.lastUpdated = Date()
            } else if let simple = try? decoder.decode(SimpleResponse.self, from: data) {
                self.screenError = simple.message
            }
        } catch {
            // Ignore transient frame drop
        }
    }

    @discardableResult
    func sendPrompt(_ prompt: String) async -> Bool {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        isSendingPrompt = true
        feedbackMessage = nil
        defer { isSendingPrompt = false }

        if isThisMac, !(await ensureLocalAgentRunning()) {
            feedbackMessage = connectionError ?? "Could not start GhostMacAgent on this Mac."
            return false
        }

        let payload = PromptRequest(prompt: trimmed, model: model, maxSteps: GhostMacDefaults.clampMaxSteps(maxSteps), provider: provider)
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/prompt", method: "POST", body: body) else { return false }

        do {
            let (data, _) = try await session.data(for: req)
            let ok: Bool
            if let res = try? decoder.decode(SimpleResponse.self, from: data) {
                feedbackMessage = res.ok ? nil : res.message
                ok = res.ok
            } else {
                ok = true
            }
            if ok {
                isComposingNewChat = false
                selectedTaskId = nil
                selectedTaskDetail = nil
            }
            await refreshAll()
            return ok
        } catch {
            feedbackMessage = "Failed to send prompt: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func sendFollowUp(_ message: String, taskId: UUID? = nil) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        isSendingPrompt = true
        feedbackMessage = nil
        defer { isSendingPrompt = false }

        if isThisMac, !(await ensureLocalAgentRunning()) {
            feedbackMessage = connectionError ?? "Could not start GhostMacAgent on this Mac."
            return false
        }

        let payload = FollowUpRequest(taskId: taskId ?? selectedTaskId ?? status?.activeTaskId, message: trimmed, maxSteps: GhostMacDefaults.clampMaxSteps(maxSteps))
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/followup", method: "POST", body: body) else { return false }

        do {
            let (data, _) = try await session.data(for: req)
            let ok: Bool
            if let res = try? decoder.decode(SimpleResponse.self, from: data) {
                feedbackMessage = res.ok ? nil : res.message
                ok = res.ok
            } else {
                ok = true
            }
            if ok {
                isComposingNewChat = false
                if let tid = payload.taskId {
                    selectedTaskId = tid
                }
            }
            await refreshAll()
            return ok
        } catch {
            feedbackMessage = "Failed to send follow-up: \(error.localizedDescription)"
            return false
        }
    }

    func sendApproval(id: UUID, approved: Bool, note: String? = nil) async {
        let payload = ApprovalDecisionRequest(approvalId: id, approved: approved, note: note)
        guard let body = try? JSONEncoder().encode(payload),
              let req = makeRequest(path: "/approve", method: "POST", body: body) else { return }
        _ = try? await session.data(for: req)
        await refreshAll()
    }

    func stopTask() async {
        guard let req = makeRequest(path: "/stop", method: "POST") else { return }
        _ = try? await session.data(for: req)
        await refreshAll()
    }

    /// Queues manual input events so clicks, rapid typing, and key combos arrive in strict FIFO order.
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
                self.inputDrainTask = nil
            }
        }
    }

    func sendInput(_ input: ManualInputRequest) async {
        guard let body = try? JSONEncoder().encode(input),
              let req = makeRequest(path: "/input", method: "POST", body: body) else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                if let res = try? decoder.decode(SimpleResponse.self, from: data) {
                    feedbackMessage = res.message
                } else {
                    feedbackMessage = "Input failed (HTTP \(http.statusCode))"
                }
            }
        } catch {
            if !Task.isCancelled {
                feedbackMessage = "Input failed: \(error.localizedDescription)"
            }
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
        saveLocalSettings()
        if isThisMac {
            videoStream.disconnect()
            if !(await ensureLocalAgentRunning()) {
                return connectionError ?? "Could not start GhostMacAgent on this Mac."
            }
        } else {
            videoStream.connect(httpBaseURL: normalizedBaseURL, token: token)
        }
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
            return "Could not reach \(displayHostName): \(error.localizedDescription)"
        }
    }

    func pairingQRCodeImage() -> NSImage? {
        let qrURL = isThisMac
            ? "http://\(ProcessInfo.processInfo.hostName):\(GhostMacDefaults.defaultPort)"
            : normalizedBaseURL
        let payload = PairingPayload(
            name: activeProfileName,
            serverURL: qrURL,
            token: token,
            model: model,
            provider: provider,
            lmStudioBaseURL: lmStudioBaseURL
        )
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
