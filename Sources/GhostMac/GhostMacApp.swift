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
            } else if !client.isConnected {
                Image(systemName: "display.trianglebadge.exclamationmark")
            } else if client.status?.state == .running {
                Image(systemName: "sparkles.tv.fill")
            } else {
                Image(systemName: "display")
            }
        }
        .menuBarExtraStyle(.window)

        Window("GhostMac Display", id: "expanded-viewer") {
            ExpandedViewerWindow(client: client, videoStream: client.videoStream)
        }
    }
}
