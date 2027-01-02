import GhostMacShared
import SwiftUI

struct ContentView: View {
    @ObservedObject var client: RemoteClient
    @ObservedObject var videoStream: H264VideoStreamClient
    @StateObject private var speech = SpeechRecognizer()
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab = 0
    @State private var showScreenDrawer = true

    @State private var promptText = ""
    @State private var showSettings = false
    @State private var showQuickFill = false
    @State private var showFullscreen = false
    @State private var showQRScanner = false
    @State private var apiKeyDraft = ""
    @State private var lmStudioApiKeyDraft = ""
    @State private var maxStepsDraft = ""
    @State private var settingsFeedback: String?

    @State private var interactMode = false
    @State private var rightClickNext = false
    @State private var manualTypeText = ""
    @State private var lastTapPoint: CGPoint?
    @State private var inlineZoomScale: CGFloat = 1.0
    @State private var inlinePanOffset: CGSize = .zero

    // New schedule sheet
    @State private var showNewSchedule = false
    @State private var schedName = ""
    @State private var schedPrompt = ""
    @State private var schedIntervalMinutes = 60

    var isRunning: Bool {
        let st = client.status?.state ?? client.health?.state
        return st == .running || st == .awaitingApproval
    }

    var activeTask: GhostMacTaskRecord? {
        client.displayedTask
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            agentTab
                .tabItem {
                    Label("Agent", systemImage: "sparkles.tv")
                }
                .tag(0)

            tasksTab
                .tabItem {
                    Label("Tasks", systemImage: "checklist")
                }
                .badge(client.status?.pendingApproval != nil ? "!" : nil)
                .tag(1)

            schedulesTab
                .tabItem {
                    Label("Schedules", systemImage: "clock.arrow.2.circlepath")
                }
                .tag(2)
        }
        .sheet(isPresented: $showSettings) {
            settingsSheet
        }
        .sheet(isPresented: $showQuickFill) {
            QuickFillSheet(
                targetName: client.activeProfileName,
                sendInput: { req in await client.sendInput(req) },
                saveAgentSecrets: { secrets in await client.saveRemoteSecrets(secrets) }
            )
        }
        .fullScreenCover(isPresented: $showFullscreen) {
            fullscreenDisplay
        }
        .onAppear {
            client.startPolling()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                client.startPolling()
            } else if phase == .background {
                speech.stop()
                client.stopPolling()
            }
        }
    }

    // MARK: - Tab 1: Live Agent (Muse-style)

    private var agentTab: some View {
        NavigationStack {
            VStack(spacing: 10) {
                if let approval = client.status?.pendingApproval {
                    approvalCard(approval)
                }

                if client.isThisPhone {
                    phoneCard
                } else if showScreenDrawer {
                    displayCard
                    if interactMode && client.isConnected {
                        manualControlBar
                    }
                }

                if let h = client.health, (!h.screenRecordingGranted || !h.accessibilityGranted) {
                    permissionsBanner(h)
                }

                threadAndActivityView

                if let msg = client.feedbackMessage ?? speech.errorMessage, !msg.isEmpty {
                    let isInfo = msg.hasPrefix("Compacted") || msg.hasPrefix("Chat context is already compact") || msg.hasPrefix("Copied")
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(isInfo ? Color.accentColor : Color.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                promptBar
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .navigationTitle(client.activeProfileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Menu {
                        ForEach(client.profiles) { profile in
                            Button {
                                client.selectProfile(profile.id)
                            } label: {
                                if profile.id == client.activeProfileId {
                                    Label(profile.name, systemImage: "checkmark")
                                } else if client.isPhone(profile) {
                                    Label(profile.name, systemImage: "iphone")
                                } else {
                                    Text(profile.name)
                                }
                            }
                        }
                        Divider()
                        Button {
                            client.addNewProfile(name: "Home Mac", serverURL: "http://macmini.local:7821", token: client.token)
                            showSettings = true
                        } label: {
                            Label("Add Mac…", systemImage: "plus")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(client.canSend ? (isRunning ? Color.blue : Color.green) : Color.red)
                                .frame(width: 8, height: 8)
                            Text(client.activeProfileName)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .fixedSize()
                        .accessibilityLabel("\(client.activeProfileName), \(client.canSend ? (isRunning ? "running task" : "ready") : "offline")")
                        .accessibilityHint("Switch between this phone and your saved Macs, or add a new Mac")
                    }
                }
                if !client.isThisPhone {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showScreenDrawer.toggle()
                            }
                        } label: {
                            Image(systemName: showScreenDrawer ? "rectangle.compress.vertical" : "display")
                        }
                        .accessibilityLabel(showScreenDrawer ? "Hide live display" : "Show live display")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                        settingsFeedback = nil
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
        }
    }

    private func approvalCard(_ approval: PendingApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                    .foregroundStyle(.orange)
                Text("Approval Needed: \(approval.title)")
                    .font(.subheadline.weight(.semibold))
            }
            Text(approval.detail)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(4)

            HStack(spacing: 8) {
                Button {
                    Task { await client.sendApproval(id: approval.id, approved: true) }
                } label: {
                    Label("Continue", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.small)

                Button {
                    Task { await client.sendApproval(id: approval.id, approved: false) }
                } label: {
                    Label("Deny", systemImage: "xmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)

                if !client.isThisPhone {
                    Button {
                        showScreenDrawer = true
                        interactMode = true
                    } label: {
                        Image(systemName: "hand.tap")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Take over screen manually")
                }
            }
        }
        .padding(14)
        .ghostGlassCard(cornerRadius: 18, interactive: true, tint: .orange)
    }

    private var phoneCard: some View {
        HStack(alignment: .top, spacing: 12) {
            if let image = client.fallbackImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("The last screen GhostMac saw")
            } else {
                Image(systemName: "iphone")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(phoneCardTitle)
                    .font(.subheadline.weight(.semibold))
                Text(phoneCardDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var phoneCardTitle: String {
        if client.status?.pendingApproval != nil { return "Waiting for you" }
        if isRunning { return "Paused while GhostMac is open" }
        return client.isSendingPrompt ? "Starting…" : "Controls this phone"
    }

    private var phoneCardDetail: String {
        if client.status?.pendingApproval != nil {
            return "If you need to do a step yourself, do it in the other app, then come back and tap Continue."
        }
        if isRunning {
            return "Leave GhostMac to let the task continue, or tap Stop to end it."
        }
        return "Send a task and Gemini will tap, type and swipe to do it. Screenshots go to Gemini. Open GhostMac at any time to pause."
    }

    private func permissionsBanner(_ h: AgentHealth) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Permissions needed on \(client.displayHostName)", systemImage: "hand.raised.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
            Text("On \(client.displayHostName), open System Settings → Privacy & Security and enable /Applications/GhostMacAgent.app in:")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if !h.screenRecordingGranted {
                Text("• Screen & System Audio Recording (live video & Gemini vision)")
                    .font(.caption2)
            }
            if !h.accessibilityGranted {
                Text("• Accessibility (mouse & keyboard control)")
                    .font(.caption2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var threadAndActivityView: some View {
        let chatList = client.status?.tasks ?? []
        let headerTitle = client.isComposingNewChat ? "New Chat" : (activeTask?.title ?? "Gemini Neon")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Menu {
                    Button {
                        client.startNewChat()
                    } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                    if !chatList.isEmpty {
                        Divider()
                        ForEach(chatList) { task in
                            Button {
                                client.selectTask(task.id)
                            } label: {
                                let title = task.title.count > 44 ? String(task.title.prefix(43)) + "…" : task.title
                                let suffix = task.state == .running ? " (running)" : " (\(task.effectiveMessageCount))"
                                if !client.isComposingNewChat && task.id == activeTask?.id {
                                    Label(title + suffix, systemImage: "checkmark")
                                } else {
                                    Text(title + suffix)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(headerTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Current chat: \(headerTitle)")
                .accessibilityHint("Switch between chats or start a new chat")

                Button {
                    client.startNewChat()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.body.weight(.semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.regular)
                .disabled(client.isComposingNewChat)
                .accessibilityLabel("Start a new chat")

                if let task = activeTask {
                    let liveLogs = (task.id == client.status?.activeTaskId && !((client.status?.logs ?? []).isEmpty)) ? client.status?.logs : nil
                    let effectiveLogs = liveLogs ?? task.logs
                    Menu {
                        Button {
                            copyText(task.formattedTranscript(logsOverride: liveLogs, includeSteps: false), notice: "Copied chat to clipboard.")
                        } label: {
                            Label("Copy Chat", systemImage: "doc.on.doc")
                        }
                        .disabled(task.messages.isEmpty && effectiveLogs.isEmpty)

                        if !effectiveLogs.isEmpty {
                            Button {
                                copyText(task.formattedTranscript(logsOverride: liveLogs, includeSteps: true), notice: "Copied chat and steps to clipboard.")
                            } label: {
                                Label("Copy Chat & Steps", systemImage: "list.bullet.rectangle")
                            }
                        }

                        Divider()

                        Button {
                            Task { await client.compactTask(task.id) }
                        } label: {
                            Label("Compact Context", systemImage: "arrow.down.right.and.arrow.up.left")
                        }
                        .disabled(isRunning || client.isCompacting)

                        Divider()

                        Button(role: .destructive) {
                            Task { await client.deleteTask(task.id) }
                        } label: {
                            Label("Delete Chat", systemImage: "trash")
                        }
                        .disabled(isRunning && task.id == client.status?.activeTaskId)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .controlSize(.regular)
                    .accessibilityLabel("Chat actions")
                }
            }

            if let task = activeTask, !client.isComposingNewChat {
                HStack(alignment: .center, spacing: 8) {
                    statePill(task.state)
                    Text("\(task.effectiveMessageCount) \(task.effectiveMessageCount == 1 ? "msg" : "msgs")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if client.isCompacting {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Compacting…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        let tokens = task.estimatedTokens ?? (task.messages.isEmpty ? nil : ContextManager.estimateTokens(for: task))
                        let limit = (task.contextLimit ?? 0) > 0 ? task.contextLimit : ContextManager.contextLimit(provider: client.provider)
                        if let tokens, let limit, limit > 0 {
                            Text("~\(ContextManager.formatTokenCount(tokens)) / \(ContextManager.formatTokenCount(limit)) tokens")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Double(tokens) >= Double(limit) * 0.72 ? .orange : .secondary)
                        }
                    }
                }
                .padding(.horizontal, 2)
            }

            if client.isComposingNewChat {
                ContentUnavailableView(
                    "New Chat",
                    systemImage: "square.and.pencil",
                    description: Text(client.isThisPhone
                        ? "Speak or type a goal below to start a fresh thread on this phone."
                        : "Speak or type a goal below to start a fresh thread with clean context.")
                )
            } else if let task = activeTask, (!task.messages.isEmpty || !task.logs.isEmpty) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(task.messages) { msg in
                                HStack {
                                    if msg.role == "user" { Spacer(minLength: 36) }
                                    Group {
                                        if msg.role == "user" {
                                            Text(msg.text)
                                                .font(.subheadline)
                                        } else {
                                            MarkdownText(msg.text, font: .subheadline)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(msg.role == "user" ? Color.accentColor : Color(.tertiarySystemBackground))
                                    .foregroundStyle(msg.role == "user" ? .white : .primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                    .textSelection(.enabled)
                                    .contextMenu {
                                        Button {
                                            copyText(msg.text, notice: "Copied message to clipboard.")
                                        } label: {
                                            Label("Copy Message", systemImage: "doc.on.doc")
                                        }
                                        Button {
                                            copyText(task.formattedTranscript(includeSteps: false), notice: "Copied chat to clipboard.")
                                        } label: {
                                            Label("Copy Entire Chat", systemImage: "doc.on.doc.fill")
                                        }
                                    }
                                    if msg.role != "user" { Spacer(minLength: 24) }
                                }
                            }

                            if !task.logs.isEmpty {
                                DisclosureGroup("Steps (\(task.logs.count))") {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(task.logs.suffix(20)) { entry in
                                            HStack(alignment: .top, spacing: 6) {
                                                Image(systemName: icon(for: entry.kind))
                                                    .font(.caption2)
                                                    .foregroundStyle(color(for: entry.kind))
                                                    .frame(width: 14)
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(entry.title)
                                                        .font(.caption.weight(.medium))
                                                    if let detail = entry.detail, !detail.isEmpty {
                                                        Text(detail)
                                                            .font(.caption2)
                                                            .foregroundStyle(.secondary)
                                                    }
                                                }
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                    .padding(.top, 6)
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color(.tertiarySystemBackground).opacity(0.7))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }

                            Color.clear
                                .frame(height: 1)
                                .id("chat-bottom")
                        }
                        .padding(12)
                    }
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .onAppear {
                        DispatchQueue.main.async {
                            proxy.scrollTo("chat-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: task.id) { _, _ in
                        DispatchQueue.main.async {
                            proxy.scrollTo("chat-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: task.messages.count) { _, _ in
                        DispatchQueue.main.async {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo("chat-bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: task.logs.count) { _, _ in
                        DispatchQueue.main.async {
                            proxy.scrollTo("chat-bottom", anchor: .bottom)
                        }
                    }
                }
            } else if activeTask?.isSummaryOnly == true {
                ProgressView("Loading chat…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Ready for Gemini Neon",
                    systemImage: "sparkles.tv",
                    description: Text(client.isThisPhone
                        ? "Speak or type a goal below, then leave the screen alone while Gemini works."
                        : "Speak or type a goal below — your Mac will work on it in the background even if you close this app.")
                )
            }
        }
    }

    // MARK: - Tab 2: Task Inbox

    private var tasksTab: some View {
        NavigationStack {
            Group {
                if let tasks = client.status?.tasks, !tasks.isEmpty {
                    List {
                        ForEach(tasks) { task in
                            Button {
                                client.selectTask(task.id)
                                selectedTab = 0
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(task.title)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        statePill(task.state)
                                    }
                                    if let summary = task.lastSummary, !summary.isEmpty {
                                        Text(summary)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Text("\(task.effectiveMessageCount) msgs • \(task.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                let id = tasks[idx].id
                                Task { await client.deleteTask(id) }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Tasks Yet",
                        systemImage: "checklist",
                        description: Text("Tasks you send to Gemini Neon will appear here so you can review results or send follow-ups anytime.")
                    )
                }
            }
            .navigationTitle("Task Inbox")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        client.startNewChat()
                        selectedTab = 0
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("Start a new chat")
                }
            }
            .refreshable {
                await client.refreshAll()
            }
        }
    }

    // MARK: - Tab 3: Recurring Schedules

    private var schedulesTab: some View {
        NavigationStack {
            Group {
                if client.isThisPhone {
                    ContentUnavailableView(
                        "Not Available on This Phone",
                        systemImage: "clock.arrow.2.circlepath",
                        description: Text("Schedules run on your Macs. Choose a Mac to see or add them.")
                    )
                } else if let schedules = client.status?.schedules, !schedules.isEmpty {
                    List {
                        ForEach(schedules) { sched in
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(sched.name)
                                        .font(.headline)
                                    Text(sched.prompt)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                    HStack(spacing: 8) {
                                        Text("Every \(formatInterval(sched.intervalMinutes))")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.blue)
                                        if let next = sched.nextRunAt, sched.enabled {
                                            Text("Next: \(next.formatted(date: .omitted, time: .shortened))")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                                Toggle("Enable \(sched.name)", isOn: Binding(
                                    get: { sched.enabled },
                                    set: { newVal in
                                        Task { await client.toggleSchedule(id: sched.id, enabled: newVal) }
                                    }
                                ))
                                .labelsHidden()
                            }
                            .padding(.vertical, 2)
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                let id = schedules[idx].id
                                Task { await client.deleteSchedule(id: id) }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Scheduled Tasks",
                        systemImage: "clock.arrow.2.circlepath",
                        description: Text("Tap + to schedule recurring autonomous tasks on this Mac.")
                    )
                }
            }
            .navigationTitle("Schedules")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        schedName = ""
                        schedPrompt = ""
                        schedIntervalMinutes = 60
                        showNewSchedule = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add scheduled task")
                    .disabled(client.isThisPhone)
                }
            }
            .sheet(isPresented: $showNewSchedule) {
                NavigationStack {
                    Form {
                        Section("Task Details") {
                            TextField("Name (e.g. Morning Summary)", text: $schedName)
                            TextField("Prompt for Gemini Neon…", text: $schedPrompt, axis: .vertical)
                                .lineLimit(3...6)
                        }
                        Section("Repeat Interval") {
                            Picker("Run every", selection: $schedIntervalMinutes) {
                                Text("15 minutes").tag(15)
                                Text("30 minutes").tag(30)
                                Text("1 hour").tag(60)
                                Text("6 hours").tag(360)
                                Text("12 hours").tag(720)
                                Text("24 hours").tag(1440)
                            }
                        }
                    }
                    .navigationTitle("New Schedule")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showNewSchedule = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                let p = schedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !p.isEmpty else { return }
                                showNewSchedule = false
                                Task {
                                    await client.createSchedule(name: schedName, prompt: p, intervalMinutes: schedIntervalMinutes)
                                }
                            }
                            .disabled(schedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Live Display & Direct Control

    private var displayCard: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.black)
                .frame(height: 225)
                .overlay {
                    ZoomableRemoteScreenView(
                        videoStream: videoStream,
                        fallbackImage: client.fallbackImage,
                        placeholderText: client.connectionError ?? client.screenError ?? videoStream.lastError ?? "Connecting to \(client.displayHostName)…",
                        isConnected: client.isConnected,
                        interactionEnabled: interactMode,
                        lastTapPoint: lastTapPoint,
                        zoomScale: $inlineZoomScale,
                        panOffset: $inlinePanOffset,
                        onTap: { location, size in
                            handleTap(location: location, size: size)
                        },
                        onNonInteractiveTap: {
                            if videoStream.isStreaming || client.fallbackImage != nil {
                                showFullscreen = true
                            }
                        }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                }
                .overlay(alignment: .bottomTrailing) {
                    if interactMode && inlineZoomScale > 1.01 {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                inlineZoomScale = 1.0
                                inlinePanOffset = .zero
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .font(.caption2.weight(.semibold))
                                Text(String(format: "%.1f×", inlineZoomScale))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .ghostSolidControl(in: Capsule())
                        }
                        .padding(10)
                        .accessibilityLabel("Reset zoom to 1x")
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(interactMode ? Color.cyan : Color.clear, lineWidth: 2)
                )

            GhostGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        interactMode.toggle()
                        if !interactMode {
                            rightClickNext = false
                            withAnimation(.easeOut(duration: 0.18)) {
                                inlineZoomScale = 1.0
                                inlinePanOffset = .zero
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: interactMode ? "hand.tap.fill" : "hand.tap")
                                .font(.caption.weight(.semibold))
                            Text(interactMode ? "Control On" : "Control")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .ghostSolidControl(in: Capsule(), fill: interactMode ? GhostMacTheme.primaryAction : nil)
                    }
                    .accessibilityLabel(interactMode ? "Direct screen control enabled" : "Enable direct screen control")

                    if isRunning {
                        Button {
                            Task { await client.stopTask() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "stop.fill")
                                    .font(.caption)
                                Text("Stop")
                                    .font(.caption.weight(.bold))
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .ghostSolidControl(in: Capsule(), fill: GhostMacTheme.destructive)
                        }
                        .accessibilityLabel("Stop running task")
                    }

                    Button {
                        showQuickFill = true
                    } label: {
                        Image(systemName: "key.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .ghostSolidControl(in: Circle())
                    }
                    .accessibilityLabel("Quick Fill passwords and 2FA")

                    Button {
                        showFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .ghostSolidControl(in: Circle())
                    }
                    .accessibilityLabel("Expand display to full screen")
                }
            }
            .padding(10)
        }
    }

    private var fullscreenDisplay: some View {
        FullscreenRemoteDisplayView(
            client: client,
            videoStream: videoStream,
            isPresented: $showFullscreen,
            rightClickNext: $rightClickNext,
            lastTapPoint: lastTapPoint,
            onTap: { location, size in
                handleTap(location: location, size: size)
            }
        )
    }

    private var manualControlBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("Type directly onto \(client.activeProfileName)…", text: $manualTypeText)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .ghostGlassCapsule(interactive: true)
                    .submitLabel(.send)
                    .onSubmit { sendManualText(pressEnter: true) }

                GhostGlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        Button("Type") { sendManualText(pressEnter: false) }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .ghostGlassCapsule(interactive: true)
                            .disabled(manualTypeText.isEmpty)
                            .accessibilityLabel("Type text onto \(client.activeProfileName)")
                        Button("⌫") {
                            client.enqueueInput(ManualInputRequest(action: "key", keys: ["delete"]))
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 40, minHeight: 36)
                        .ghostGlassCapsule(interactive: true)
                        .accessibilityLabel("Press Delete key")
                        Button("⏎") {
                            client.enqueueInput(ManualInputRequest(action: "key", keys: ["return"]))
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 40, minHeight: 36)
                        .ghostGlassCapsule(interactive: true)
                        .accessibilityLabel("Press Return key")
                    }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                GhostGlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        glassKeyButton(rightClickNext ? "Right-Click ✓" : "Right-Click", accessibilityLabel: "Right click on next tap", tint: rightClickNext ? GhostMacTheme.primaryAction : nil) {
                            rightClickNext.toggle()
                        }
                        glassKeyButton("Esc", accessibilityLabel: "Press Escape key") {
                            client.enqueueInput(ManualInputRequest(action: "key", keys: ["escape"]))
                        }
                        glassKeyButton("Tab", accessibilityLabel: "Press Tab key") {
                            client.enqueueInput(ManualInputRequest(action: "key", keys: ["tab"]))
                        }
                        glassKeyButton("⌘Space", accessibilityLabel: "Open Spotlight") {
                            client.enqueueInput(ManualInputRequest(action: "key", keys: ["command", "space"]))
                        }
                        glassKeyButton("↑", accessibilityLabel: "Scroll up") {
                            client.enqueueInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: 5))
                        }
                        glassKeyButton("↓", accessibilityLabel: "Scroll down") {
                            client.enqueueInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: -5))
                        }
                    }
                }
            }
        }
        .padding(10)
        .ghostGlassCard(cornerRadius: 16)
    }

    private func glassKeyButton(_ title: String, accessibilityLabel: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(minWidth: 40, minHeight: 36)
                .ghostSolidControl(in: Capsule(), fill: tint)
        }
        .accessibilityLabel(accessibilityLabel)
    }

    private var promptBar: some View {
        GhostGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    speech.toggleRecording { text in
                        promptText = text
                    }
                } label: {
                    Image(systemName: speech.isRecording ? "mic.fill" : "mic")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .ghostSolidControl(in: Circle(), fill: speech.isRecording ? GhostMacTheme.destructive : nil)
                }
                .disabled(!client.canSend)
                .accessibilityLabel(speech.isRecording ? "Stop voice dictation" : "Start voice dictation")

                HStack(alignment: .bottom, spacing: 6) {
                    TextField(activeTask != nil ? "Follow up or speak a task…" : "Tell Gemini Neon what to do…", text: $promptText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .lineLimit(1...6)
                        .padding(.vertical, 8)
                        .submitLabel(.send)
                        .disabled(!client.canSend || client.isSendingPrompt)
                        .onSubmit { submitPrompt(newTask: false) }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .ghostGlassCapsule(interactive: true)

                if isRunning {
                    Button {
                        Task { await client.stopTask() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 44, height: 44)
                            .ghostSolidControl(in: Circle(), fill: GhostMacTheme.destructive)
                    }
                    .accessibilityLabel("Stop running task")
                } else {
                    Button {
                        submitPrompt(newTask: false)
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .frame(width: 44, height: 44)
                            .ghostSolidControl(in: Circle(), fill: (!client.canSend || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt) ? nil : GhostMacTheme.primaryAction)
                    }
                    .disabled(!client.canSend || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
                    .accessibilityLabel("Send prompt")
                }
            }
        }
    }

    // MARK: - Settings

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Devices") {
                    ForEach(client.profiles) { profile in
                        Button {
                            client.selectProfile(profile.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name)
                                        .foregroundStyle(.primary)
                                    Text(client.isPhone(profile) ? "Controlled by Gemini on this device" : profile.serverURL)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if profile.id == client.activeProfileId {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets where client.profiles.count > 1 {
                            client.deleteProfile(client.profiles[idx].id)
                        }
                    }

                    Button {
                        client.addNewProfile(name: "Home Mac", serverURL: "http://macmini.local:7821", token: client.token)
                        settingsFeedback = "Added Home Mac — update its URL & token below."
                    } label: {
                        Label("Add Another Mac", systemImage: "plus.circle")
                    }

                    Button {
                        showQRScanner = true
                    } label: {
                        Label("Scan Pairing QR Code", systemImage: "qrcode.viewfinder")
                    }
                }

                if !client.isThisPhone {
                    Section("Selected Mac Connection") {
                        TextField("Name (e.g. Work Mac, Home Mac)", text: $client.profileName)
                        TextField("http://studio.local:7821 or https://...", text: $client.serverURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Shared Bearer Token", text: $client.token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    if !client.isThisPhone {
                        Picker("Provider", selection: Binding(
                            get: { client.provider },
                            set: { newProvider in
                                client.setProvider(newProvider)
                                if newProvider == .lmStudio {
                                    Task { await client.fetchLMStudioModels() }
                                }
                            }
                        )) {
                            ForEach(ModelProvider.allCases) { provider in
                                Text(provider.displayName).tag(provider)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    if client.provider == .lmStudio {
                        TextField(GhostMacDefaults.defaultLMStudioBaseURL, text: $client.lmStudioBaseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("LM Studio server URL")
                    }

                    HStack {
                        TextField(client.provider.defaultModel, text: $client.model)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Model")
                        if client.provider == .lmStudio {
                            if !client.availableLMStudioModels.isEmpty {
                                Menu("Choose") {
                                    ForEach(client.availableLMStudioModels) { item in
                                        Button(item.label) {
                                            client.model = item.id
                                        }
                                    }
                                }
                            }
                            Button {
                                Task { await client.fetchLMStudioModels(baseURL: client.lmStudioBaseURL) }
                            } label: {
                                if client.isLoadingModels {
                                    ProgressView()
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(client.isLoadingModels)
                            .accessibilityLabel("Refresh LM Studio models")
                        }
                    }

                    HStack {
                        Text("Max Steps")
                        Spacer()
                        TextField("\(GhostMacDefaults.defaultMaxSteps)", text: $maxStepsDraft)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                            .accessibilityLabel("Maximum steps per run")
                            .onChange(of: maxStepsDraft) { _, newValue in
                                let digits = newValue.filter(\.isNumber)
                                if digits != newValue {
                                    maxStepsDraft = digits
                                }
                                if let parsed = Int(digits) {
                                    client.maxSteps = GhostMacDefaults.clampMaxSteps(parsed)
                                }
                            }
                    }
                    if client.provider == .gemini {
                        SecureField(hasGeminiKey ? "•••••••• (configured)" : "Gemini API Key", text: $apiKeyDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField(client.health?.hasLMStudioApiKey == true ? "•••••••• (configured)" : "API Key (optional for local LM Studio)", text: $lmStudioApiKeyDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Toggle("Auto-approve actions", isOn: Binding(
                        get: { client.autoApprove },
                        set: { newValue in
                            client.autoApprove = newValue
                            Task {
                                _ = await client.pushRemoteConfig(apiKey: nil, model: client.model, autoApprove: newValue)
                            }
                        }
                    ))
                } header: {
                    Text("AI Model")
                } footer: {
                    if client.provider == .lmStudio {
                        Text((client.modelsError ?? "Use a vision + tool-use model (e.g. qwen4-35b-a3b). The URL is resolved on your Mac.") + " Max steps per run: 1–\(GhostMacDefaults.maxAllowedSteps) (default \(GhostMacDefaults.defaultMaxSteps)).")
                    } else {
                        Text("Max steps per run: 1–\(GhostMacDefaults.maxAllowedSteps) (default \(GhostMacDefaults.defaultMaxSteps)).")
                    }
                }

                if let settingsFeedback {
                    Section {
                        Text(settingsFeedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showSettings = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let parsedSteps = Int(maxStepsDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                                ?? GhostMacDefaults.defaultMaxSteps
                            let clampedSteps = GhostMacDefaults.clampMaxSteps(parsedSteps)
                            maxStepsDraft = String(clampedSteps)
                            let msg = await client.pushRemoteConfig(
                                apiKey: apiKeyDraft.isEmpty ? nil : apiKeyDraft,
                                model: client.model,
                                maxSteps: clampedSteps,
                                lmStudioApiKey: lmStudioApiKeyDraft.isEmpty ? nil : lmStudioApiKeyDraft
                            )
                            settingsFeedback = msg
                            if msg.hasPrefix("Saved") {
                                apiKeyDraft = ""
                                lmStudioApiKeyDraft = ""
                                showSettings = false
                            }
                        }
                    }
                }
            }
            .onAppear {
                maxStepsDraft = String(client.maxSteps)
                if client.provider == .lmStudio {
                    Task { await client.fetchLMStudioModels() }
                }
            }
            .onChange(of: client.activeProfileId) { _, _ in
                maxStepsDraft = String(client.maxSteps)
                apiKeyDraft = ""
                lmStudioApiKeyDraft = ""
                if client.provider == .lmStudio {
                    Task { await client.fetchLMStudioModels() }
                }
            }
            .sheet(isPresented: $showQRScanner) {
                NavigationStack {
                    QRScannerView { code in
                        showQRScanner = false
                        if client.applyPairingJSON(code) {
                            settingsFeedback = "Paired with \(client.displayHostName)!"
                        } else {
                            settingsFeedback = "Invalid pairing QR code."
                        }
                    }
                    .navigationTitle("Scan QR Code")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showQRScanner = false }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private var hasGeminiKey: Bool {
        client.isThisPhone ? !PhoneAgentLink.apiKey.isEmpty : client.health?.hasApiKey == true
    }

    private func handleTap(location: CGPoint, size: CGSize) {
        let dw = client.health?.displayWidth ?? 1440
        let dh = client.health?.displayHeight ?? 2560
        guard let norm = DisplayCoordinateMapper.normalize(
            pointX: location.x,
            pointY: location.y,
            viewWidth: size.width,
            viewHeight: size.height,
            displayWidth: dw,
            displayHeight: dh
        ) else { return }

        lastTapPoint = location
        let action = rightClickNext ? "right_click" : "click"
        rightClickNext = false
        client.enqueueInput(ManualInputRequest(action: action, x: norm.x, y: norm.y))
        Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            if lastTapPoint == location {
                lastTapPoint = nil
            }
        }
    }

    private func sendManualText(pressEnter: Bool) {
        let text = manualTypeText
        guard !text.isEmpty else { return }
        manualTypeText = ""
        client.enqueueInput(ManualInputRequest(action: "type", text: text, pressEnter: pressEnter))
    }

    private func copyText(_ text: String, notice: String) {
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        client.feedbackMessage = notice
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if client.feedbackMessage == notice {
                client.feedbackMessage = nil
            }
        }
    }

    private func submitPrompt(newTask: Bool) {
        guard !isRunning else { return }
        speech.stop()
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        promptText = ""
        Task {
            if !newTask, let tid = activeTask?.id {
                await client.sendFollowUp(text, taskId: tid)
            } else {
                await client.sendPrompt(text)
            }
        }
    }

    private func statePill(_ state: AgentRunState) -> some View {
        let (label, bg): (String, Color) = {
            switch state {
            case .running: return ("Running", GhostMacTheme.primaryAction)
            case .awaitingApproval: return ("Approval", GhostMacTheme.warning)
            case .error: return ("Error", GhostMacTheme.destructive)
            case .stopping: return ("Stopping", GhostMacTheme.neutral)
            case .idle: return ("Done", GhostMacTheme.success)
            }
        }()
        return Text(label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(bg)
            .foregroundStyle(.white)
            .clipShape(Capsule())
    }

    private func formatInterval(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes)m" }
        let hrs = minutes / 60
        return hrs == 1 ? "1 hr" : "\(hrs) hrs"
    }

    private func icon(for kind: LogEntryKind) -> String {
        switch kind {
        case .info: return "info.circle"
        case .thought: return "sparkles"
        case .action: return "cursorarrow.click.2"
        case .result: return "checkmark.circle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func color(for kind: LogEntryKind) -> Color {
        switch kind {
        case .info: return .secondary
        case .thought: return .purple
        case .action: return .blue
        case .result: return .green
        case .error: return .red
        }
    }
}
