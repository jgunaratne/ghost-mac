import AppKit
import GhostMacShared
import SwiftUI

struct GhostMacPopoverView: View {
    @ObservedObject var client: GhostMacClient
    @ObservedObject var videoStream: H264VideoStreamClient
    var manageViewingLifecycle: Bool = true
    var onOpenSettings: (() -> Void)? = nil
    var onOpenQuickFill: (() -> Void)? = nil
    var onOpenExpandedViewer: (() -> Void)? = nil
    var onFocusDisplay: (() -> Void)? = nil
    var onClosePopover: (() -> Void)? = nil
    @Environment(\.openWindow) private var openWindow
    @State private var promptText = ""
    @State private var showActivity = true
    @State private var showSteps = false
    @State private var clickMode: String = "click" // "click", "double_click", "right_click"
    @State private var lastClickIndicator: CGPoint?

    private var interactMode: Bool {
        client.popoverInteractMode
    }

    var isRunning: Bool {
        let st = client.status?.state ?? client.health?.state
        return st == .running || st == .awaitingApproval
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            mainView
        }
        .padding(14)
        .frame(width: 480)
        // Opaque backing so windows behind the popover can't wash out icons and text.
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .onAppear {
            if manageViewingLifecycle {
                client.beginViewing()
            }
        }
        .onDisappear {
            if manageViewingLifecycle {
                client.endViewing()
            }
        }
        .onChange(of: showActivity) { _, _ in
            invalidatePopoverShadow()
        }
        .onChange(of: client.isThisMac) { _, _ in
            invalidatePopoverShadow()
        }
        .onChange(of: isRunning) { _, running in
            if running { showSteps = true }
        }
    }

    private func openSettingsWindow() {
        if let onOpenSettings {
            onOpenSettings()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
    }

    private func openQuickFillWindow() {
        if let onOpenQuickFill {
            onOpenQuickFill()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "quick-fill")
        }
    }

    private func invalidatePopoverShadow() {
        DispatchQueue.main.async {
            for win in NSApp.windows where win.isVisible
                && win.title != "GhostMac Display"
                && win.title != "GhostMac Settings"
                && win.title != "GhostMac Quick Fill" {
                win.invalidateShadow()
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor.opacity(0.18))
                    .overlay(Circle().stroke(statusColor.opacity(0.35), lineWidth: 1))
                    .frame(width: 28, height: 28)
                Image(systemName: client.isThisMac
                      ? (isRunning ? "sparkles" : "laptopcomputer")
                      : (client.isConnected ? (isRunning ? "sparkles" : "desktopcomputer") : "wifi.slash"))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(statusColor)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Menu {
                    ForEach(client.profiles) { profile in
                        Button {
                            client.selectProfile(profile.id)
                        } label: {
                            if profile.id == client.activeProfileId {
                                Label(profile.name, systemImage: "checkmark")
                            } else if client.isThisMac(profile) {
                                Label(profile.name, systemImage: "laptopcomputer")
                            } else {
                                Text(profile.name)
                            }
                        }
                    }
                    Divider()
                    Button {
                        client.addNewProfile(name: "Home Mac", serverURL: "http://macmini.local:7821", token: client.token)
                        openSettingsWindow()
                    } label: {
                        Label("Add Mac…", systemImage: "plus")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(client.activeProfileName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary.opacity(0.75))
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Active Mac: \(client.activeProfileName)")
                .accessibilityHint("Switch between saved Macs or add a new Mac")

                Text(headerSubtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                if isRunning {
                    Button {
                        Task { await client.stopTask() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(GhostMacProminentButtonStyle(fill: GhostMacTheme.destructive))
                    .help("Stop running Gemini Neon task")
                    .accessibilityLabel("Stop running Gemini Neon task")
                }

                toolbarIconButton(
                    systemName: "key.fill",
                    isActive: false,
                    help: "Quick Fill Passwords & 2FA"
                ) {
                    openQuickFillWindow()
                }

                if !client.isThisMac {
                    toolbarIconButton(systemName: "arrow.up.left.and.arrow.down.right", help: "Expand to full screen") {
                        if let onOpenExpandedViewer {
                            onOpenExpandedViewer()
                        } else {
                            NSApp.activate(ignoringOtherApps: true)
                            openWindow(id: "expanded-viewer")
                        }
                    }
                }

                toolbarIconButton(
                    systemName: "gearshape",
                    isActive: false,
                    help: "Settings & Saved Macs"
                ) {
                    openSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }

    private func toolbarIconButton(systemName: String, isActive: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.callout.weight(.semibold))
                .foregroundStyle(isActive ? .white : .primary)
                .frame(width: 30, height: 30)
                .background(isActive ? GhostMacTheme.primaryAction : Color.primary.opacity(0.09))
                .overlay(
                    Circle().stroke(Color.primary.opacity(isActive ? 0 : 0.14), lineWidth: 1)
                )
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var statusColor: Color {
        guard client.canSend else { return GhostMacTheme.destructiveForeground }
        if client.needsAttention { return GhostMacTheme.warningForeground }
        if let h = client.health, (h.needsApiKey || !h.screenRecordingGranted || !h.accessibilityGranted) {
            return GhostMacTheme.warningForeground
        }
        return isRunning ? GhostMacTheme.primaryForeground : GhostMacTheme.successForeground
    }

    private var headerSubtitle: String {
        if client.isThisMac {
            if client.isStartingLocalAgent {
                return "Starting local agent…"
            }
            if !client.isConnected {
                return client.canLaunchLocalAgent ? "Ready • starts on demand" : (client.connectionError ?? "Agent not installed")
            }
            if client.needsAttention {
                return "Approval needed"
            }
            if isRunning {
                let step = client.status?.stepCount ?? client.health?.stepCount ?? 0
                let maxS = client.status?.maxSteps ?? client.maxSteps
                return "Running • Step \(step) of \(maxS)"
            }
            return "Local • Ready"
        }
        if !client.isConnected {
            return client.connectionError ?? "Offline"
        }
        if client.needsAttention {
            return "Approval needed"
        }
        if isRunning {
            let step = client.status?.stepCount ?? client.health?.stepCount ?? 0
            let maxS = client.status?.maxSteps ?? client.maxSteps
            return "Running • Step \(step) of \(maxS)"
        }
        if let h = client.health {
            let mode = videoStream.isStreaming ? "Live H.264" : "Snapshot"
            return "\(mode) • \(h.displayWidth)×\(h.displayHeight)"
        }
        return "Connected"
    }

    private var mainView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if client.isThisMac {
                thisMacCard
            } else {
                miniDisplayView
            }

            if let approval = client.status?.pendingApproval {
                approvalBanner(approval)
            }

            if !client.isThisMac && interactMode && client.isConnected {
                manualControlBar
            }

            if let h = client.health {
                if h.needsApiKey {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text("Gemini API key not configured on \(client.activeProfileName).")
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Set Key") {
                            openSettingsWindow()
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.42), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                } else if !h.screenRecordingGranted || !h.accessibilityGranted {
                    permissionsChecklistCard(h)
                }
            }

            promptInputBar

            if let msg = client.feedbackMessage, !msg.isEmpty {
                let isInfo = msg.hasPrefix("Compacted") || msg.hasPrefix("Chat context is already compact") || msg.hasPrefix("Copied")
                let tint: Color = isInfo ? .accentColor : .red
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isInfo ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(tint)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        client.feedbackMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss message")
                    .accessibilityLabel("Dismiss alert message")
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tint.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(tint.opacity(0.45), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Alert: \(msg)")
            }

            activityLogView

            Divider()
                .opacity(0.6)

            HStack(spacing: 12) {
                Button {
                    Task { await client.refreshAll() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("r", modifiers: .command)
                .accessibilityLabel("Refresh connection and status")

                Spacer()

                Text(client.model)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("\(client.provider.displayName): \(client.model)")

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("Quit GhostMac")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.top, 2)
        }
    }

    private var thisMacCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: isRunning ? "sparkles.tv.fill" : "laptopcomputer")
                .font(.title)
                .foregroundStyle(isRunning ? GhostMacTheme.primaryForeground : .secondary)
                .frame(width: 34, height: 34)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(thisMacCardTitle)
                    .font(.subheadline.weight(.semibold))
                Text(thisMacCardDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            if client.isStartingLocalAgent {
                ProgressView()
                    .controlSize(.small)
            } else if !client.isConnected && client.canLaunchLocalAgent {
                Button("Start") {
                    Task { _ = await client.ensureLocalAgentRunning() }
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var thisMacCardTitle: String {
        if client.status?.pendingApproval != nil { return "Waiting for you" }
        if client.isStartingLocalAgent { return "Starting local agent…" }
        if isRunning { return "Controlling this Mac" }
        if client.isConnected { return "Controls this Mac" }
        return client.canLaunchLocalAgent ? "Ready to control this Mac" : "GhostMacAgent not installed"
    }

    private var thisMacCardDetail: String {
        if client.status?.pendingApproval != nil {
            return "Review the request below to approve or deny the next step."
        }
        if !client.isConnected && !client.canLaunchLocalAgent {
            return "Run scripts/deploy.sh --local-only to install GhostMacAgent.app on this Mac."
        }
        if isRunning {
            return "Use Stop above or click the GhostMac menu bar icon at any time to stop."
        }
        let providerName = client.provider == .gemini ? "Gemini" : "LM Studio"
        return "This popover closes when a task starts so \(providerName) can see and control your screen. Screenshots go to \(providerName)."
    }

    private var miniDisplayView: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.92))
                .frame(height: 390)
                .overlay {
                    ZStack {
                        H264DisplayView(streamClient: videoStream)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .padding(2)
                            .opacity(videoStream.isStreaming ? 1 : 0)

                        if !videoStream.isStreaming {
                            if let img = client.screenImage {
                                Image(nsImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                    .padding(2)
                            } else if !client.isConnected {
                                VStack(spacing: 8) {
                                    Image(systemName: "wifi.slash")
                                        .font(.title2)
                                        .foregroundStyle(Color.white.opacity(0.88))
                                        .accessibilityHidden(true)
                                    Text("Waiting for \(client.activeProfileName)…")
                                        .font(.callout)
                                        .foregroundStyle(Color.white.opacity(0.92))
                                }
                            } else {
                                VStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                        .colorScheme(.dark)
                                    Text(client.screenError ?? videoStream.lastError ?? "Connecting to live display…")
                                        .font(.footnote)
                                        .foregroundStyle(Color.white.opacity(0.90))
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 20)
                                }
                            }
                        }

                        if interactMode {
                            GeometryReader { geo in
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture { location in
                                        handleDisplayTap(location: location, size: geo.size)
                                    }
                                SecondaryClickCatcher { location in
                                    handleDisplayTap(location: location, size: geo.size, action: "right_click")
                                }
                                if let pt = lastClickIndicator {
                                    Circle()
                                        .stroke(Color.accentColor, lineWidth: 2)
                                        .frame(width: 24, height: 24)
                                        .position(pt)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                )

            // High-contrast floating HUD pills over video canvas
            HStack {
                if videoStream.isStreaming {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(GhostMacTheme.liveDot)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        Text("LIVE")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.76))
                    .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 1))
                    .clipShape(Capsule())
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Live video stream active")
                }

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        client.popoverInteractMode.toggle()
                        if !client.popoverInteractMode { clickMode = "click" }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: interactMode ? "cursorarrow.click.2" : "eye")
                            .font(.caption.weight(.semibold))
                        Text(interactMode ? "Interactive" : "View Only")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.76))
                    .overlay(
                        Capsule().stroke(interactMode ? Color.accentColor : Color.white.opacity(0.28), lineWidth: 1.2)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.borderless)
                .help("Toggle direct click, typing & scroll control")
                .accessibilityLabel(interactMode ? "Interactive control enabled" : "View only mode")
                .accessibilityHint("Toggle direct click, typing, and scroll control on \(client.activeProfileName)")
            }
            .padding(10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live display of \(client.activeProfileName)")
    }

    private var promptInputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Image(systemName: "sparkles")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(height: 26)
                .padding(.leading, 4)
                .accessibilityHidden(true)

            let hasSelectedChat = client.displayedTask != nil
            TextField(
                hasSelectedChat
                    ? "Follow up with \(client.provider == .gemini ? "Gemini Neon" : client.model)…"
                    : "Ask \(client.provider == .gemini ? "Gemini Neon" : client.model) to do something…",
                text: $promptText,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(1...6)
            .padding(.vertical, 4)
            .frame(minHeight: 26)
            .disabled(!client.canSend || client.isSendingPrompt)
            .accessibilityLabel(hasSelectedChat ? "Follow-up prompt for Gemini Neon" : "Prompt for Gemini Neon")
            .onSubmit {
                submitPrompt(newTask: false)
            }

            if isRunning {
                Button {
                    Task { await client.stopTask() }
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, GhostMacTheme.destructive)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .help("Stop Gemini Neon")
                .accessibilityLabel("Stop running task")
            } else {
                Button {
                    submitPrompt(newTask: false)
                } label: {
                    let isDisabled = !client.canSend || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt
                    Image(systemName: "arrow.up")
                        .font(.callout.weight(.bold))
                        .foregroundStyle(isDisabled ? Color.primary.opacity(0.45) : .white)
                        .frame(width: 26, height: 26)
                        .background(isDisabled ? Color.primary.opacity(0.10) : GhostMacTheme.primaryAction)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!client.canSend || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
                .help("Send prompt")
                .accessibilityLabel("Send prompt")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.055))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func approvalBanner(_ approval: PendingApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Approval Needed: \(approval.title)")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(approval.detail)
                .font(.footnote.monospaced())
                .foregroundStyle(.primary.opacity(0.86))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Approve / Continue") {
                    Task { await client.sendApproval(id: approval.id, approved: true) }
                }
                .buttonStyle(GhostMacProminentButtonStyle(fill: GhostMacTheme.primaryAction))

                Button("Deny") {
                    Task { await client.sendApproval(id: approval.id, approved: false) }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.42), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Approval needed: \(approval.title)")
    }

    private var activityLogView: some View {
        let selected = client.displayedTask
        let isViewingActive = selected != nil && selected?.id == client.status?.activeTaskId
        let taskLogs: [AgentLogEntry] = {
            if let selected {
                if isViewingActive, let live = client.status?.logs, !live.isEmpty {
                    return live
                }
                return selected.logs
            }
            return []
        }()
        let chatList = client.status?.tasks ?? []
        let rawTitle = client.isComposingNewChat ? "New Chat" : (selected?.title ?? "Chat")
        let displayTitle = rawTitle.count > 34 ? String(rawTitle.prefix(33)) + "…" : rawTitle
        let displayTokens: Int? = {
            guard let task = selected else { return nil }
            if let est = task.estimatedTokens { return est }
            return task.messages.isEmpty ? nil : ContextManager.estimateTokens(for: task)
        }()
        let displayLimit: Int? = {
            guard let task = selected else { return nil }
            if let lim = task.contextLimit, lim > 0 { return lim }
            return displayTokens != nil ? ContextManager.contextLimit(provider: client.provider) : nil
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showActivity.toggle()
                    }
                } label: {
                    Image(systemName: showActivity ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showActivity ? "Collapse chat" : "Expand chat")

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
                                let title = task.title.count > 48 ? String(task.title.prefix(47)) + "…" : task.title
                                let suffix = task.state == .running ? " (running)" : " (\(task.effectiveMessageCount))"
                                if !client.isComposingNewChat && task.id == selected?.id {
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
                            .font(.callout)
                        Text(displayTitle)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .menuIndicator(.hidden)
                .controlSize(.large)
                .layoutPriority(-1)
                .help("Switch between chats (\(chatList.count)) or start a new chat")
                .accessibilityLabel("Current chat: \(rawTitle)")

                Button {
                    client.startNewChat()
                } label: {
                    Label("New", systemImage: "square.and.pencil")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .fixedSize()
                .disabled(client.isComposingNewChat)
                .help("Start a new chat")
                .accessibilityLabel("Start a new chat")

                if let task = selected {
                    Menu {
                        Button {
                            copyText(task.formattedTranscript(logsOverride: taskLogs, includeSteps: false), notice: "Copied chat to clipboard.")
                        } label: {
                            Label("Copy Chat", systemImage: "doc.on.doc")
                        }
                        .disabled(task.messages.isEmpty && taskLogs.isEmpty)

                        if !taskLogs.isEmpty {
                            Button {
                                copyText(task.formattedTranscript(logsOverride: taskLogs, includeSteps: true), notice: "Copied chat and steps to clipboard.")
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
                        .disabled(isRunning && isViewingActive)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.callout.weight(.semibold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.bordered)
                    .menuIndicator(.hidden)
                    .controlSize(.large)
                    .fixedSize()
                    .help("Chat actions")
                    .accessibilityLabel("Chat actions")
                }
            }

            if showActivity {
                if let task = selected, !client.isComposingNewChat {
                    HStack(spacing: 8) {
                        Text("\(task.effectiveMessageCount) \(task.effectiveMessageCount == 1 ? "message" : "messages")")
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
                        } else if let tokens = displayTokens, let limit = displayLimit, limit > 0 {
                            Text("~\(ContextManager.formatTokenCount(tokens)) / \(ContextManager.formatTokenCount(limit)) tokens")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Double(tokens) >= Double(limit) * 0.72 ? .orange : .secondary)
                                .help("Estimated context usage: \(tokens) of \(limit) tokens")
                        }
                        if !task.messages.isEmpty || !taskLogs.isEmpty {
                            Button {
                                copyText(task.formattedTranscript(logsOverride: taskLogs, includeSteps: false), notice: "Copied chat to clipboard.")
                            } label: {
                                Label("Copy All", systemImage: "doc.on.doc")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .help("Copy all chat output to clipboard")
                        }
                    }
                    .padding(.horizontal, 4)
                }

                if client.isComposingNewChat {
                    VStack(spacing: 6) {
                        Image(systemName: "square.and.pencil")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text("New Chat")
                            .font(.subheadline.weight(.semibold))
                        Text("Type a goal above to start a fresh thread with clean context.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                    .padding(.horizontal, 16)
                    .background(Color.primary.opacity(0.035))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if let task = selected, (!task.messages.isEmpty || !taskLogs.isEmpty) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(task.messages) { msg in
                                    HStack(alignment: .top) {
                                        if msg.role == "user" { Spacer(minLength: 44) }
                                        Group {
                                            if msg.role == "user" {
                                                Text(msg.text)
                                                    .font(.callout)
                                            } else {
                                                MarkdownText(msg.text, font: .callout)
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(msg.role == "user" ? Color.accentColor : Color.primary.opacity(0.07))
                                        .foregroundStyle(msg.role == "user" ? .white : .primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .textSelection(.enabled)
                                        .contextMenu {
                                            Button {
                                                copyText(msg.text, notice: "Copied message to clipboard.")
                                            } label: {
                                                Label("Copy Message", systemImage: "doc.on.doc")
                                            }
                                            Button {
                                                copyText(task.formattedTranscript(logsOverride: taskLogs, includeSteps: false), notice: "Copied chat to clipboard.")
                                            } label: {
                                                Label("Copy Entire Chat", systemImage: "doc.on.doc.fill")
                                            }
                                        }
                                        if msg.role != "user" { Spacer(minLength: 24) }
                                    }
                                    .id(msg.id)
                                }

                                if !taskLogs.isEmpty {
                                    DisclosureGroup("Steps (\(taskLogs.count))", isExpanded: $showSteps) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            ForEach(taskLogs.suffix(40)) { entry in
                                                HStack(alignment: .top, spacing: 7) {
                                                    Image(systemName: icon(for: entry.kind))
                                                        .font(.caption)
                                                        .foregroundStyle(color(for: entry.kind))
                                                        .frame(width: 14)
                                                        .padding(.top, 2)
                                                        .accessibilityHidden(true)

                                                    VStack(alignment: .leading, spacing: 1) {
                                                        Text(entry.title)
                                                            .font(.footnote.weight(.medium))
                                                            .foregroundStyle(.primary)
                                                        if let detail = entry.detail, !detail.isEmpty {
                                                            Text(detail)
                                                                .font(.caption)
                                                                .foregroundStyle(.secondary)
                                                                .textSelection(.enabled)
                                                                .fixedSize(horizontal: false, vertical: true)
                                                        }
                                                    }
                                                }
                                                .id(entry.id)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        }
                                        .padding(.top, 6)
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(Color.primary.opacity(0.04))
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }

                                Color.clear
                                    .frame(height: 1)
                                    .id("activity-bottom")
                            }
                            .padding(12)
                        }
                        .frame(height: client.isThisMac ? 320 : 220)
                        .background(Color.primary.opacity(0.035))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onAppear {
                            if isRunning && isViewingActive { showSteps = true }
                            DispatchQueue.main.async {
                                proxy.scrollTo("activity-bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: task.id) { _, _ in
                            showSteps = isRunning && isViewingActive
                            DispatchQueue.main.async {
                                proxy.scrollTo("activity-bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: task.messages.count) { _, _ in
                            DispatchQueue.main.async {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("activity-bottom", anchor: .bottom)
                                }
                            }
                        }
                        .onChange(of: taskLogs.last?.id) { _, _ in
                            DispatchQueue.main.async {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("activity-bottom", anchor: .bottom)
                                }
                            }
                        }
                    }
                } else if selected?.isSummaryOnly == true {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading chat…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.035))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Text("Click the screen to interact directly, or type a goal above for Gemini Neon.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.primary.opacity(0.035))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    private var manualControlBar: some View {
        HStack(spacing: 5) {
            keycapButton(label: "2×", isActive: clickMode == "double_click", help: "Next click is a double-click") {
                clickMode = (clickMode == "double_click") ? "click" : "double_click"
            }
            keycapButton(label: "Right", isActive: clickMode == "right_click", help: "Next click is a right-click") {
                clickMode = (clickMode == "right_click") ? "click" : "right_click"
            }
            keycapButton(label: "Esc", help: "Send Escape") {
                client.enqueueInput(ManualInputRequest(action: "key", keys: ["escape"]))
            }
            keycapButton(label: "⌘Space", help: "Open Spotlight") {
                client.enqueueInput(ManualInputRequest(action: "key", keys: ["command", "space"]))
            }
            keycapButton(label: "⏎", help: "Send Return") {
                client.enqueueInput(ManualInputRequest(action: "key", keys: ["return"]))
            }
            keycapButton(label: "↑", help: "Scroll Up") {
                client.enqueueInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: 5))
            }
            keycapButton(label: "↓", help: "Scroll Down") {
                client.enqueueInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: -5))
            }

            Spacer()

            Text("Click & type on display")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func keycapButton(label: String, isActive: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(minHeight: 26)
                .background(isActive ? GhostMacTheme.primaryAction : Color.primary.opacity(0.09))
                .foregroundStyle(isActive ? .white : .primary)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.primary.opacity(isActive ? 0 : 0.14), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func handleDisplayTap(location: CGPoint, size: CGSize, action overrideAction: String? = nil) {
        if let onFocusDisplay {
            onFocusDisplay()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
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

        lastClickIndicator = location
        let action = overrideAction ?? clickMode
        clickMode = "click"
        client.enqueueInput(ManualInputRequest(action: action, x: norm.x, y: norm.y))
        Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            if lastClickIndicator == location {
                lastClickIndicator = nil
            }
        }
    }

    private func copyText(_ text: String, notice: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        client.feedbackMessage = notice
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if client.feedbackMessage == notice {
                client.feedbackMessage = nil
            }
        }
    }

    private func submitPrompt(newTask: Bool = false) {
        guard !isRunning else { return }
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        promptText = ""
        Task {
            let started: Bool
            if !newTask, let tid = client.displayedTask?.id {
                started = await client.sendFollowUp(text, taskId: tid)
            } else {
                started = await client.sendPrompt(text)
            }
            if started && client.isThisMac {
                onClosePopover?()
            }
        }
    }

    private func permissionsChecklistCard(_ h: AgentHealth) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Permissions needed on \(client.activeProfileName)")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 5) {
                if !h.screenRecordingGranted {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "record.circle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("System Settings › Privacy & Security › Screen & System Audio Recording")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Needed for live display and Gemini vision")
                                .font(.footnote)
                                .foregroundStyle(.primary.opacity(0.84))
                        }
                        Spacer(minLength: 0)
                        if client.isThisMac {
                            Button("Open") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
                if !h.accessibilityGranted {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "cursorarrow.click.2")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("System Settings › Privacy & Security › Device Control and Data Access")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Called Accessibility on older macOS — needed for clicks, typing & shortcuts")
                                .font(.footnote)
                                .foregroundStyle(.primary.opacity(0.84))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if client.isThisMac {
                            Button("Open") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("1. Open **System Settings** on \(client.activeProfileName) and click **Privacy & Security** in the sidebar.")
                Text("2. Open each pane listed above, click **+**, choose **Applications › GhostMacAgent**, and click **Open**.")
                Text("3. If GhostMacAgent is already listed, select it, click **–** to remove it, then **+** to re-add it.")
            }
            .font(.footnote)
            .foregroundStyle(.primary.opacity(0.86))
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.42), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func missingPermissionsText(_ h: AgentHealth) -> String {
        var missing: [String] = []
        if !h.screenRecordingGranted { missing.append("Screen Recording") }
        if !h.accessibilityGranted { missing.append("Accessibility") }
        return missing.joined(separator: " & ")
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
        case .thought: return GhostMacTheme.primaryForeground
        case .action: return GhostMacTheme.primaryForeground
        case .result: return GhostMacTheme.successForeground
        case .error: return GhostMacTheme.destructiveForeground
        }
    }
}
