import GhostMacShared
import SwiftUI

struct QuickFillSheet: View {
    let targetName: String
    let sendInput: (ManualInputRequest) async -> Void
    let saveAgentSecrets: ([String: String]) async -> Bool
    @Environment(\.dismiss) private var dismiss

    @State private var username = ""
    @State private var password = ""
    @State private var otpCode = ""
    @State private var pressEnterAfter = true
    @State private var saveToAgentVault = false
    @State private var agentSecretPrefix = ""

    @State private var isUnlocked = false
    @State private var vaultItems: [VaultItem] = []
    @State private var newLabel = ""
    @State private var isSending = false
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Username or Email", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("2FA / One-Time Code", text: $otpCode)
                        .textContentType(.oneTimeCode)
                        .keyboardType(.numberPad)
                    Toggle("Press Return after typing", isOn: $pressEnterAfter)
                    Toggle("Save to \(targetName) Agent Vault (auto-login next time)", isOn: $saveToAgentVault)
                    if saveToAgentVault {
                        TextField("Site key name (e.g. wells_fargo)", text: $agentSecretPrefix)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Apple Passwords & 2FA AutoFill")
                } footer: {
                    Text("Tap a field to use iOS Passwords or SMS 2FA AutoFill. Values are typed directly into the focused browser field on \(targetName) and never logged or sent to Gemini.")
                }

                Section("Type Into \(targetName)") {
                    Button {
                        Task { await typeLogin(user: username, pass: password, submit: pressEnterAfter) }
                    } label: {
                        Label("Fill Username → Tab → Password", systemImage: "key.horizontal.fill")
                    }
                    .disabled(username.isEmpty || password.isEmpty || isSending)

                    HStack(spacing: 10) {
                        Button("Type User") {
                            Task { await typeSingle(username, pressEnter: false) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(username.isEmpty || isSending)

                        Button("Type Pass") {
                            Task { await typeSingle(password, pressEnter: pressEnterAfter) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(password.isEmpty || isSending)

                        Button("Type 2FA") {
                            Task { await typeSingle(otpCode, pressEnter: pressEnterAfter) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(otpCode.isEmpty || isSending)
                    }
                }

                Section("Keychain Vault (Face ID)") {
                    if !isUnlocked {
                        Button {
                            Task { await unlockVault() }
                        } label: {
                            Label("Unlock Saved Keychain Items", systemImage: "faceid")
                        }
                    } else {
                        if vaultItems.isEmpty {
                            Text("No saved items yet. Fill fields above, enter a label below, and tap Save to Keychain.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(vaultItems) { item in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.label)
                                        .font(.headline)
                                    if !item.username.isEmpty {
                                        Text(item.username)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    HStack(spacing: 8) {
                                        if !item.username.isEmpty && !item.secret.isEmpty {
                                            Button("Fill Both") {
                                                Task { await typeLogin(user: item.username, pass: item.secret, submit: pressEnterAfter) }
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                        }
                                        if !item.username.isEmpty {
                                            Button("User") {
                                                Task { await typeSingle(item.username, pressEnter: false) }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                        if !item.secret.isEmpty {
                                            Button("Pass") {
                                                Task { await typeSingle(item.secret, pressEnter: pressEnterAfter) }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            .onDelete { offsets in
                                vaultItems.remove(atOffsets: offsets)
                                KeychainVault.saveItems(vaultItems)
                            }
                        }

                        HStack {
                            TextField("Label (e.g. Bank, Work)", text: $newLabel)
                            Button("Save") {
                                saveCurrentToVault()
                            }
                            .disabled(newLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (username.isEmpty && password.isEmpty))
                        }
                    }
                }

                if let statusMessage {
                    Section {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Quick Fill")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        clearSensitiveFields()
                        dismiss()
                    }
                }
            }
        }
        .onDisappear {
            clearSensitiveFields()
        }
    }

    private func unlockVault() async {
        let ok = await BiometricAuth.authenticate(reason: "Unlock GhostMac Keychain Vault")
        if ok {
            vaultItems = KeychainVault.loadItems()
            isUnlocked = true
        } else {
            statusMessage = "Authentication cancelled."
        }
    }

    private func saveCurrentToVault() {
        let label = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return }
        let item = VaultItem(label: label, username: username, secret: password)
        vaultItems.insert(item, at: 0)
        KeychainVault.saveItems(vaultItems)
        newLabel = ""
        statusMessage = "Saved '\(label)' to Apple Keychain."
    }

    private func typeSingle(_ text: String, pressEnter: Bool) async {
        guard !text.isEmpty else { return }
        isSending = true
        defer { isSending = false }
        await sendInput(ManualInputRequest(action: "type", text: text, pressEnter: pressEnter))
        clearSensitiveFields()
        dismiss()
    }

    private func typeLogin(user: String, pass: String, submit: Bool) async {
        guard !user.isEmpty, !pass.isEmpty else { return }
        isSending = true
        defer { isSending = false }
        if saveToAgentVault {
            let prefix = agentSecretPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                _ = await saveAgentSecrets(["\(prefix)_user": user, "\(prefix)_pass": pass])
            }
        }
        await sendInput(ManualInputRequest(action: "type", text: user, pressEnter: false))
        try? await Task.sleep(nanoseconds: 140_000_000)
        await sendInput(ManualInputRequest(action: "key", keys: ["tab"]))
        try? await Task.sleep(nanoseconds: 140_000_000)
        await sendInput(ManualInputRequest(action: "type", text: pass, pressEnter: submit))
        clearSensitiveFields()
        dismiss()
    }

    private func clearSensitiveFields() {
        username = ""
        password = ""
        otpCode = ""
    }
}
