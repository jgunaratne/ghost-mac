import GhostMacShared
import SwiftUI
import UIKit

/// Invisible UIKeyInput responder that captures real-time iOS keyboard input
/// (typing, Return, Tab, Backspace, dictation, paste) and forwards it to the remote Mac.
struct RemoteKeyboardCaptureView: UIViewRepresentable {
    @Binding var isActive: Bool
    var onInsertText: (String) -> Void
    var onDeleteBackward: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> KeyCaptureUIView {
        let view = KeyCaptureUIView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: KeyCaptureUIView, context: Context) {
        context.coordinator.parent = self
        if isActive && !uiView.isFirstResponder {
            DispatchQueue.main.async {
                guard self.isActive, uiView.window != nil, !uiView.isFirstResponder else { return }
                uiView.becomeFirstResponder()
            }
        } else if !isActive && uiView.isFirstResponder {
            DispatchQueue.main.async {
                guard !self.isActive, uiView.isFirstResponder else { return }
                uiView.resignFirstResponder()
            }
        }
    }

    final class Coordinator {
        var parent: RemoteKeyboardCaptureView

        init(parent: RemoteKeyboardCaptureView) {
            self.parent = parent
        }

        func handleInsertText(_ text: String) {
            parent.onInsertText(text)
        }

        func handleDeleteBackward() {
            parent.onDeleteBackward()
        }

        func handleDidResignFirstResponder() {
            if parent.isActive {
                DispatchQueue.main.async {
                    self.parent.isActive = false
                }
            }
        }
    }

    final class KeyCaptureUIView: UIView, UIKeyInput {
        weak var coordinator: Coordinator?

        override var canBecomeFirstResponder: Bool { true }
        var hasText: Bool { true }

        // Disable iOS text mutations so passwords, URLs, and commands reach the Mac verbatim.
        var autocorrectionType: UITextAutocorrectionType = .no
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var spellCheckingType: UITextSpellCheckingType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no
        var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
        var keyboardAppearance: UIKeyboardAppearance = .dark
        var returnKeyType: UIReturnKeyType = .default

        func insertText(_ text: String) {
            coordinator?.handleInsertText(text)
        }

        func deleteBackward() {
            coordinator?.handleDeleteBackward()
        }

        @discardableResult
        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result {
                coordinator?.handleDidResignFirstResponder()
            }
            return result
        }
    }
}

/// Zoomable, pannable, and tappable remote display canvas.
/// Keeps tap coordinates aligned with the unscaled display at any zoom level.
struct ZoomableRemoteScreenView: View {
    @ObservedObject var videoStream: H264VideoStreamClient
    let fallbackImage: UIImage?
    let placeholderText: String
    let isConnected: Bool
    let interactionEnabled: Bool
    let lastTapPoint: CGPoint?
    @Binding var zoomScale: CGFloat
    @Binding var panOffset: CGSize
    let onTap: (CGPoint, CGSize) -> Void
    var onNonInteractiveTap: (() -> Void)? = nil

    static let minZoom: CGFloat = 1.0
    static let maxZoom: CGFloat = 5.0

    @State private var pinchStartScale: CGFloat?
    @State private var pinchStartOffset: CGSize?
    @State private var dragStartOffset: CGSize?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                H264DisplayView(streamClient: videoStream)
                    .opacity(videoStream.isStreaming ? 1 : 0)

                if !videoStream.isStreaming {
                    if let img = fallbackImage {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: isConnected ? "display" : "wifi.slash")
                                .font(.title)
                                .foregroundStyle(.secondary)
                            Text(placeholderText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                    }
                }

                if interactionEnabled {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { location in
                            onTap(location, geo.size)
                        }
                    if let pt = lastTapPoint {
                        Circle()
                            .stroke(Color.cyan, lineWidth: max(1.5, 3.0 / zoomScale))
                            .frame(width: 34 / zoomScale, height: 34 / zoomScale)
                            .position(pt)
                            .allowsHitTesting(false)
                    }
                } else if let onNonInteractiveTap {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onNonInteractiveTap()
                        }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .scaleEffect(zoomScale, anchor: .center)
            .offset(panOffset)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        guard interactionEnabled else { return }
                        let s0 = pinchStartScale ?? zoomScale
                        let off0 = pinchStartOffset ?? panOffset
                        if pinchStartScale == nil {
                            pinchStartScale = s0
                            pinchStartOffset = off0
                        }
                        let s1 = min(Self.maxZoom, max(Self.minZoom, s0 * value.magnification))
                        let ratio = s1 / max(s0, 0.001)
                        let focalX = value.startAnchor.x * geo.size.width - geo.size.width / 2
                        let focalY = value.startAnchor.y * geo.size.height - geo.size.height / 2
                        let rawOffset = CGSize(
                            width: focalX * (1 - ratio) + off0.width * ratio,
                            height: focalY * (1 - ratio) + off0.height * ratio
                        )
                        zoomScale = s1
                        panOffset = Self.clampedOffset(rawOffset, scale: s1, in: geo.size)
                    }
                    .onEnded { _ in
                        pinchStartScale = nil
                        pinchStartOffset = nil
                        if zoomScale < 1.05 {
                            withAnimation(.easeOut(duration: 0.18)) {
                                zoomScale = 1.0
                                panOffset = .zero
                            }
                        } else {
                            panOffset = Self.clampedOffset(panOffset, scale: zoomScale, in: geo.size)
                        }
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: (interactionEnabled && zoomScale > 1.01) ? 8 : 10_000)
                    .onChanged { value in
                        guard interactionEnabled, zoomScale > 1.01 else { return }
                        let base = dragStartOffset ?? panOffset
                        if dragStartOffset == nil {
                            dragStartOffset = base
                        }
                        let raw = CGSize(
                            width: base.width + value.translation.width,
                            height: base.height + value.translation.height
                        )
                        panOffset = Self.clampedOffset(raw, scale: zoomScale, in: geo.size)
                    }
                    .onEnded { _ in
                        dragStartOffset = nil
                    }
            )
            .onChange(of: geo.size) { _, newSize in
                panOffset = Self.clampedOffset(panOffset, scale: zoomScale, in: newSize)
            }
            .onChange(of: zoomScale) { _, newScale in
                if newScale <= 1.0 {
                    panOffset = .zero
                } else {
                    panOffset = Self.clampedOffset(panOffset, scale: newScale, in: geo.size)
                }
            }
        }
    }

    static func clampedOffset(_ proposed: CGSize, scale: CGFloat, in size: CGSize) -> CGSize {
        guard scale > 1.0 else { return .zero }
        let maxX = max(0, (size.width * (scale - 1.0)) / 2.0)
        let maxY = max(0, (size.height * (scale - 1.0)) / 2.0)
        return CGSize(
            width: min(maxX, max(-maxX, proposed.width)),
            height: min(maxY, max(-maxY, proposed.height))
        )
    }
}

/// Fullscreen remote Mac viewer with live iOS keyboard typing, Mac shortcut bar,
/// pinch-to-zoom, pan, and Quick Fill support.
struct FullscreenRemoteDisplayView: View {
    @ObservedObject var client: RemoteClient
    @ObservedObject var videoStream: H264VideoStreamClient
    @Binding var isPresented: Bool
    @Binding var rightClickNext: Bool
    let lastTapPoint: CGPoint?
    let onTap: (CGPoint, CGSize) -> Void

    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var isKeyboardActive = false
    @State private var showQuickFill = false

    // Armed one-shot Mac modifiers for keyboard input
    @State private var commandArmed = false
    @State private var controlArmed = false
    @State private var optionArmed = false
    @State private var shiftArmed = false

    private var activeModifierNames: [String] {
        var mods: [String] = []
        if commandArmed { mods.append("command") }
        if controlArmed { mods.append("control") }
        if optionArmed { mods.append("option") }
        if shiftArmed { mods.append("shift") }
        return mods
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Hidden real-time keyboard responder
            RemoteKeyboardCaptureView(
                isActive: $isKeyboardActive,
                onInsertText: { text in
                    handleKeyboardInsert(text)
                },
                onDeleteBackward: {
                    handleKeyboardBackspace()
                }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)

            // Zoomable & pannable remote display
            ZoomableRemoteScreenView(
                videoStream: videoStream,
                fallbackImage: client.fallbackImage,
                placeholderText: client.connectionError ?? client.screenError ?? videoStream.lastError ?? "Connecting to \(client.displayHostName)…",
                isConnected: client.isConnected,
                interactionEnabled: true,
                lastTapPoint: lastTapPoint,
                zoomScale: $zoomScale,
                panOffset: $panOffset,
                onTap: onTap
            )
            .ignoresSafeArea(.container)

            // Floating HUD overlays (respects safe area + keyboard so accessory bar sits above iOS keyboard)
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    zoomControlPill
                    Spacer()
                    rightToolbar
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Spacer()

                if let msg = client.feedbackMessage, !msg.isEmpty {
                    feedbackBanner(msg)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                }

                if isKeyboardActive {
                    keyboardAccessoryBar
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isKeyboardActive)
        .sheet(isPresented: $showQuickFill) {
            QuickFillSheet(
                targetName: client.activeProfileName,
                sendInput: { req in await client.sendInput(req) },
                saveAgentSecrets: { secrets in await client.saveRemoteSecrets(secrets) }
            )
        }
        .onDisappear {
            isKeyboardActive = false
        }
    }

    private func feedbackBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(.white)
                .lineLimit(3)
                .accessibilityLabel("Alert: \(message)")
            Spacer(minLength: 4)
            Button {
                client.feedbackMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss alert message")
        }
        .font(.footnote.weight(.semibold))
        .padding(.leading, 12)
        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
    }

    private var zoomControlPill: some View {
        GhostGlassGroup(spacing: 4) {
            HStack(spacing: 2) {
                Button {
                    adjustZoom(by: -0.5)
                } label: {
                    Image(systemName: "minus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(zoomScale > ZoomableRemoteScreenView.minZoom ? .white : .white.opacity(0.4))
                        .frame(width: 34, height: 36)
                }
                .disabled(zoomScale <= ZoomableRemoteScreenView.minZoom)
                .accessibilityLabel("Zoom out")

                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        zoomScale = 1.0
                        panOffset = .zero
                    }
                } label: {
                    Text(String(format: "%.1f×", zoomScale))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 36)
                }
                .accessibilityLabel("Zoom level \(String(format: "%.1f", zoomScale))x. Tap to reset.")

                Button {
                    adjustZoom(by: 0.5)
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(zoomScale < ZoomableRemoteScreenView.maxZoom ? .white : .white.opacity(0.4))
                        .frame(width: 34, height: 36)
                }
                .disabled(zoomScale >= ZoomableRemoteScreenView.maxZoom)
                .accessibilityLabel("Zoom in")
            }
            .padding(.horizontal, 4)
            .ghostGlassCapsule(interactive: true)
        }
    }

    private var rightToolbar: some View {
        GhostGlassGroup(spacing: 10) {
            VStack(spacing: 10) {
                Button {
                    isKeyboardActive = false
                    isPresented = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .ghostGlassCircle(interactive: true)
                }
                .accessibilityLabel("Close full screen display")

                Button {
                    isKeyboardActive.toggle()
                } label: {
                    Image(systemName: isKeyboardActive ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .ghostGlassCircle(interactive: true, tint: isKeyboardActive ? .accentColor : nil)
                }
                .accessibilityLabel(isKeyboardActive ? "Hide keyboard" : "Show keyboard to type on \(client.activeProfileName)")

                Button {
                    isKeyboardActive = false
                    showQuickFill = true
                } label: {
                    Image(systemName: "key.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .ghostGlassCircle(interactive: true)
                }
                .accessibilityLabel("Quick Fill passwords and 2FA")

                Button {
                    rightClickNext.toggle()
                } label: {
                    Text(rightClickNext ? "R-Click ✓" : "R-Click")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .ghostGlassCapsule(interactive: true, tint: rightClickNext ? .accentColor : nil)
                }
                .accessibilityLabel(rightClickNext ? "Right click armed for next tap" : "Arm right click for next tap")
            }
        }
    }

    private var keyboardAccessoryBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                GhostGlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        accessoryKey("⌘", active: commandArmed, accessibilityLabel: "Command modifier") {
                            commandArmed.toggle()
                        }
                        accessoryKey("⌃", active: controlArmed, accessibilityLabel: "Control modifier") {
                            controlArmed.toggle()
                        }
                        accessoryKey("⌥", active: optionArmed, accessibilityLabel: "Option modifier") {
                            optionArmed.toggle()
                        }
                        accessoryKey("⇧", active: shiftArmed, accessibilityLabel: "Shift modifier") {
                            shiftArmed.toggle()
                        }
                        accessoryKey("Esc", accessibilityLabel: "Escape key") {
                            sendSpecialKey("escape")
                        }
                        accessoryKey("Tab", accessibilityLabel: "Tab key") {
                            sendSpecialKey("tab")
                        }
                        accessoryKey("⌘Space", accessibilityLabel: "Spotlight shortcut") {
                            clearModifiers()
                            client.enqueueInput(ManualInputRequest(action: "key", keys: ["command", "space"]))
                        }
                        accessoryKey("⌫", accessibilityLabel: "Delete key") {
                            sendSpecialKey("delete")
                        }
                        accessoryKey("⏎", accessibilityLabel: "Return key") {
                            sendSpecialKey("return")
                        }
                        accessoryKey("←", accessibilityLabel: "Left arrow") {
                            sendSpecialKey("left")
                        }
                        accessoryKey("↑", accessibilityLabel: "Up arrow") {
                            sendSpecialKey("up")
                        }
                        accessoryKey("↓", accessibilityLabel: "Down arrow") {
                            sendSpecialKey("down")
                        }
                        accessoryKey("→", accessibilityLabel: "Right arrow") {
                            sendSpecialKey("right")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Button("Done") {
                clearModifiers()
                isKeyboardActive = false
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .ghostGlassCapsule(interactive: true, tint: .accentColor)
            .accessibilityLabel("Dismiss keyboard")
        }
        .padding(6)
        .ghostGlassCard(cornerRadius: 18)
    }

    private func accessoryKey(
        _ title: String,
        active: Bool = false,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(minWidth: 36, minHeight: 36)
                .ghostGlassCapsule(interactive: true, tint: active ? .accentColor : nil)
        }
        .accessibilityLabel(accessibilityLabel)
    }

    private func adjustZoom(by delta: CGFloat) {
        withAnimation(.easeOut(duration: 0.18)) {
            let next = min(ZoomableRemoteScreenView.maxZoom, max(ZoomableRemoteScreenView.minZoom, zoomScale + delta))
            zoomScale = (next * 10).rounded() / 10
            if zoomScale <= 1.0 {
                panOffset = .zero
            }
        }
    }

    private func clearModifiers() {
        commandArmed = false
        controlArmed = false
        optionArmed = false
        shiftArmed = false
    }

    private func sendSpecialKey(_ key: String) {
        let keys = activeModifierNames + [key]
        clearModifiers()
        client.enqueueInput(ManualInputRequest(action: "key", keys: keys))
    }

    /// Shifted US-layout symbols mapped to the unshifted key names InputController expects.
    private static let unshiftedKeys: [String: String] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5",
        "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\",
        ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/",
        "~": "`"
    ]

    private func handleKeyboardInsert(_ text: String) {
        guard !text.isEmpty else { return }

        var mods = activeModifierNames
        if !mods.isEmpty && text.count == 1 {
            let shiftWasArmed = shiftArmed
            clearModifiers()
            let mappedKey: String
            switch text {
            case "\n": mappedKey = "return"
            case "\t": mappedKey = "tab"
            case " ": mappedKey = "space"
            default:
                let unshifted = Self.unshiftedKeys[text]
                mappedKey = unshifted ?? text.lowercased()
                // A capital or shifted symbol implies Shift, e.g. ⌘ then "Z" is ⌘⇧Z.
                if !shiftWasArmed, unshifted != nil || mappedKey != text {
                    mods.append("shift")
                }
            }
            client.enqueueInput(ManualInputRequest(action: "key", keys: mods + [mappedKey]))
            return
        }

        if text == "\n" {
            client.enqueueInput(ManualInputRequest(action: "key", keys: ["return"]))
        } else if text == "\t" {
            client.enqueueInput(ManualInputRequest(action: "key", keys: ["tab"]))
        } else {
            client.enqueueInput(ManualInputRequest(action: "type", text: text, pressEnter: false))
        }
    }

    private func handleKeyboardBackspace() {
        let keys = activeModifierNames + ["delete"]
        clearModifiers()
        client.enqueueInput(ManualInputRequest(action: "key", keys: keys))
    }
}
