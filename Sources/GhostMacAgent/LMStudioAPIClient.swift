import Foundation
import GhostMacShared

/// OpenAI-compatible client for LM Studio (and other local servers such as llama.cpp, Ollama, vLLM, or MLX-LM).
enum LMStudioAPIClient {
    static let requestTimeout: TimeInterval = 300
    static let discoveryTimeout: TimeInterval = 8

    // MARK: - Chat Completions

    static func chatCompletion(
        baseURL: String,
        apiKey: String,
        model: String,
        messages: [[String: Any]],
        session: URLSession = .shared
    ) async throws -> AgentTurnResponse {
        let normalized = GhostMacURL.normalizeOpenAIBase(baseURL)
        guard let url = URL(string: normalized + "/chat/completions"),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw NSError(
                domain: "LMStudioAPI",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid LM Studio URL: \(baseURL)"]
            )
        }

        let systemPrompt = GeminiAPIClient.buildFullSystemPrompt(for: .lmStudio)
        var fullMessages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt]
        ]
        fullMessages.append(contentsOf: messages)

        let body: [String: Any] = [
            "model": model,
            "messages": fullMessages,
            "tools": openAITools,
            "tool_choice": "auto",
            "temperature": 0.2,
            "max_tokens": 4096,
            "stream": false
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError where isConnectionFailure(urlError) {
            throw NSError(
                domain: "LMStudioAPI",
                code: urlError.errorCode,
                userInfo: [NSLocalizedDescriptionKey: connectionErrorMessage(baseURL: normalized, error: urlError)]
            )
        }

        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = extractErrorMessage(from: json)
                ?? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "LMStudioAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        return try parseChatCompletion(json, model: model)
    }

    static func summarize(
        baseURL: String,
        apiKey: String,
        model: String,
        prompt: String,
        session: URLSession = .shared
    ) async throws -> String {
        let normalized = GhostMacURL.normalizeOpenAIBase(baseURL)
        guard let url = URL(string: normalized + "/chat/completions"),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw NSError(domain: "LMStudioAPI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid LM Studio URL: \(baseURL)"])
        }
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": "You produce concise, accurate summaries of agent conversation history. Preserve concrete facts, paths, URLs, and decisions."],
                ["role": "user", "content": prompt]
            ],
            "temperature": 0.1,
            "max_tokens": 1024,
            "stream": false
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = extractErrorMessage(from: json) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "LMStudioAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        let parsed = try parseChatCompletion(json, model: model)
        let text = parsed.textChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            throw NSError(domain: "LMStudioAPI", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty summary response"])
        }
        return text
    }

    static func parseChatCompletion(_ json: [String: Any], model: String) throws -> AgentTurnResponse {
        let promptTokens = GeminiAPIClient.intArg((json["usage"] as? [String: Any])?["prompt_tokens"])
        guard let choices = json["choices"] as? [[String: Any]],
              let first = choices.first else {
            let errMsg = extractErrorMessage(from: json) ?? "No choices returned from \(model)."
            throw NSError(domain: "LMStudioAPI", code: -2, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }

        let finishReason = (first["finish_reason"] as? String) ?? "unknown"
        guard let message = first["message"] as? [String: Any] else {
            return AgentTurnResponse(
                thoughts: [],
                textChunks: [],
                toolCalls: [],
                finishReason: finishReason,
                rawAssistantMessage: nil,
                promptTokens: promptTokens
            )
        }

        var thoughts: [String] = []
        let structuredReasoning = ((message["reasoning_content"] as? String) ?? (message["reasoning"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        if let structuredReasoning {
            thoughts.append(structuredReasoning)
        }

        let rawContent = extractTextContent(from: message["content"])
        let separated = stripThinkTags(from: rawContent)
        thoughts.append(contentsOf: separated.thoughts)
        var visibleText = separated.visible

        var parsedCalls: [AgentToolCall] = []
        var normalizedToolCalls: [[String: Any]] = []

        if let rawCalls = message["tool_calls"] as? [[String: Any]] {
            for (index, item) in rawCalls.enumerated() {
                guard let fn = item["function"] as? [String: Any],
                      let name = (fn["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else {
                    continue
                }
                let callId = (item["id"] as? String)?.nonEmpty ?? "call_\(UUID().uuidString.prefix(8))_\(index)"
                let (args, rawArgsString, parseError) = parseArguments(fn["arguments"])
                parsedCalls.append(AgentToolCall(id: callId, name: name, args: args, parseError: parseError))
                normalizedToolCalls.append([
                    "id": callId,
                    "type": "function",
                    "function": [
                        "name": name,
                        "arguments": rawArgsString
                    ]
                ])
            }
        }

        // Fallback for open-source chat templates that emit <tool_call>{...}</tool_call> inline in content.
        if parsedCalls.isEmpty && visibleText.contains("<tool_call>") {
            let extracted = extractInlineToolCalls(from: visibleText)
            if !extracted.calls.isEmpty {
                visibleText = extracted.remainingText
                for call in extracted.calls {
                    parsedCalls.append(call)
                    let argsJSON = jsonString(from: call.args)
                    normalizedToolCalls.append([
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.name,
                            "arguments": argsJSON
                        ]
                    ])
                }
            }
        }

        var textChunks: [String] = []
        if let clean = visibleText.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
            textChunks.append(clean)
        }

        var assistantMessage: [String: Any]?
        if !textChunks.isEmpty || !normalizedToolCalls.isEmpty {
            var msg: [String: Any] = [
                "role": "assistant",
                "content": textChunks.joined(separator: "\n")
            ]
            // Preserve structured reasoning for thinking models (e.g. Qwen 4, Gemma 4)
            // so multi-turn tool calls keep the expected chat template and KV-cache prefix.
            if let structuredReasoning {
                msg["reasoning_content"] = structuredReasoning
            }
            if !normalizedToolCalls.isEmpty {
                msg["tool_calls"] = normalizedToolCalls
            }
            assistantMessage = msg
        }

        return AgentTurnResponse(
            thoughts: thoughts,
            textChunks: textChunks,
            toolCalls: parsedCalls,
            finishReason: finishReason,
            rawAssistantMessage: assistantMessage,
            promptTokens: promptTokens
        )
    }

    // MARK: - Message Builders

    static func makeUserMessage(text: String, jpeg: Data?) -> [String: Any] {
        guard let jpeg else {
            return ["role": "user", "content": text]
        }
        return [
            "role": "user",
            "content": [
                ["type": "text", "text": text],
                [
                    "type": "image_url",
                    "image_url": [
                        "url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
                    ]
                ]
            ]
        ]
    }

    static func makeToolResultMessages(
        results: [(call: AgentToolCall, response: [String: Any])],
        jpeg: Data?
    ) -> [[String: Any]] {
        var out: [[String: Any]] = results.map { item in
            [
                "role": "tool",
                "tool_call_id": item.call.id,
                "name": item.call.name,
                "content": jsonString(from: item.response)
            ]
        }
        // OpenAI-compatible servers expect tool messages to contain plain text, so attach
        // the updated screenshot as a follow-up user message for vision models.
        if let jpeg {
            out.append(makeUserMessage(
                text: "Here is the fresh screenshot captured automatically after executing the tool call(s). Inspect it to continue, or reply with a concise final summary if the task is complete.",
                jpeg: jpeg
            ))
        }
        return out
    }

    static func pruneOldScreenshots(in messages: inout [[String: Any]], keepLast: Int) {
        var imageIndices: [Int] = []
        for idx in messages.indices {
            if let parts = messages[idx]["content"] as? [[String: Any]],
               parts.contains(where: { ($0["type"] as? String) == "image_url" }) {
                imageIndices.append(idx)
            }
        }
        guard imageIndices.count > keepLast else { return }
        for idx in imageIndices.dropLast(keepLast) {
            guard var parts = messages[idx]["content"] as? [[String: Any]] else { continue }
            parts.removeAll { ($0["type"] as? String) == "image_url" }
            let texts = parts.compactMap { $0["text"] as? String }
            if texts.isEmpty {
                messages[idx]["content"] = "[previous screenshot omitted]"
            } else {
                messages[idx]["content"] = texts.joined(separator: "\n") + "\n[previous screenshot omitted]"
            }
        }
    }

    // MARK: - Model Discovery

    static func listModels(
        baseURL: String,
        apiKey: String = "",
        session: URLSession = .shared
    ) async -> AvailableModelsResponse {
        let normalized = GhostMacURL.normalizeOpenAIBase(baseURL)
        guard let comps = URLComponents(string: normalized),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return AvailableModelsResponse(ok: false, baseURL: normalized, models: [], error: "Invalid LM Studio URL.")
        }

        // Prefer LM Studio's native model endpoints when talking to a standard /v1 root so we can
        // show display names, vision/tool-use capabilities, loaded state, and hide embedding models.
        if comps.path == "/v1", let origin = originString(from: comps) {
            if let v1URL = URL(string: origin + "/api/v1/models") {
                do {
                    if let json = try await fetchJSON(url: v1URL, apiKey: apiKey, session: session),
                       let models = parseLMStudioV1Models(json) {
                        return AvailableModelsResponse(ok: true, baseURL: normalized, models: sortModels(models))
                    }
                } catch let urlError as URLError where isConnectionFailure(urlError) {
                    return AvailableModelsResponse(
                        ok: false,
                        baseURL: normalized,
                        models: [],
                        error: connectionErrorMessage(baseURL: normalized, error: urlError)
                    )
                } catch {
                    // Fall through to /api/v0/models and /v1/models
                }
            }

            if let v0URL = URL(string: origin + "/api/v0/models") {
                if let json = try? await fetchJSON(url: v0URL, apiKey: apiKey, session: session),
                   let models = parseLMStudioV0Models(json) {
                    return AvailableModelsResponse(ok: true, baseURL: normalized, models: sortModels(models))
                }
            }
        }

        guard let openAIURL = URL(string: normalized + "/models") else {
            return AvailableModelsResponse(ok: false, baseURL: normalized, models: [], error: "Invalid models URL.")
        }

        do {
            guard let json = try await fetchJSON(url: openAIURL, apiKey: apiKey, session: session),
                  let models = parseOpenAIModels(json) else {
                return AvailableModelsResponse(ok: false, baseURL: normalized, models: [], error: "Unexpected response from \(normalized)/models.")
            }
            return AvailableModelsResponse(ok: true, baseURL: normalized, models: sortModels(models))
        } catch let urlError as URLError where isConnectionFailure(urlError) {
            return AvailableModelsResponse(
                ok: false,
                baseURL: normalized,
                models: [],
                error: connectionErrorMessage(baseURL: normalized, error: urlError)
            )
        } catch {
            return AvailableModelsResponse(ok: false, baseURL: normalized, models: [], error: error.localizedDescription)
        }
    }

    static func parseLMStudioV1Models(_ json: [String: Any]) -> [AvailableModel]? {
        guard let list = json["models"] as? [[String: Any]] else { return nil }
        var result: [AvailableModel] = []
        for item in list {
            let type = (item["type"] as? String)?.lowercased() ?? ""
            if type == "embedding" || type == "embeddings" { continue }
            guard let key = (item["key"] as? String)?.nonEmpty else { continue }
            let displayName = (item["display_name"] as? String)?.nonEmpty
            let caps = item["capabilities"] as? [String: Any]
            let vision = caps?["vision"] as? Bool
            let toolUse = caps?["trained_for_tool_use"] as? Bool
            let loadedInstances = item["loaded_instances"] as? [[String: Any]]
            let loaded = loadedInstances.map { !$0.isEmpty } ?? (item["loaded_instances"] as? [Any]).map { !$0.isEmpty }
            let instanceCtx = loadedInstances?
                .compactMap { ($0["config"] as? [String: Any])?["context_length"] }
                .compactMap { GeminiAPIClient.intArg($0) }
                .first
            let contextLength = instanceCtx
                ?? GeminiAPIClient.intArg(item["max_context_length"])
                ?? GeminiAPIClient.intArg(item["context_length"])
            result.append(AvailableModel(
                id: key,
                displayName: displayName,
                supportsVision: vision,
                supportsToolUse: toolUse,
                isLoaded: loaded,
                contextLength: contextLength
            ))
        }
        return result
    }

    static func parseLMStudioV0Models(_ json: [String: Any]) -> [AvailableModel]? {
        guard let list = json["data"] as? [[String: Any]] else { return nil }
        var result: [AvailableModel] = []
        for item in list {
            let type = (item["type"] as? String)?.lowercased() ?? ""
            if type == "embedding" || type == "embeddings" { continue }
            guard let id = (item["id"] as? String)?.nonEmpty else { continue }
            let vision: Bool? = type.isEmpty ? nil : (type == "vlm")
            let caps = item["capabilities"] as? [String]
            let toolUse = caps.map { $0.contains("tool_use") }
            let state = (item["state"] as? String)?.lowercased()
            let loaded = state.map { $0 == "loaded" }
            let contextLength = GeminiAPIClient.intArg(item["loaded_context_length"])
                ?? GeminiAPIClient.intArg(item["max_context_length"])
            result.append(AvailableModel(
                id: id,
                displayName: nil,
                supportsVision: vision,
                supportsToolUse: toolUse,
                isLoaded: loaded,
                contextLength: contextLength
            ))
        }
        return result
    }

    static func parseOpenAIModels(_ json: [String: Any]) -> [AvailableModel]? {
        guard let list = json["data"] as? [[String: Any]] else { return nil }
        var result: [AvailableModel] = []
        for item in list {
            guard let id = (item["id"] as? String)?.nonEmpty else { continue }
            if id.lowercased().hasPrefix("text-embedding-") { continue }
            result.append(AvailableModel(id: id))
        }
        return result
    }

    // MARK: - Tool Schema Conversion

    static let openAITools: [[String: Any]] = GeminiAPIClient.toolDeclarations.map { decl in
        var fn: [String: Any] = [:]
        if let name = decl["name"] { fn["name"] = name }
        if let desc = decl["description"] { fn["description"] = desc }
        if let params = decl["parameters"] as? [String: Any] {
            fn["parameters"] = lowercaseSchemaTypes(in: params)
        } else {
            fn["parameters"] = ["type": "object", "properties": [String: Any]()]
        }
        return [
            "type": "function",
            "function": fn
        ]
    }

    static func lowercaseSchemaTypes(in schema: [String: Any]) -> [String: Any] {
        var copy = schema
        if let typeStr = copy["type"] as? String {
            copy["type"] = typeStr.lowercased()
        }
        if let props = copy["properties"] as? [String: Any] {
            var newProps: [String: Any] = [:]
            for (k, v) in props {
                if let dict = v as? [String: Any] {
                    newProps[k] = lowercaseSchemaTypes(in: dict)
                } else {
                    newProps[k] = v
                }
            }
            copy["properties"] = newProps
        }
        if let items = copy["items"] as? [String: Any] {
            copy["items"] = lowercaseSchemaTypes(in: items)
        }
        return copy
    }

    // MARK: - Helpers

    static func stripThinkTags(from text: String) -> (thoughts: [String], visible: String) {
        guard text.contains("<think>") else {
            return ([], text)
        }
        var thoughts: [String] = []
        var visible = ""
        var remaining = text[...]

        while let openRange = remaining.range(of: "<think>") {
            visible += remaining[..<openRange.lowerBound]
            let afterOpen = remaining[openRange.upperBound...]
            if let closeRange = afterOpen.range(of: "</think>") {
                let thought = String(afterOpen[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !thought.isEmpty { thoughts.append(thought) }
                remaining = afterOpen[closeRange.upperBound...]
            } else {
                // Unclosed <think> (e.g. truncated at max_tokens)
                let thought = String(afterOpen).trimmingCharacters(in: .whitespacesAndNewlines)
                if !thought.isEmpty { thoughts.append(thought) }
                remaining = remaining[remaining.endIndex...]
                break
            }
        }
        visible += remaining
        return (thoughts, visible)
    }

    static func extractInlineToolCalls(from text: String) -> (calls: [AgentToolCall], remainingText: String) {
        var calls: [AgentToolCall] = []
        var remainingText = ""
        var cursor = text[...]
        var index = 0

        while let openRange = cursor.range(of: "<tool_call>") {
            let afterOpen = cursor[openRange.upperBound...]
            guard let closeRange = afterOpen.range(of: "</tool_call>") else {
                break
            }
            let rawPayload = String(afterOpen[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = rawPayload.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                let (args, _, parseError) = parseArguments(obj["arguments"] ?? obj["args"])
                let callId = "call_inline_\(UUID().uuidString.prefix(8))_\(index)"
                calls.append(AgentToolCall(id: callId, name: name, args: args, parseError: parseError))
                remainingText += cursor[..<openRange.lowerBound]
                index += 1
            } else {
                remainingText += cursor[..<closeRange.upperBound]
            }
            cursor = afterOpen[closeRange.upperBound...]
        }
        remainingText += cursor
        return (calls, remainingText)
    }

    private static func parseArguments(_ raw: Any?) -> (args: [String: Any], rawString: String, error: String?) {
        guard let raw else {
            return ([:], "{}", nil)
        }
        if let dict = raw as? [String: Any] {
            return (dict, jsonString(from: dict), nil)
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return ([:], "{}", nil)
            }
            if let data = trimmed.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return (dict, trimmed, nil)
            }
            return ([:], "{}", "Invalid JSON tool arguments: \(String(trimmed.prefix(200)))")
        }
        return ([:], "{}", nil)
    }

    private static func extractTextContent(from value: Any?) -> String {
        if let s = value as? String { return s }
        if let parts = value as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    private static func jsonString(from dict: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static func extractErrorMessage(from json: [String: Any]) -> String? {
        if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
            return msg
        }
        if let err = json["error"] as? String, !err.isEmpty {
            return err
        }
        return nil
    }

    private static func fetchJSON(url: URL, apiKey: String, session: URLSession) async throws -> [String: Any]? {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = discoveryTimeout
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let msg = extractErrorMessage(from: json) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "LMStudioAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func originString(from comps: URLComponents) -> String? {
        guard let scheme = comps.scheme, let host = comps.host else { return nil }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = comps.port {
            return "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    private static func sortModels(_ models: [AvailableModel]) -> [AvailableModel] {
        models.sorted { a, b in
            let aLoaded = a.isLoaded == true ? 0 : 1
            let bLoaded = b.isLoaded == true ? 0 : 1
            if aLoaded != bLoaded { return aLoaded < bLoaded }
            let aVision = a.supportsVision == true ? 0 : (a.supportsVision == nil ? 1 : 2)
            let bVision = b.supportsVision == true ? 0 : (b.supportsVision == nil ? 1 : 2)
            if aVision != bVision { return aVision < bVision }
            return (a.displayName ?? a.id).localizedCaseInsensitiveCompare(b.displayName ?? b.id) == .orderedAscending
        }
    }

    private static func isConnectionFailure(_ error: URLError) -> Bool {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet, .timedOut:
            return true
        default:
            return false
        }
    }

    private static func connectionErrorMessage(baseURL: String, error: URLError) -> String {
        if error.code == .timedOut {
            return "LM Studio request timed out at \(baseURL). Ensure the server is running and the model fits in memory."
        }
        return "Could not connect to LM Studio at \(baseURL). Start the LM Studio local server (e.g. `lms server start`) and try again."
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
