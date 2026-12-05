import GhostMacShared
import SwiftUI

struct GhostMacQuickFillWindow: View {
    @ObservedObject var client: GhostMacClient
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        MacQuickFillView(
            targetName: client.activeProfileName,
            sendInput: { req in await client.sendInput(req) },
            saveAgentSecrets: { secrets in await client.saveRemoteSecrets(secrets) },
            onClose: {
                if let onClose {
                    onClose()
                } else {
                    dismiss()
                }
            }
        )
        .padding(18)
        .frame(width: 460)
    }
}

struct MacQuickFillView: View {
    let targetName: String
    let sendInput: (ManualInputRequest) async -> Void
    let saveAgentSecrets: ([String: String]) async -> Bool
    let onClose: () -> Void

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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Quick Fill into \(targetName)", systemImage: "key.fill")
                    .font(.headline)
                Spacer()
                Button("Close") {
                    clearFields()
                    onClose()
                }
                .controlSize(.regular)
                .keyboardShortcut(.cancelAction)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Apple Passwords & 2FA AutoFill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Text("User").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 46, alignment: .trailing)
                        TextField("Username or email", text: $username)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.username)
                            .accessibilityLabel("Username or email")
                    }
                    GridRow {
                        Text("Pass").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 46, alignment: .trailing)
                        SecureField("Password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.password)
                            .accessibilityLabel("Password")
                    }
                    GridRow {
                        Text("2FA").font(.footnote).foregroundStyle(.primary.opacity(0.85)).frame(width: 46, alignment: .trailing)
                        TextField("One-time code", text: $otpCode)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.oneTimeCode)
                            .accessibilityLabel("Two-factor authentication one-time code")
                    }
                }

                HStack(spacing: 8) {
                    Button("User → Tab → Pass") {
                        Task { await typeLogin(user: username, pass: password, submit: pressEnterAfter) }
                    }
                    .buttonStyle(GhostMacProminentButtonStyle(fill: GhostMacTheme.primaryAction))
                    .disabled(username.isEmpty || password.isEmpty || isSending)
                    .accessibilityLabel("Type username, press Tab, then type password")

                    Button("User") {
                        Task { await typeSingle(username, pressEnter: false) }
                    }
                    .controlSize(.regular)
                    .disabled(username.isEmpty || isSending)
                    .accessibilityLabel("Type username only")

                    Button("Pass") {
                        Task { await typeSingle(password, pressEnter: pressEnterAfter) }
                    }
                    .controlSize(.regular)
                    .disabled(password.isEmpty || isSending)
                    .accessibilityLabel("Type password only")

                    Button("2FA") {
                        Task { await typeSingle(otpCode, pressEnter: pressEnterAfter) }
                    }
                    .controlSize(.regular)
                    .disabled(otpCode.isEmpty || isSending)
                    .accessibilityLabel("Type one-time code")

                    Spacer()

                    Toggle("⏎", isOn: $pressEnterAfter)
                        .toggleStyle(.checkbox)
                        .controlSize(.regular)
                        .help("Press Return after typing")
                        .accessibilityLabel("Press Return after typing")
                }

                Toggle("Save to \(targetName) Agent Vault (auto-login next time)", isOn: $saveToAgentVault)
                    .toggleStyle(.checkbox)
                    .font(.footnote)
                if saveToAgentVault {
                    TextField("Site key name (e.g. wells_fargo)", text: $agentSecretPrefix)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel("Site key name for remote Agent Vault")
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Apple Keychain Vault")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !isUnlocked {
                        Button {
                            Task { await unlockVault() }
                        } label: {
                            Label("Unlock with Touch ID", systemImage: "touchid")
                        }
                        .controlSize(.regular)
                    }
                }

                if isUnlocked {
                    if vaultItems.isEmpty {
                        Text("No saved Keychain items yet. Enter credentials above and save with a label below.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(spacing: 6) {
                                ForEach(vaultItems) { item in
                                    HStack(spacing: 6) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.label).font(.callout.weight(.medium))
                                            if !item.username.isEmpty {
                                                Text(item.username).font(.footnote).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        if !item.username.isEmpty && !item.secret.isEmpty {
                                            Button("Fill") {
                                                Task { await typeLogin(user: item.username, pass: item.secret, submit: pressEnterAfter) }
                                            }
                                            .buttonStyle(GhostMacProminentButtonStyle(fill: GhostMacTheme.primaryAction))
                                            .accessibilityLabel("Fill username and password for \(item.label)")
                                        }
                                        if !item.username.isEmpty {
                                            Button("User") {
                                                Task { await typeSingle(item.username, pressEnter: false) }
                                            }
                                            .controlSize(.regular)
                                            .accessibilityLabel("Type username for \(item.label)")
                                        }
                                        if !item.secret.isEmpty {
                                            Button("Pass") {
                                                Task { await typeSingle(item.secret, pressEnter: pressEnterAfter) }
                                            }
                                            .controlSize(.regular)
                                            .accessibilityLabel("Type password for \(item.label)")
                                        }
                                        Button(role: .destructive) {
                                            vaultItems.removeAll { $0.id == item.id }
                                            KeychainVault.saveItems(vaultItems)
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .controlSize(.regular)
                                        .accessibilityLabel("Delete \(item.label)")
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                        .frame(maxHeight: 130)
                    }

                    HStack(spacing: 6) {
                        TextField("Save above as label (e.g. Bank)", text: $newLabel)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Label for new Keychain vault item")
                        Button("Save") {
                            saveCurrentToVault()
                        }
                        .controlSize(.regular)
                        .disabled(newLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (username.isEmpty && password.isEmpty))
                    }
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if let statusMessage {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .onDisappear {
            clearFields()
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
        clearFields()
        onClose()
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
        clearFields()
        onClose()
    }

    private func clearFields() {
        username = ""
        password = ""
        otpCode = ""
    }
}
