import AppKit
import GhostMacShared
import SwiftUI

struct StudioPopoverView: View {
    @ObservedObject var client: StudioClient
    @ObservedObject var videoStream: H264VideoStreamClient
    @Environment(\.openWindow) private var openWindow
    @State private var promptText = ""
    @State private var showSettings = false
    @State private var showPairingQR = false
    @State private var showActivity = true
    @State private var apiKeyDraft = ""
    @State private var settingsFeedback: String?
    @State private var interactMode = true
    @State private var clickMode: String = "click" // "click", "double_click", "right_click"
    @State private var manualTypeText = ""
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
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(statusColor)
            }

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
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9))
                            Text("Stop")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.red.opacity(0.9))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Stop running Gemini Neon task")
                }

                if !showSettings {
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
                    showPairingQR = false
                    settingsFeedback = nil
                }
            }
        }
    }

    private func toolbarIconButton(systemName: String, isActive: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? Color.accentColor : .secondary)
                .frame(width: 26, height: 26)
                .background(isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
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
            let maxS = client.status?.maxSteps ?? StudioControlDefaults.defaultMaxSteps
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
                        Text("Gemini API key not configured on \(client.activeProfileName).")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Set Key") {
                            showSettings = true
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.28), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                } else if !h.screenRecordingGranted || !h.accessibilityGranted {
                    permissionsChecklistCard(h)
                }
            }

            promptInputBar

            if let msg = client.feedbackMessage, !msg.isEmpty {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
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
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()

                Text(client.model)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.tertiary)

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("Quit GhostMac")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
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
                                        .font(.system(size: 24))
                                        .foregroundStyle(.secondary)
                                    Text("Waiting for \(client.activeProfileName)…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                VStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(client.screenError ?? videoStream.lastError ?? "Connecting to live display…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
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

            // Subtle Apple Control Center-style floating HUD pills
            HStack {
                if videoStream.isStreaming {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                        Text("LIVE")
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                }

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        interactMode.toggle()
                        if !interactMode { clickMode = "click" }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: interactMode ? "cursorarrow.click.2" : "eye")
                            .font(.system(size: 10, weight: .medium))
                        Text(interactMode ? "Interactive" : "View Only")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial)
                    .overlay(
                        Capsule().stroke(interactMode ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Toggle direct click, typing & scroll control")
            }
            .padding(10)
        }
    }

    private var promptInputBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            TextField(
                client.status?.activeTaskId != nil ? "Follow up with Gemini Neon…" : "Ask Gemini Neon to do something…",
                text: $promptText
            )
            .textFieldStyle(.plain)
            .font(.body)
            .disabled(!client.isConnected || client.isSendingPrompt)
            .onSubmit {
                submitPrompt(newTask: false)
            }

            if isRunning {
                Button {
                    Task { await client.stopTask() }
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .help("Stop Gemini Neon")
            } else {
                if client.status?.activeTaskId != nil {
                    Button {
                        submitPrompt(newTask: true)
                    } label: {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!client.isConnected || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
                    .help("Start as a new task")
                }

                Button {
                    submitPrompt(newTask: false)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(
                            (!client.isConnected || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
                                ? Color.secondary.opacity(0.4)
                                : Color.accentColor
                        )
                }
                .buttonStyle(.plain)
                .disabled(!client.isConnected || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.isSendingPrompt)
                .help("Send prompt")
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
                Text("Approval Needed: \(approval.title)")
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(approval.detail)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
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
        .background(Color.orange.opacity(0.11))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Activity")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let summary = client.status?.lastSummary, !summary.isEmpty, !isRunning {
                        Label("Done", systemImage: "checkmark.circle.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.title)
                                                .font(.callout.weight(.medium))
                                            if let detail = entry.detail, !detail.isEmpty {
                                                Text(detail)
                                                    .font(.footnote)
                                                    .foregroundStyle(.secondary)
                                                    .textSelection(.enabled)
                                                    .fixedSize(horizontal: false, vertical: true)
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
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        client.addNewProfile(name: "Home Mac", serverURL: "http://macmini.local:7821", token: client.token)
                        settingsFeedback = "Added Home Mac — update its URL & token below."
                    } label: {
                        Label("Add Mac", systemImage: "plus")
                            .font(.caption)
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
                                        .font(.system(size: 11.5, weight: profile.id == client.activeProfileId ? .semibold : .regular))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(profile.id == client.activeProfileId ? Color.accentColor : Color.primary.opacity(0.07))
                                        .foregroundStyle(profile.id == client.activeProfileId ? .white : .primary)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("Name").font(.caption).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                        TextField("Work Mac / Home Mac", text: $client.profileName)
                            .textFieldStyle(.roundedBorder)
                    }
                    GridRow {
                        Text("Server").font(.caption).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                        TextField("http://your-mac.local:7821 or https://...", text: $client.serverURL)
                            .textFieldStyle(.roundedBorder)
                    }
                    GridRow {
                        Text("Token").font(.caption).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                        SecureField("Shared bearer token", text: $client.token)
                            .textFieldStyle(.roundedBorder)
                    }
                    GridRow {
                        Text("Model").font(.caption).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                        TextField("gemini-4-neon", text: $client.model)
                            .textFieldStyle(.roundedBorder)
                    }
                    GridRow {
                        Text("API Key").font(.caption).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                        SecureField(client.health?.hasApiKey == true ? "•••••••• (saved on Mac)" : "Paste Gemini API key", text: $apiKeyDraft)
                            .textFieldStyle(.roundedBorder)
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
                    }
                    Text("Scan in GhostMac (iOS) to pair \(client.activeProfileName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(10)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if let settingsFeedback {
                Text(settingsFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                .foregroundStyle(.tertiary)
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
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(isActive ? Color.accentColor : Color.primary.opacity(0.07))
                .foregroundStyle(isActive ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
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
            guard interactMode, !showSettings else { return event }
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
            if let inputReq = ExpandedViewerWindow.mapKeyEvent(event) {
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

    private func sendManualText(pressEnter: Bool) {
        let text = manualTypeText
        guard !text.isEmpty else { return }
        manualTypeText = ""
        Task {
            await client.sendInput(ManualInputRequest(action: "type", text: text, pressEnter: pressEnter))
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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                Text("Action needed on \(client.displayHostName)")
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                if !h.screenRecordingGranted {
                    Text("Missing: Screen & System Audio Recording (live video)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !h.accessibilityGranted {
                    Text("Missing: Accessibility (mouse & keyboard control)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("1. On \(client.displayHostName), open Apple menu → System Settings")
                Text("2. Click Privacy & Security in the left sidebar (not top-level Accessibility)")
                Text("3. Inside Privacy & Security, scroll down and click \(missingPaneNames(h))")
                Text("4. Click the + button at the bottom of the list, choose Applications → GhostMacAgent, and toggle it ON")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Text("Already listed? Toggle GhostMacAgent OFF → ON (click Quit & Reopen if asked).")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.11))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func missingPaneNames(_ h: AgentHealth) -> String {
        var panes: [String] = []
        if !h.screenRecordingGranted { panes.append("Screen & System Audio Recording") }
        if !h.accessibilityGranted { panes.append("Accessibility") }
        return panes.joined(separator: " and ")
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
        case .thought: return .purple
        case .action: return .blue
        case .result: return .green
        case .error: return .red
        }
    }
}

struct ExpandedViewerWindow: View {
    @ObservedObject var client: StudioClient
    @ObservedObject var videoStream: H264VideoStreamClient
    @State private var clickMode: String = "click"
    @State private var manualTypeText = ""
    @State private var promptText = ""
    @State private var lastClickIndicator: CGPoint?
    @State private var keyMonitor: Any?
    @State private var scrollMonitor: Any?
    @State private var lastScrollSent = Date.distantPast

    var isRunning: Bool {
        let st = client.status?.state ?? client.health?.state
        return st == .running || st == .awaitingApproval
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                Color.black
                GeometryReader { geo in
                    ZStack {
                        H264DisplayView(streamClient: videoStream)
                            .opacity(videoStream.isStreaming ? 1 : 0)

                        if !videoStream.isStreaming, let img = client.screenImage {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                        }

                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { location in
                                handleTap(location: location, size: geo.size)
                            }

                        if let pt = lastClickIndicator {
                            Circle()
                                .stroke(Color.cyan, lineWidth: 3)
                                .frame(width: 28, height: 28)
                                .position(pt)
                                .allowsHitTesting(false)
                        }
                    }
                }

                HStack(spacing: 8) {
                    if videoStream.isStreaming {
                        HStack(spacing: 4) {
                            Circle().fill(.green).frame(width: 7, height: 7)
                            Text("H.264 LIVE")
                                .font(.caption2.bold().monospaced())
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                    }

                    Button {
                        NSApp.keyWindow?.toggleFullScreen(nil)
                    } label: {
                        Label("Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.bold())
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
            }

            Divider()

            HStack(spacing: 8) {
                Button(clickMode == "double_click" ? "2× Click ✓" : "2× Click") {
                    clickMode = (clickMode == "double_click") ? "click" : "double_click"
                }
                .controlSize(.small)
                .tint(clickMode == "double_click" ? .cyan : nil)

                Button(clickMode == "right_click" ? "Right-Click ✓" : "Right-Click") {
                    clickMode = (clickMode == "right_click") ? "click" : "right_click"
                }
                .controlSize(.small)
                .tint(clickMode == "right_click" ? .cyan : nil)

                Button("Esc") {
                    Task { await client.sendInput(ManualInputRequest(action: "key", keys: ["escape"])) }
                }
                .controlSize(.small)

                Button("⌘Space") {
                    Task { await client.sendInput(ManualInputRequest(action: "key", keys: ["command", "space"])) }
                }
                .controlSize(.small)

                Button("↑") {
                    Task { await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: 5)) }
                }
                .controlSize(.small)

                Button("↓") {
                    Task { await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: -5)) }
                }
                .controlSize(.small)

                TextField("Type directly onto \(client.displayHostName)…", text: $manualTypeText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(maxWidth: 240)
                    .onSubmit {
                        let t = manualTypeText
                        guard !t.isEmpty else { return }
                        manualTypeText = ""
                        Task { await client.sendInput(ManualInputRequest(action: "type", text: t, pressEnter: true)) }
                    }

                Divider().frame(height: 18)

                TextField("Gemini Neon prompt…", text: $promptText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { submitPrompt() }

                if isRunning {
                    Button("Stop") {
                        Task { await client.stopTask() }
                    }
                    .controlSize(.small)
                    .tint(.red)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Run") { submitPrompt() }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        }
        .frame(minWidth: 700, minHeight: 540)
        .onAppear {
            client.beginViewing()
            installInputMonitors()
            DispatchQueue.main.async {
                if let win = NSApp.windows.first(where: { $0.title == "GhostMac Display" }),
                   let screen = NSScreen.main {
                    win.setFrame(screen.visibleFrame, display: true)
                    win.makeKeyAndOrderFront(nil)
                    win.makeFirstResponder(nil)
                }
            }
        }
        .onDisappear {
            removeInputMonitors()
            client.endViewing()
        }
    }

    private func installInputMonitors() {
        removeInputMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let win = NSApp.keyWindow, win.title == "GhostMac Display" else {
                return event
            }
            // Don't hijack typing when user focused a TextField in the bottom bar
            if win.firstResponder is NSTextView {
                return event
            }
            // Let Cmd+Q / Cmd+W work normally if desired? Keep Cmd+Q local to quit GhostMac, forward everything else!
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
                return event
            }

            if let inputReq = Self.mapKeyEvent(event) {
                Task { await client.sendInput(inputReq) }
                return nil
            }
            return event
        }

        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard let win = NSApp.keyWindow, win.title == "GhostMac Display" else {
                return event
            }
            if win.firstResponder is NSTextView {
                return event
            }
            let now = Date()
            if now.timeIntervalSince(lastScrollSent) < 0.08 {
                return nil
            }
            let dy = Int32(event.scrollingDeltaY.rounded())
            let dx = Int32(event.scrollingDeltaX.rounded())
            guard dx != 0 || dy != 0 else { return event }
            lastScrollSent = now
            let clampedDy = max(-10, min(10, dy / 3 == 0 ? (dy > 0 ? 1 : -1) : dy / 3))
            let clampedDx = max(-10, min(10, dx / 3))
            Task {
                await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: clampedDx, deltaY: clampedDy))
            }
            return nil
        }
    }

    private func removeInputMonitors() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        if let m = scrollMonitor {
            NSEvent.removeMonitor(m)
            scrollMonitor = nil
        }
    }

    static func mapKeyEvent(_ event: NSEvent) -> ManualInputRequest? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modKeys: [String] = []
        if mods.contains(.command) { modKeys.append("command") }
        if mods.contains(.control) { modKeys.append("control") }
        if mods.contains(.option) { modKeys.append("option") }
        if mods.contains(.shift) { modKeys.append("shift") }

        let specialByKeyCode: [UInt16: String] = [
            36: "return", 76: "return",
            48: "tab",
            49: "space",
            51: "delete",
            53: "escape",
            117: "forwarddelete",
            123: "left", 124: "right", 125: "down", 126: "up",
            115: "home", 116: "pageup", 119: "end", 121: "pagedown",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
            98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12"
        ]

        if let special = specialByKeyCode[event.keyCode] {
            if special == "space" && modKeys.isEmpty {
                return ManualInputRequest(action: "type", text: " ", pressEnter: false)
            }
            return ManualInputRequest(action: "key", keys: modKeys + [special])
        }

        // Modifier shortcut like Cmd+C, Cmd+V, Cmd+A, Ctrl+C
        if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) {
            if let ch = event.charactersIgnoringModifiers?.lowercased(), !ch.isEmpty {
                return ManualInputRequest(action: "key", keys: modKeys + [ch])
            }
            return nil
        }

        // Regular typed character (handles Shift/uppercase/punctuation cleanly)
        if let chars = event.characters, !chars.isEmpty {
            return ManualInputRequest(action: "type", text: chars, pressEnter: false)
        }
        return nil
    }

    private func handleTap(location: CGPoint, size: CGSize) {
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

    private func submitPrompt() {
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        promptText = ""
        Task { await client.sendPrompt(text) }
    }
}

@main
struct GhostMacApp: App {
    @StateObject private var client = StudioClient()

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            StudioPopoverView(client: client, videoStream: client.videoStream)
        } label: {
            if client.needsAttention {
                HStack(spacing: 2) {
                    Image(systemName: "bell.badge.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.red, .primary)
                    Text("!")
                        .font(.caption2.bold())
                }
            } else if !client.isConnected {
                Image(systemName: "display.trianglebadge.exclamationmark")
            } else if client.status?.state == .running {
                Image(systemName: "sparkles.tv.fill")
            } else {
                Image(systemName: "display")
            }
        }
        .menuBarExtraStyle(.window)

        Window("GhostMac Display", id: "expanded-viewer") {
            ExpandedViewerWindow(client: client, videoStream: client.videoStream)
        }
    }
}
