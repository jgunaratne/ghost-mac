import AppKit
import GhostMacShared
import SwiftUI

struct ExpandedViewerWindow: View {
    @ObservedObject var client: GhostMacClient
    @ObservedObject var videoStream: H264VideoStreamClient
    var manageViewingLifecycle: Bool = true
    var onOpenQuickFill: (() -> Void)? = nil
    @Environment(\.openWindow) private var openWindow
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

            Divider()

            HStack(spacing: 8) {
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
                    Task { await client.sendInput(ManualInputRequest(action: "key", keys: ["escape"])) }
                }
                .controlSize(.small)
                .accessibilityLabel("Send Escape key")

                Button("⌘Space") {
                    Task { await client.sendInput(ManualInputRequest(action: "key", keys: ["command", "space"])) }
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
                    Task { await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: 5)) }
                }
                .controlSize(.small)
                .accessibilityLabel("Scroll up")

                Button("↓") {
                    Task { await client.sendInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: 0, deltaY: -5)) }
                }
                .controlSize(.small)
                .accessibilityLabel("Scroll down")

                TextField("Type directly onto \(client.activeProfileName)…", text: $manualTypeText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(maxWidth: 220)
                    .accessibilityLabel("Type text directly onto \(client.activeProfileName)")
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
            if manageViewingLifecycle {
                client.endViewing()
            }
        }
    }

    private func installInputMonitors() {
        removeInputMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let win = NSApp.keyWindow, win.title == "GhostMac Display" else {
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
