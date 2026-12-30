import Foundation
import GhostMacShared

/// Serves this Mac's LM Studio to the user's other agents through GhostMac's authenticated server.
enum LMStudioRelay {
    typealias Reply = (status: Int, body: Data)

    static func models() async -> Reply {
        let (baseURL, apiKey) = await configuration()
        guard LMStudioLauncher.isThisMac(baseURL) else { return notLocal }
        let listing = await LMStudioLauncher.shared.listModels(baseURL: baseURL, apiKey: apiKey)
        guard listing.ok else { return failure(502, listing.error ?? "LM Studio is not responding.") }
        let data = listing.models.map { ["id": $0.id, "object": "model"] }
        return json(200, ["object": "list", "data": data])
    }

    static func chatCompletion(body: Data) async -> Reply {
        let (baseURL, apiKey) = await configuration()
        guard LMStudioLauncher.isThisMac(baseURL) else { return notLocal }
        guard let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let model = payload["model"] as? String, !model.isEmpty else {
            return failure(400, "Expected a chat completion request with a model.")
        }
        guard let url = URL(string: GhostMacURL.normalizeOpenAIBase(baseURL) + "/chat/completions") else {
            return failure(502, "Invalid LM Studio URL.")
        }
        do {
            try await LMStudioLauncher.shared.prepare(baseURL: baseURL, apiKey: apiKey, model: model)
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = LMStudioAPIClient.requestTimeout
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = body
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 502, data)
        } catch {
            return failure(502, error.localizedDescription)
        }
    }

    /// Relaying onwards to a third machine could loop, so only a model on this Mac is served.
    private static var notLocal: Reply {
        failure(400, "This Mac is not set up to use its own LM Studio.")
    }

    private static func configuration() async -> (baseURL: String, apiKey: String) {
        await MainActor.run { (GeminiNeonAgent.shared.lmStudioBaseURL, GeminiNeonAgent.shared.effectiveLMStudioApiKey) }
    }

    private static func failure(_ status: Int, _ message: String) -> Reply {
        json(status, ["error": ["message": message]])
    }

    private static func json(_ status: Int, _ object: [String: Any]) -> Reply {
        (status, (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8))
    }
}
