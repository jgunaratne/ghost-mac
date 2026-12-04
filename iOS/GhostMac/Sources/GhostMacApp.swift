import SwiftUI

@main
struct GhostMacApp: App {
    @StateObject private var client = RemoteClient()

    var body: some Scene {
        WindowGroup {
            ContentView(client: client, videoStream: client.videoStream)
        }
    }
}
