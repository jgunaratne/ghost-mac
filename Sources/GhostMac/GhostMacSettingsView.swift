import AppKit
import GhostMacShared
import SwiftUI

struct GhostMacSettingsView: View {
    @ObservedObject var client: GhostMacClient
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var apiKeyDraft = ""
    @State private var lmStudioApiKeyDraft = ""
    @State private var maxStepsDraft = ""
    @State private var showPairingQR = false
    @State private var settingsFeedback: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("GhostMac Settings")
                        .font(.title3.weight(.semibold))
                    Text("Manage saved Macs, AI model provider, and iOS pairing.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // Saved Macs section
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Saved Macs")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                    Spacer()
                    Button {
                        client.addNewProfile(name: "Home Mac", serverURL: "http://macmini.local:7821", token: client.token)
                        settingsFeedback = "Added Home Mac — update its URL & token below."
                    } label: {
                        Label("Add Mac", systemImage: "plus")
                            .font(.callout)
                    }
                    .controlSize(.regular)

                    if client.profiles.count > 1, !client.isThisMac, let activeId = client.activeProfileId {
                        Button(role: .destructive) {
                            client.deleteProfile(activeId)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .controlSize(.regular)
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
                                    settingsFeedback = nil
                                } label: {
                                    Text(profile.name)
                                        .font(.callout.weight(profile.id == client.activeProfileId ? .semibold : .regular))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(profile.id == client.activeProfileId ? GhostMacTheme.primaryAction : Color.primary.opacity(0.09))
                                        .foregroundStyle(profile.id == client.activeProfileId ? .white : .primary)
                                        .overlay(
                                            Capsule().stroke(Color.primary.opacity(profile.id == client.activeProfileId ? 0 : 0.16), lineWidth: 1)
                                        )
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Select \(profile.name)")
                            }
                        }
                    }
                }

                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 9) {
                    GridRow {
                        Text("Name")
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(width: 68, alignment: .trailing)
                        TextField("Work Mac / Home Mac", text: $client.profileName)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Mac display name")
                    }
                    if !client.isThisMac {
                        GridRow {
                            Text("Server")
                                .font(.footnote)
                                .foregroundStyle(.primary.opacity(0.85))
                                .frame(width: 68, alignment: .trailing)
                            TextField("http://your-mac.local:7821 or https://...", text: $client.serverURL)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("Server URL")
                        }
                        GridRow {
                            Text("Token")
                                .font(.footnote)
                                .foregroundStyle(.primary.opacity(0.85))
                                .frame(width: 68, alignment: .trailing)
                            SecureField("Shared bearer token", text: $client.token)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("Shared bearer token")
                        }
                    }
                    GridRow {
                        Text("Provider")
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(width: 68, alignment: .trailing)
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
                        .labelsHidden()
                        .accessibilityLabel("AI model provider")
                    }
                    if client.provider == .lmStudio {
                        GridRow {
                            Text("LM Studio")
                                .font(.footnote)
                                .foregroundStyle(.primary.opacity(0.85))
                                .frame(width: 68, alignment: .trailing)
                            TextField(GhostMacDefaults.defaultLMStudioBaseURL, text: $client.lmStudioBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("LM Studio server URL on the controlled Mac")
                        }
                    }
                    GridRow {
                        Text("Model")
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(width: 68, alignment: .trailing)
                        HStack(spacing: 6) {
                            TextField(client.provider.defaultModel, text: $client.model)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("Model name")
                            if client.provider == .lmStudio {
                                if !client.availableLMStudioModels.isEmpty {
                                    Menu {
                                        ForEach(client.availableLMStudioModels) { item in
                                            Button(item.label) {
                                                client.model = item.id
                                            }
                                        }
                                    } label: {
                                        Text("Choose")
                                            .font(.footnote)
                                    }
                                    .fixedSize()
                                    .accessibilityLabel("Choose an LM Studio model")
                                }
                                Button {
                                    Task { await client.fetchLMStudioModels(baseURL: client.lmStudioBaseURL) }
                                } label: {
                                    if client.isLoadingModels {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                    }
                                }
                                .disabled(client.isLoadingModels)
                                .help("Refresh models from LM Studio on \(client.activeProfileName)")
                                .accessibilityLabel("Refresh LM Studio models")
                            }
                        }
                    }
                    if client.provider == .lmStudio {
                        GridRow {
                            Color.clear.frame(width: 68, height: 1)
                            Text(client.modelsError ?? "Use a vision + tool-use model (e.g. qwen4-35b-a3b). URL is resolved on \(client.activeProfileName).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    GridRow {
                        Text("Max Steps")
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(width: 68, alignment: .trailing)
                        HStack(spacing: 8) {
                            TextField("\(GhostMacDefaults.defaultMaxSteps)", text: $maxStepsDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 84)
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
                            Text("1–\(GhostMacDefaults.maxAllowedSteps) per run (default \(GhostMacDefaults.defaultMaxSteps))")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    GridRow {
                        Text("API Key")
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(width: 68, alignment: .trailing)
                        if client.provider == .gemini {
                            SecureField(
                                client.health?.hasApiKey == true ? "•••••••• (saved on Mac)" : "Paste Gemini API key",
                                text: $apiKeyDraft
                            )
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Gemini API key")
                        } else {
                            SecureField(
                                client.health?.hasLMStudioApiKey == true ? "•••••••• (saved on Mac)" : "Optional (leave blank for local LM Studio)",
                                text: $lmStudioApiKeyDraft
                            )
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("LM Studio API key (optional)")
                        }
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
            .padding(14)
            .background(Color.primary.opacity(0.035))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.09), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if showPairingQR {
                VStack(spacing: 8) {
                    if let qr = client.pairingQRCodeImage() {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 156, height: 156)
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
                .padding(12)
                .background(Color.primary.opacity(0.035))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.primary.opacity(0.09), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if let settingsFeedback {
                Text(settingsFeedback)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack {
                Button(showPairingQR ? "Hide iOS QR" : "Pair iOS…") {
                    showPairingQR.toggle()
                }
                Spacer()
                Button("Close") {
                    if let onClose {
                        onClose()
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)

                Button(isSaving ? "Saving…" : (client.isThisMac ? "Save" : "Save & Push")) {
                    Task {
                        isSaving = true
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
                        isSaving = false
                        if msg.hasPrefix("Saved") {
                            apiKeyDraft = ""
                            lmStudioApiKeyDraft = ""
                            settingsFeedback = nil
                            if let onClose {
                                onClose()
                            } else {
                                dismiss()
                            }
                        } else {
                            settingsFeedback = msg
                        }
                    }
                }
                .buttonStyle(GhostMacProminentButtonStyle(fill: GhostMacTheme.primaryAction))
                .disabled(isSaving)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 470)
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
    }
}
