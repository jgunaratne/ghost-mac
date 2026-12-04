import AppKit
import GhostMacShared
import SwiftUI

@MainActor
final class AgentAppController: ObservableObject {
    @Published var serverRunning = false
    @Published var serverMessage = "Starting..."
    @Published var screenGranted = false
    @Published var accessibilityGranted = false
    @Published var apiKeyInput: String = ""
    @Published var modelInput: String = GhostMacDefaults.defaultModel

    let agent = GeminiNeonAgent.shared
    private var server: GhostMacHTTPServer?
    private var permissionTimer: Timer?

    init() {
        self.apiKeyInput = agent.apiKey
        self.modelInput = agent.model
        refreshPermissions()
        startServer()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }
    }

    func startServer() {
        let token = TokenStore.loadToken()
        let srv = GhostMacHTTPServer(port: GhostMacDefaults.defaultPort, authToken: token)
        srv.onStatusChange = { [weak self] running, msg in
            Task { @MainActor in
                self?.serverRunning = running
                self?.serverMessage = msg
            }
        }
        srv.start()
        self.server = srv
    }

    func refreshPermissions() {
        screenGranted = ScreenCaptureService.shared.hasPermission()
        accessibilityGranted = InputController.shared.hasAccessibilityPermission()
    }

    func requestScreenPermission() {
        ScreenCaptureService.shared.requestPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestAccessibilityPermission() {
        InputController.shared.requestAccessibilityPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func saveSettings() {
        agent.saveConfig(apiKey: apiKeyInput, model: modelInput)
    }
}

struct AgentMenuView: View {
    @ObservedObject var controller: AgentAppController
    @ObservedObject var agent: GeminiNeonAgent

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "macstudio.fill")
                    .foregroundStyle(.blue)
                Text("GhostMacAgent")
                    .font(.headline)
                Spacer()
                Circle()
                    .fill(controller.serverRunning ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text(controller.serverRunning ? "Port \(GhostMacDefaults.defaultPort)" : "Offline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Permissions (System Settings → Privacy & Security)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(alignment: .top) {
                    Image(systemName: controller.screenGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(controller.screenGranted ? .green : .orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Screen & System Audio Recording")
                            .font(.footnote.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Add /Applications/GhostMacAgent.app for live display & Gemini vision")
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.8))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if !controller.screenGranted {
                        Button("Open") {
                            controller.requestScreenPermission()
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Open Screen Recording settings")
                    }
                }

                HStack(alignment: .top) {
                    Image(systemName: controller.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(controller.accessibilityGranted ? .green : .orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Device Control and Data Access (Accessibility)")
                            .font(.footnote.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Add /Applications/GhostMacAgent.app for mouse & keyboard control")
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.8))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if !controller.accessibilityGranted {
                        Button("Open") {
                            controller.requestAccessibilityPermission()
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Open Device Control and Data Access settings")
                    }
                }

                if !controller.screenGranted || !controller.accessibilityGranted {
                    Text("If GhostMacAgent is already listed, remove (–) and re-add (+) it.")
                        .font(.footnote)
                        .foregroundStyle(.primary.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Gemini Neon")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary.opacity(0.85))

                HStack {
                    Text("Model")
                        .font(.footnote)
                        .frame(width: 52, alignment: .leading)
                    TextField("gemini-4-neon", text: $controller.modelInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel("Gemini model name")
                }

                HStack {
                    Text("API Key")
                        .font(.footnote)
                        .frame(width: 52, alignment: .leading)
                    SecureField("Paste Gemini API key", text: $controller.apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel("Gemini API key")
                }

                HStack {
                    Spacer()
                    Button("Save") {
                        controller.saveSettings()
                    }
                    .controlSize(.small)
                }
            }

            if agent.state == .running || !agent.logs.isEmpty {
                Divider()
                HStack {
                    Text(agent.state == .running ? "Running (Step \(agent.stepCount)/\(agent.maxSteps))" : "Recent Activity")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    if agent.state == .running {
                        Button("Stop") {
                            agent.stop()
                        }
                        .controlSize(.small)
                        .tint(.red)
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(agent.logs.suffix(8)) { entry in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.title)
                                    .font(.caption.weight(.medium))
                                if let detail = entry.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 110)
            }

            Divider()

            HStack {
                Text(controller.serverMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 310)
        .onAppear {
            controller.refreshPermissions()
            controller.apiKeyInput = agent.apiKey
            controller.modelInput = agent.model
        }
    }
}

@main
struct GhostMacAgentApp: App {
    @StateObject private var controller = AgentAppController()

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            AgentMenuView(controller: controller, agent: controller.agent)
        } label: {
            Image(systemName: controller.agent.state == .running ? "sparkles.tv.fill" : "macstudio.fill")
        }
        .menuBarExtraStyle(.window)
    }
}
