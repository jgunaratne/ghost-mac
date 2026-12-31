import GhostMacShared
import XCTest

/// Not a test. XCTest is the only way iOS lets an app control other apps, so the helper is
/// packaged as one test that starts the agent and then keeps running.
final class PhoneAgentTests: XCTestCase {
    @MainActor
    func testRunPhoneAgent() throws {
        continueAfterFailure = true
        let agent = PhoneAgent()
        let token = PhoneAgentLink.token()
        guard !token.isEmpty else { throw XCTSkip("The helper can't read GhostMac's shared keychain.") }
        let server = PhoneAgentServer(agent: agent, token: token)
        try server.start()
        // GhostMac opened this helper; hand the screen straight back to it.
        agent.device.showGhostMac()
        while !agent.shouldExit {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        }
        server.stop()
    }

    override class func tearDown() {
        super.tearDown()
        // Ensure a standalone runner exits after XCTest teardown so iOS clears "Automation Running".
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
            exit(0)
        }
    }

    /// A missed tap is reported to Gemini, not treated as a test failure.
    override func record(_ issue: XCTIssue) {
        NSLog("GhostMac helper: %@", issue.compactDescription)
    }
}
