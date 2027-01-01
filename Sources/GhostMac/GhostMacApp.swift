import AppKit
import Combine
import GhostMacShared
import SwiftUI

@MainActor
final class GhostMacAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    let client = GhostMacClient()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()
    private var popoverIsViewing = false
    private var expandedIsViewing = false

    private var expandedWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var quickFillWindow: NSWindow?

    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var lastScrollSent = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        setupMainMenu()
        installInputMonitors()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let hostingController = NSHostingController(
            rootView: GhostMacPopoverView(
                client: client,
                videoStream: client.videoStream,
                manageViewingLifecycle: false,
                onOpenSettings: { [weak self] in self?.openSettingsWindow() },
                onOpenQuickFill: { [weak self] in self?.openQuickFillWindow() },
                onOpenExpandedViewer: { [weak self] in self?.openExpandedViewerWindow() },
                onFocusDisplay: { [weak self] in self?.focusPopoverDisplay() },
                onClosePopover: { [weak self] in self?.popover.performClose(nil) }
            )
        )
        hostingController.sizingOptions = .preferredContentSize
        popover.contentViewController = hostingController

        client.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateStatusIcon()
                if self.client.isThisMac, self.expandedWindow?.isVisible == true {
                    self.expandedWindow?.close()
                }
            }
            .store(in: &cancellables)

        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }

        if client.needsAttention {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed, .labelColor])
            let img = NSImage(systemSymbolName: "bell.badge.fill", accessibilityDescription: "GhostMac: approval needed")?
                .withSymbolConfiguration(config)
            img?.isTemplate = false
            button.image = img
            button.title = " !"
            button.imagePosition = .imageLeading
        } else if !client.canSend {
            let img = NSImage(systemSymbolName: "display.trianglebadge.exclamationmark", accessibilityDescription: "GhostMac: offline")
            img?.isTemplate = true
            button.image = img
            button.title = ""
            button.imagePosition = .imageOnly
        } else if client.status?.state == .running {
            let img = NSImage(systemSymbolName: "sparkles.tv.fill", accessibilityDescription: "GhostMac: task running")
            img?.isTemplate = true
            button.image = img
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            let img = NSImage(systemSymbolName: "display", accessibilityDescription: "GhostMac: connected")
            img?.isTemplate = true
            button.image = img
            button.title = ""
            button.imagePosition = .imageOnly
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeInputMonitors()
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit GhostMac", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func shouldForwardInput(for event: NSEvent) -> Bool {
        guard client.isConnected, !client.isThisMac else { return false }
        guard let win = event.window ?? NSApp.keyWindow, win.attachedSheet == nil else {
            return false
        }
        let popoverWin = popover.isShown ? popover.contentViewController?.view.window : nil
        let isPopover = (popoverWin != nil && win === popoverWin)
        let isExpanded = (expandedWindow?.isVisible == true && win === expandedWindow)
        guard isExpanded || (isPopover && client.popoverInteractMode) else {
            return false
        }
        if win.firstResponder is NSText {
            return false
        }
        return true
    }

    private func installInputMonitors() {
        removeInputMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard self.shouldForwardInput(for: event) else { return false }
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
                    return false
                }
                if let inputReq = KeyEventMapper.map(event) {
                    self.client.enqueueInput(inputReq)
                    return true
                }
                return false
            }
            return consumed ? nil : event
        }

        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard self.shouldForwardInput(for: event) else { return false }
                let now = Date()
                if now.timeIntervalSince(self.lastScrollSent) < 0.08 {
                    return true
                }
                let dy = Int32(event.scrollingDeltaY.rounded())
                let dx = Int32(event.scrollingDeltaX.rounded())
                guard dx != 0 || dy != 0 else { return false }
                self.lastScrollSent = now
                let clampedDy: Int32 = dy == 0 ? 0 : max(-10, min(10, dy / 3 == 0 ? (dy > 0 ? 1 : -1) : dy / 3))
                let clampedDx: Int32 = dx == 0 ? 0 : max(-10, min(10, dx / 3 == 0 ? (dx > 0 ? 1 : -1) : dx / 3))
                self.client.enqueueInput(ManualInputRequest(action: "scroll", x: 500, y: 500, deltaX: clampedDx, deltaY: clampedDy))
                return true
            }
            return consumed ? nil : event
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

    private func focusPopoverDisplay() {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        guard let win = popover.contentViewController?.view.window else { return }
        win.makeKey()
        win.makeFirstResponder(nil)
    }

    private func focusExpandedDisplay() {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        guard let win = expandedWindow else { return }
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(nil)
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            // Follow the system appearance; otherwise the popover can inherit the menu bar's,
            // which may be dark in Light Mode and leaves white icons on a light background.
            popover.appearance = NSApp.effectiveAppearance
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            focusPopoverDisplay()
        }
    }

    func popoverWillShow(_ notification: Notification) {
        if !popoverIsViewing {
            popoverIsViewing = true
            client.beginViewing()
        }
    }

    func popoverDidShow(_ notification: Notification) {
        focusPopoverDisplay()
    }

    func popoverDidClose(_ notification: Notification) {
        if popoverIsViewing {
            popoverIsViewing = false
            client.endViewing()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === expandedWindow, expandedIsViewing {
            expandedIsViewing = false
            client.endViewing()
        }
    }

    func openExpandedViewerWindow() {
        guard !client.isThisMac else { return }
        popover.performClose(nil)
        if !expandedIsViewing {
            expandedIsViewing = true
            client.beginViewing()
        }
        if let win = expandedWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async {
                win.makeFirstResponder(nil)
            }
            return
        }
        let hc = NSHostingController(
            rootView: ExpandedViewerWindow(
                client: client,
                videoStream: client.videoStream,
                manageViewingLifecycle: false,
                onOpenQuickFill: { [weak self] in self?.openQuickFillWindow() },
                onFocusDisplay: { [weak self] in self?.focusExpandedDisplay() }
            )
        )
        let win = NSWindow(contentViewController: hc)
        win.title = "GhostMac Display"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 1120, height: 760))
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        expandedWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            win.makeFirstResponder(nil)
        }
    }

    func openSettingsWindow() {
        popover.performClose(nil)
        if let win = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }
        let hc = NSHostingController(
            rootView: GhostMacSettingsView(
                client: client,
                onClose: { [weak self] in self?.settingsWindow?.close() }
            )
        )
        hc.sizingOptions = .preferredContentSize
        let win = NSWindow(contentViewController: hc)
        win.title = "GhostMac Settings"
        win.styleMask = [.titled, .closable]
        win.center()
        win.isReleasedWhenClosed = false
        settingsWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func openQuickFillWindow() {
        popover.performClose(nil)
        if let win = quickFillWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }
        let hc = NSHostingController(
            rootView: GhostMacQuickFillWindow(
                client: client,
                onClose: { [weak self] in self?.quickFillWindow?.close() }
            )
        )
        hc.sizingOptions = .preferredContentSize
        let win = NSWindow(contentViewController: hc)
        win.title = "GhostMac Quick Fill"
        win.styleMask = [.titled, .closable]
        win.center()
        win.isReleasedWhenClosed = false
        quickFillWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}

@main
@MainActor
enum GhostMacMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = GhostMacAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
