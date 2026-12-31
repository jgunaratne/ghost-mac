import GhostMacShared
import UIKit
import XCTest

/// Everything the agent can see and do on the phone.
@MainActor
final class PhoneDevice {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let ghostMac = XCUIApplication(bundleIdentifier: PhoneAgentLink.appBundleID)
    private(set) var screenSize = UIScreen.main.bounds.size
    private var lastApp: XCUIApplication?

    static let knownApps: [String: String] = [
        "settings": "com.apple.Preferences", "safari": "com.apple.mobilesafari", "messages": "com.apple.MobileSMS",
        "mail": "com.apple.mobilemail", "calendar": "com.apple.mobilecal", "photos": "com.apple.mobileslideshow",
        "camera": "com.apple.camera", "maps": "com.apple.Maps", "clock": "com.apple.mobiletimer", "notes": "com.apple.mobilenotes",
        "reminders": "com.apple.reminders", "phone": "com.apple.mobilephone", "contacts": "com.apple.MobileAddressBook",
        "app store": "com.apple.AppStore", "music": "com.apple.Music", "podcasts": "com.apple.podcasts", "weather": "com.apple.weather",
        "files": "com.apple.DocumentsApp", "health": "com.apple.Health", "wallet": "com.apple.Passbook", "calculator": "com.apple.calculator",
        "shortcuts": "com.apple.shortcuts", "facetime": "com.apple.facetime", "news": "com.apple.news", "home": "com.apple.Home",
        "find my": "com.apple.findmy", "chrome": "com.google.chrome.ios", "gmail": "com.google.Gmail", "google maps": "com.google.Maps",
        "youtube": "com.google.ios.youtube"
    ]

    var isGhostMacInFront: Bool { ghostMac.state == .runningForeground }

    func showGhostMac() {
        ghostMac.activate()
    }

    func goHome() {
        XCUIDevice.shared.press(.home)
    }

    /// Goes back to the app being worked on, for use after GhostMac came forward for an approval.
    func returnToWork() {
        if let lastApp, lastApp.state != .notRunning, lastApp.state != .unknown {
            lastApp.activate()
        } else {
            goHome()
        }
    }

    func rememberFrontApp() {
        for bundleID in Self.knownApps.values {
            let app = XCUIApplication(bundleIdentifier: bundleID)
            if app.state == .runningForeground {
                lastApp = app
                return
            }
        }
    }

    func screenshot(maxHeight: CGFloat = 1400) -> Data? {
        let image = XCUIScreen.main.screenshot().image
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        screenSize = image.size
        let longest = max(image.size.width, image.size.height) * image.scale
        let factor = min(1, maxHeight / longest)
        let target = CGSize(width: image.size.width * image.scale * factor, height: image.size.height * image.scale * factor)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: 0.72) { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    func touch(from start: CGPoint, to end: CGPoint? = nil, hold: TimeInterval = 0.06, move: TimeInterval = 0, taps: Int = 1) throws {
        try TouchSynthesizer.touch(from: points(start), to: points(end ?? start), hold: hold, move: move, taps: taps, orientation: orientation)
    }

    func type(_ text: String) throws {
        try TouchSynthesizer.typeText(text)
    }

    /// Opens an app directly when its identifier is known, and otherwise searches for it by name.
    func open(app name: String) async throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw failure("An app name is required.") }
        guard trimmed.lowercased() != "ghostmac", trimmed != PhoneAgentLink.appBundleID else {
            throw failure("GhostMac is the app running this task, so it can't be controlled.")
        }
        if let bundleID = Self.knownApps[trimmed.lowercased()] {
            let app = XCUIApplication(bundleIdentifier: bundleID)
            app.activate()
            if app.state == .runningForeground {
                lastApp = app
                return "Opened \(trimmed)."
            }
        }
        goHome()
        try await Task.sleep(nanoseconds: 900_000_000)
        try touch(from: CGPoint(x: 500, y: 400), to: CGPoint(x: 500, y: 700), hold: 0.02, move: 0.25)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        try type(trimmed)
        return "Searched the phone for \(trimmed). Tap the right app in the results; if none is shown, it may not be installed."
    }

    func open(url string: String) throws -> String {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw failure("Only http and https links can be opened.")
        }
        XCUIDevice.shared.system.open(url)
        lastApp = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        return "Opened \(string)."
    }

    private func points(_ normalized: CGPoint) -> CGPoint {
        // Stay a hair inside the edges; touches exactly on them are dropped.
        CGPoint(
            x: min(max(normalized.x / 1000 * screenSize.width, 1), screenSize.width - 1),
            y: min(max(normalized.y / 1000 * screenSize.height, 1), screenSize.height - 1)
        )
    }

    private var orientation: UIInterfaceOrientation {
        guard screenSize.width > screenSize.height else { return .portrait }
        return XCUIDevice.shared.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "GhostMacPhoneAgent", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
