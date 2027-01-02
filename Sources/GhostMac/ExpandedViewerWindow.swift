import AppKit
import GhostMacShared
import SwiftUI

struct ExpandedViewerWindow: View {
    @ObservedObject var client: GhostMacClient
    @ObservedObject var videoStream: H264VideoStreamClient
    var manageViewingLifecycle: Bool = true
    var onOpenQuickFill: (() -> Void)? = nil
    var onFocusDisplay: (() -> Void)? = nil
    @Environment(\.openWindow) private var openWindow
    @State private var clickMode: String = "click"
    @State private var manualTypeText = ""
    @State private var promptText = ""
    @State private var lastClickIndicator: CGPoint?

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
                        SecondaryClickCatcher { location in
                            handleTap(location: location, size: geo.size, action: "right_click")
                        }

                        if let pt = lastClickIndicator {
                            Circle()
                                .stroke(Color.accentColor, lineWidth: 3)
                                .frame(width: 28, height: 28)
                                .position(pt)
                                .allowsHitTesting(false)
                        }
                    }
                }

                HStack(spacing: 8) {
                    if videoStream.isStreaming {
                        HStack(spacing: 5) {
                            Circle().fill(GhostMacTheme.liveDot).frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                            Text("LIVE")
                                .font(.caption.bold())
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

                    Button {
                        NSApp.keyWindow?.toggleFullScreen(nil)
                    } label: {
                        Label("Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.76))
                            .overlay(Capsule().stroke(Color.white.opacity(0.26), lineWidth: 1))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Toggle fullscreen display")
                }
                .padding(12)
            }

            if let msg = client.feedbackMessage, !msg.isEmpty {
                let isInfo = msg.hasPrefix("Compacted") || msg.hasPrefix("Chat context is already compact") || msg.hasPrefix("Copied")
                let tint: Color = isInfo ? .accentColor : .red
                HStack(spacing: 8) {
                    Image(systemName: isInfo ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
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
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(tint.opacity(0.14))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Alert: \(msg)")
            }

            Divider()

            HStack(alignment: .center, spacing: 8) {
                Button(clickMode == "double_click" ? "2× Click ✓" : "2× Click") {
                    clickMode = (clickMode == "double_click") ? "click" : "double_click"
                }
                .controlSize(.small)
                .tint(clickMode == "double_click" ? .accentColor : nil)
                .accessibilityLabel("Next click is a double-click")
                .accessibilityValue(clickMode == "double_click" ? "Active" : "Inactive")

                Button(clickMode == "right_click" ? "Right-Click ✓" : "Right-Click") {
                    clickMode = (clickMode == "right_click") ? "click" : "right_click"
                }
                .controlSize(.small)
                .tint(clickMode == "right_click" ? .accentColor : nil)
                .accessibilityLabel("Next click is a right-click")
                .accessibilityValue(clickMode == "right_click" ? "Active" : "Inactive")

                Button("Esc") {
                    client.enqueueInput(ManualInputRequest(action: "key", keys: ["escape"]))
                }
                .controlSize(.small)
                .accessibilityLabel("Send Escape key")

                Button("⌘Space") {
                    client.enqueueInput(ManualInputRequest(action: "key", keys: ["command", "space"]))
                }
                .controlSize(.small)
                .accessibilityLabel("Open Spotlight with Command Space")

                Button {
                    if let onOpenQuickFill {
                        onOpenQuickFill()
                    } else {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "quick-fill")
                    }
                } label: {
                    Label("Passwords", systemImage: "key.fill")
                }
                .controlSize(.small)
                .help("Quick Fill Passwords, 2FA & Keychain")
                .accessibilityLabel("Quick Fill Passwords, 2FA, and Keychain")

                Button("↑") {
                    client.enqueueInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: 5))
                }
                .controlSize(.small)
                .accessibilityLabel("Scroll up")

                Button("↓") {
                    client.enqueueInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: -5))
                }
                .controlSize(.small)
                .accessibilityLabel("Scroll down")

                TextField("Type directly onto \(client.activeProfileName)…", text: $manualTypeText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .lineLimit(1...4)
                    .frame(maxWidth: 220)
                    .accessibilityLabel("Type text directly onto \(client.activeProfileName)")
                    .onSubmit {
                        let t = manualTypeText
                        guard !t.isEmpty else { return }
                        manualTypeText = ""
                        client.enqueueInput(ManualInputRequest(action: "type", text: t, pressEnter: true))
                    }

                Divider().frame(height: 18)

                let chats = client.status?.tasks ?? []
                let currentTitle = client.isComposingNewChat ? "New Chat" : (client.displayedTask?.title ?? "Chat")
                let shortTitle = currentTitle.count > 20 ? String(currentTitle.prefix(19)) + "…" : currentTitle
                Menu {
                    Button {
                        client.startNewChat()
                    } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                    if !chats.isEmpty {
                        Divider()
                        ForEach(chats) { task in
                            Button {
                                client.selectTask(task.id)
                            } label: {
                                let label = task.title.count > 44 ? String(task.title.prefix(43)) + "…" : task.title
                                if !client.isComposingNewChat && task.id == client.displayedTask?.id {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }
                    if let task = client.displayedTask {
                        Divider()
                        let liveLogs = (task.id == client.status?.activeTaskId && !((client.status?.logs ?? []).isEmpty)) ? client.status?.logs : nil
                        Button {
                            let text = task.formattedTranscript(logsOverride: liveLogs, includeSteps: false)
                            guard !text.isEmpty else { return }
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            let notice = "Copied chat to clipboard."
                            client.feedbackMessage = notice
                            Task {
                                try? await Task.sleep(nanoseconds: 2_500_000_000)
                                if client.feedbackMessage == notice { client.feedbackMessage = nil }
                            }
                        } label: {
                            Label("Copy Chat", systemImage: "doc.on.doc")
                        }
                        .disabled(task.messages.isEmpty && (liveLogs ?? task.logs).isEmpty)
                        Button {
                            Task { await client.compactTask(task.id) }
                        } label: {
                            Label("Compact Context", systemImage: "arrow.down.right.and.arrow.up.left")
                        }
                        .disabled(isRunning || client.isCompacting)
                        Button(role: .destructive) {
                            Task { await client.deleteTask(task.id) }
                        } label: {
                            Label("Delete Chat", systemImage: "trash")
                        }
                        .disabled(isRunning && task.id == client.status?.activeTaskId)
                    }
                } label: {
                    Label(shortTitle, systemImage: "bubble.left.and.bubble.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("Switch chat, compact context, or delete chat")

                Button {
                    client.startNewChat()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(client.isComposingNewChat)
                .help("Start a new chat")
                .accessibilityLabel("Start a new chat")

                TextField(client.displayedTask != nil ? "Follow up…" : "Gemini Neon prompt…", text: $promptText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .lineLimit(1...6)
                    .accessibilityLabel("Prompt for Gemini Neon")
                    .onSubmit { submitPrompt() }

                if isRunning {
                    Button {
                        Task { await client.stopTask() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(GhostMacProminentButtonStyle(fill: GhostMacTheme.destructive))
                    .accessibilityLabel("Stop running Gemini Neon task")
                } else {
                    Button("Run") { submitPrompt() }
                        .buttonStyle(GhostMacProminentButtonStyle(fill: GhostMacTheme.primaryAction))
                        .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        }
        .frame(minWidth: 700, minHeight: 540)
        .onAppear {
            if manageViewingLifecycle {
                client.beginViewing()
            }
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
            if manageViewingLifecycle {
                client.endViewing()
            }
        }
    }

    private func handleTap(location: CGPoint, size: CGSize, action overrideAction: String? = nil) {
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

    private func submitPrompt() {
        guard !isRunning else { return }
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        promptText = ""
        Task {
            if let tid = client.displayedTask?.id {
                await client.sendFollowUp(text, taskId: tid)
            } else {
                await client.sendPrompt(text)
            }
        }
    }
}
