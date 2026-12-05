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

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)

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
                onOpenExpandedViewer: { [weak self] in self?.openExpandedViewerWindow() }
            )
        )
        hostingController.sizingOptions = .preferredContentSize
        popover.contentViewController = hostingController

        client.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusIcon()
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
        } else if !client.isConnected {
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

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverWillShow(_ notification: Notification) {
        if !popoverIsViewing {
            popoverIsViewing = true
            client.beginViewing()
        }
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
        popover.performClose(nil)
        if !expandedIsViewing {
            expandedIsViewing = true
            client.beginViewing()
        }
        if let win = expandedWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }
        let hc = NSHostingController(
            rootView: ExpandedViewerWindow(
                client: client,
                videoStream: client.videoStream,
                manageViewingLifecycle: false,
                onOpenQuickFill: { [weak self] in self?.openQuickFillWindow() }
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
