import AppKit
import GhostMacShared
import SwiftUI

@main
struct GhostMacApp: App {
    @StateObject private var client = GhostMacClient()

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            GhostMacPopoverView(client: client, videoStream: client.videoStream)
        } label: {
            if client.needsAttention {
                HStack(spacing: 2) {
                    Image(systemName: "bell.badge.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.red, .primary)
                    Text("!")
                        .font(.caption2.bold())
                }
                .accessibilityLabel("GhostMac: approval needed")
            } else if !client.isConnected {
                Image(systemName: "display.trianglebadge.exclamationmark")
                    .accessibilityLabel("GhostMac: offline")
            } else if client.status?.state == .running {
                Image(systemName: "sparkles.tv.fill")
                    .accessibilityLabel("GhostMac: task running")
            } else {
                Image(systemName: "display")
                    .accessibilityLabel("GhostMac: connected")
            }
        }
        .menuBarExtraStyle(.window)

        Window("GhostMac Display", id: "expanded-viewer") {
            ExpandedViewerWindow(client: client, videoStream: client.videoStream)
        }

        Window("GhostMac Settings", id: "settings") {
            GhostMacSettingsView(client: client)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("GhostMac Quick Fill", id: "quick-fill") {
            GhostMacQuickFillWindow(client: client)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}
