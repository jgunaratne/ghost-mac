import AppKit
import GhostMacShared
import SwiftUI

struct GhostMacPopoverView: View {
    @ObservedObject var client: GhostMacClient
    @ObservedObject var videoStream: H264VideoStreamClient
    @Environment(\.openWindow) private var openWindow
    @State private var promptText = ""
    @State private var showSettings = false
    @State private var showQuickFill = false
    @State private var showPairingQR = false
    @State private var showActivity = true
    @State private var apiKeyDraft = ""
    @State private var settingsFeedback: String?
    @State private var interactMode = true
    @State private var clickMode: String = "click" // "click", "double_click", "right_click"
    @State private var lastClickIndicator: CGPoint?
    @State private var popoverKeyMonitor: Any?
    @State private var popoverScrollMonitor: Any?
    @State private var lastPopoverScrollSent = Date.distantPast

    var isRunning: Bool {
        let st = client.status?.state ?? client.health?.state
        return st == .running || st == .awaitingApproval
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar

            if showSettings {
                settingsView
            } else if showQuickFill {
                MacQuickFillView(
                    targetName: client.activeProfileName,
                    sendInput: { req in await client.sendInput(req) },
                    saveAgentSecrets: { secrets in await client.saveRemoteSecrets(secrets) },
                    onClose: { showQuickFill = false }
                )
            } else {
                mainView
            }
        }
        .padding(14)
        .frame(width: 480)
        .onAppear {
            client.beginViewing()
            installPopoverInputMonitors()
        }
        .onDisappear {
            removePopoverInputMonitors()
            client.endViewing()
        }
        .onChange(of: showSettings) { _, _ in
            invalidatePopoverShadow()
        }
        .onChange(of: showQuickFill) { _, _ in
            invalidatePopoverShadow()
        }
        .onChange(of: showPairingQR) { _, _ in
            invalidatePopoverShadow()
        }
        .onChange(of: showActivity) { _, _ in
            invalidatePopoverShadow()
        }
    }

    private func invalidatePopoverShadow() {
        DispatchQueue.main.async {
            for win in NSApp.windows where win.isVisible && win.title != "GhostMac Display" {
                win.invalidateShadow()
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor.opacity(0.16))
                    .frame(width: 28, height: 28)
                Image(systemName: client.isConnected ? (isRunning ? "sparkles" : "desktopcomputer") : "wifi.slash")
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
                            } else {
                                Text(profile.name)
                            }
                        }
                    }
                    Divider()
                    Button {
                        client.addNewProfile(name: "Home Mac", serverURL: "http://macmini.local:7821", token: client.token)
                        showSettings = true
                        showPairingQR = false
                    } label: {
                        Label("Add Mac…", systemImage: "plus")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(client.activeProfileName)
                            .font(.headline)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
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
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .help("Stop running Gemini Neon task")
                    .accessibilityLabel("Stop running Gemini Neon task")
                }

                if !showSettings {
                    toolbarIconButton(
                        systemName: "key.fill",
                        isActive: showQuickFill,
                        help: "Quick Fill Passwords & 2FA"
                    ) {
                        showQuickFill.toggle()
                    }

                    toolbarIconButton(systemName: "arrow.up.left.and.arrow.down.right", help: "Expand to full screen") {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "expanded-viewer")
                    }
                }

                toolbarIconButton(
                    systemName: showSettings ? "xmark" : "gearshape",
                    isActive: showSettings,
                    help: showSettings ? "Close Settings" : "Settings & Saved Macs"
                ) {
                    showSettings.toggle()
                    showQuickFill = false
                    showPairingQR = false
                    settingsFeedback = nil
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }

    private func toolbarIconButton(systemName: String, isActive: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.callout.weight(.medium))
                .foregroundStyle(isActive ? Color.accentColor : .primary)
                .frame(width: 28, height: 28)
                .background(isActive ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07))
                .clipShape(Circle())
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help)
    }

    private var statusColor: Color {
        guard client.isConnected else { return .red }
        if client.needsAttention { return .orange }
        if let h = client.health, (!h.hasApiKey || !h.screenRecordingGranted || !h.accessibilityGranted) {
            return .orange
        }
        return isRunning ? .blue : .green
    }

    private var headerSubtitle: String {
        if !client.isConnected {
            return client.connectionError ?? "Offline"
        }
        if client.needsAttention {
            return "Approval needed"
        }
        if isRunning {
            let step = client.status?.stepCount ?? client.health?.stepCount ?? 0
            let maxS = client.status?.maxSteps ?? GhostMacDefaults.defaultMaxSteps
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
            miniDisplayView

            if let approval = client.status?.pendingApproval {
                approvalBanner(approval)
            }

            if interactMode && client.isConnected {
                manualControlBar
            }

            if let h = client.health {
                if !h.hasApiKey {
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
                            showSettings = true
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
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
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
                .background(Color.red.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.red.opacity(0.45), lineWidth: 1)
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
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("r", modifiers: .command)
                .accessibilityLabel("Refresh connection and status")

                Spacer()

                Text(client.model)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("Quit GhostMac")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.top, 2)
        }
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
                            .fill(Color.green)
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
                        interactMode.toggle()
                        if !interactMode { clickMode = "click" }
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
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .accessibilityHidden(true)

            TextField(
                client.status?.activeTaskId != nil ? "Follow up with Gemini Neon…" : "Ask Gemini Neon to do something…",
                text: $promptText
            )
            .textFieldStyle(.plain)
            .font(.body)
            .disabled(!client.isConnected || client.isSendingPrompt)
            .accessibilityLabel(client.status?.activeTaskId != nil ? "Follow-up prompt for Gemini Neon" : "Prompt for Gemini Neon")
            .onSubmit {
                submitPrompt(newTask: false)
            }

            if isRunning {
                Button {
                    Task { await client.stopTask() }
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .help("Stop Gemini Neon")
                .accessibilityLabel("Stop running task")
            } else {
                if client.status?.activeTaskId != nil {
                    Button {
                        submitPrompt(newTask: true)
                    } label: {
                        Image(systemName: "plus.circle")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!client.isConnected || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
                    .help("Start as a new task")
                    .accessibilityLabel("Start as a new task")
                }

                Button {
                    submitPrompt(newTask: false)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title3)
                        .foregroundStyle(
                            (!client.isConnected || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
                                ? Color.secondary.opacity(0.45)
                                : Color.accentColor
                        )
                }
                .buttonStyle(.plain)
                .disabled(!client.isConnected || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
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
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Deny") {
                    Task { await client.sendApproval(id: approval.id, approved: false) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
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
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showActivity.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showActivity ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Activity")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                    Spacer()
                    if let summary = client.status?.lastSummary, !summary.isEmpty, !isRunning {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                            Text("Done")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Activity log")
            .accessibilityValue(showActivity ? "Expanded" : "Collapsed")
            .accessibilityAddTraits(.isHeader)

            if showActivity {
                if let logs = client.status?.logs, !logs.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 7) {
                                ForEach(logs.suffix(40)) { entry in
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: icon(for: entry.kind))
                                            .font(.footnote)
                                            .foregroundStyle(color(for: entry.kind))
                                            .frame(width: 15)
                                            .padding(.top, 2)
                                            .accessibilityHidden(true)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.title)
                                                .font(.callout.weight(.medium))
                                                .foregroundStyle(.primary)
                                            if let detail = entry.detail, !detail.isEmpty {
                                                if entry.kind == .result || entry.kind == .thought {
                                                    MarkdownText(detail, font: .footnote)
                                                        .foregroundStyle(.primary.opacity(0.84))
                                                        .textSelection(.enabled)
                                                } else {
                                                    Text(detail)
                                                        .font(.footnote)
                                                        .foregroundStyle(.primary.opacity(0.84))
                                                        .textSelection(.enabled)
                                                        .fixedSize(horizontal: false, vertical: true)
                                                }
                                            }
                                        }
                                    }
                                    .id(entry.id)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Color.clear
                                    .frame(height: 1)
                                    .id("activity-bottom")
                            }
                            .padding(10)
                        }
                        .frame(height: 190)
                        .background(Color.primary.opacity(0.035))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onAppear {
                            DispatchQueue.main.async {
                                proxy.scrollTo("activity-bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: logs.last?.id) { _, _ in
                            DispatchQueue.main.async {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("activity-bottom", anchor: .bottom)
                                }
                            }
                        }
                        .onChange(of: logs.count) { _, _ in
                            DispatchQueue.main.async {
                                proxy.scrollTo("activity-bottom", anchor: .bottom)
                            }
                        }
                    }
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

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Saved Macs")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        client.addNewProfile(name: "Home Mac", serverURL: "http://macmini.local:7821", token: client.token)
                        settingsFeedback = "Added Home Mac — update its URL & token below."
                    } label: {
                        Label("Add Mac", systemImage: "plus")
                            .font(.footnote)
                    }
                    .controlSize(.small)

                    if client.profiles.count > 1, let activeId = client.activeProfileId {
                        Button(role: .destructive) {
                            client.deleteProfile(activeId)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .controlSize(.small)
                        .help("Remove this Mac")
                        .accessibilityLabel("Remove \(client.activeProfileName)")
                    }
                }

                if client.profiles.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(client.profiles) { profile in
                                Button {
                                    client.selectProfile(profile.id)
                                } label: {
                                    Text(profile.name)
                                        .font(.footnote.weight(profile.id == client.activeProfileId ? .semibold : .regular))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(profile.id == client.activeProfileId ? Color.accentColor : Color.primary.opacity(0.07))
                                        .foregroundStyle(profile.id == client.activeProfileId ? .white : .primary)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Select \(profile.name)")
                            }
                        }
                    }
                }

                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("Name").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 56, alignment: .trailing)
                        TextField("Work Mac / Home Mac", text: $client.profileName)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Mac display name")
                    }
                    GridRow {
                        Text("Server").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 56, alignment: .trailing)
                        TextField("http://your-mac.local:7821 or https://...", text: $client.serverURL)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Server URL")
                    }
                    GridRow {
                        Text("Token").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 56, alignment: .trailing)
                        SecureField("Shared bearer token", text: $client.token)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Shared bearer token")
                    }
                    GridRow {
                        Text("Model").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 56, alignment: .trailing)
                        TextField("gemini-4-neon", text: $client.model)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Gemini model name")
                    }
                    GridRow {
                        Text("API Key").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 56, alignment: .trailing)
                        SecureField(client.health?.hasApiKey == true ? "•••••••• (saved on Mac)" : "Paste Gemini API key", text: $apiKeyDraft)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Gemini API key")
                    }
                }

                Divider()
                    .opacity(0.6)

                Toggle(isOn: Binding(
                    get: { client.autoApprove },
                    set: { newValue in
                        client.autoApprove = newValue
                        Task {
                            _ = await client.pushRemoteConfig(apiKey: nil, model: client.model, autoApprove: newValue)
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-approve actions")
                            .font(.callout.weight(.medium))
                        Text("Run shell commands & agent actions without pausing for confirmation")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(12)
            .background(Color.primary.opacity(0.035))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if showPairingQR {
                VStack(spacing: 6) {
                    if let qr = client.pairingQRCodeImage() {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 148, height: 148)
                            .padding(8)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .accessibilityLabel("QR code to pair GhostMac iOS app with \(client.activeProfileName)")
                    }
                    Text("Scan in GhostMac (iOS) to pair \(client.activeProfileName)")
                        .font(.footnote)
                        .foregroundStyle(.primary.opacity(0.85))
                }
                .frame(maxWidth: .infinity)
                .padding(10)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if let settingsFeedback {
                Text(settingsFeedback)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack {
                Button("Done") {
                    showSettings = false
                }
                Button(showPairingQR ? "Hide QR" : "Pair iOS") {
                    showPairingQR.toggle()
                }
                Spacer()
                Button("Save & Push") {
                    Task {
                        let msg = await client.pushRemoteConfig(apiKey: apiKeyDraft.isEmpty ? nil : apiKeyDraft, model: client.model)
                        settingsFeedback = msg
                        if msg.hasPrefix("Saved") {
                            apiKeyDraft = ""
                            showSettings = false
                            showPairingQR = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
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
                Task { await client.sendInput(ManualInputRequest(action: "key", keys: ["escape"])) }
            }
            keycapButton(label: "⌘Space", help: "Open Spotlight") {
                Task { await client.sendInput(ManualInputRequest(action: "key", keys: ["command", "space"])) }
            }
            keycapButton(label: "⏎", help: "Send Return") {
                Task { await client.sendInput(ManualInputRequest(action: "key", keys: ["return"])) }
            }
            keycapButton(label: "↑", help: "Scroll Up") {
                Task { await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: 5)) }
            }
            keycapButton(label: "↓", help: "Scroll Down") {
                Task { await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: -5)) }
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
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(isActive ? Color.accentColor : Color.primary.opacity(0.08))
                .foregroundStyle(isActive ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func handleDisplayTap(location: CGPoint, size: CGSize) {
        NSApp.keyWindow?.makeFirstResponder(nil)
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
        let action = clickMode
        clickMode = "click"
        Task {
            await client.sendInput(ManualInputRequest(action: action, x: norm.x, y: norm.y))
            try? await Task.sleep(nanoseconds: 450_000_000)
            if lastClickIndicator == location {
                lastClickIndicator = nil
            }
        }
    }

    private func installPopoverInputMonitors() {
        removePopoverInputMonitors()
        popoverKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard interactMode, !showSettings, !showQuickFill else { return event }
            guard let win = NSApp.keyWindow, win.title != "GhostMac Display" else {
                return event
            }
            if win.firstResponder is NSTextView {
                return event
            }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
                return event
            }
            if let inputReq = KeyEventMapper.map(event) {
                Task { await client.sendInput(inputReq) }
                return nil
            }
            return event
        }

        popoverScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard interactMode, !showSettings else { return event }
            guard let win = NSApp.keyWindow, win.title != "GhostMac Display" else {
                return event
            }
            if win.firstResponder is NSTextView {
                return event
            }
            let now = Date()
            if now.timeIntervalSince(lastPopoverScrollSent) < 0.08 {
                return nil
            }
            let dy = Int32(event.scrollingDeltaY.rounded())
            let dx = Int32(event.scrollingDeltaX.rounded())
            guard dx != 0 || dy != 0 else { return event }
            lastPopoverScrollSent = now
            let clampedDy = max(-10, min(10, dy / 3 == 0 ? (dy > 0 ? 1 : -1) : dy / 3))
            let clampedDx = max(-10, min(10, dx / 3))
            Task {
                await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: clampedDx, deltaY: clampedDy))
            }
            return nil
        }
    }

    private func removePopoverInputMonitors() {
        if let m = popoverKeyMonitor {
            NSEvent.removeMonitor(m)
            popoverKeyMonitor = nil
        }
        if let m = popoverScrollMonitor {
            NSEvent.removeMonitor(m)
            popoverScrollMonitor = nil
        }
    }

    private func submitPrompt(newTask: Bool = false) {
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        promptText = ""
        Task {
            if !newTask && client.status?.activeTaskId != nil {
                await client.sendFollowUp(text)
            } else {
                await client.sendPrompt(text)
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
        case .thought: return .accentColor
        case .action: return .blue
        case .result: return .green
        case .error: return .red
        }
    }
}
