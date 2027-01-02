import Foundation

/// Pure, provider-aware helpers for keeping agent conversation histories bounded,
/// KV-cache friendly, and structurally valid across Gemini and OpenAI-compatible (LM Studio) APIs.
public enum ContextManager {
    /// Practical compaction budget for Gemini so threads stay fast and economical
    /// well before hitting the 1M+ raw model limit.
    public static let defaultGeminiContextBudget = 128_000

    /// Trigger automatic compaction once prompt usage reaches this share of the budget.
    public static let compactionTriggerRatio = 0.72

    /// Approximate token cost assumed for an attached JPEG screenshot when estimating locally.
    public static let estimatedTokensPerImage = 1_200

    /// Approximate baseline overhead for system prompt and tool declarations.
    public static let estimatedBaseOverheadTokens = 1_200

    public static let summaryHeader = "[Conversation summary of earlier turns]"

    public static func contextLimit(
        provider: ModelProvider,
        detectedLimit: Int? = nil,
        defaultLMStudioLimit: Int = 16_384
    ) -> Int {
        switch provider {
        case .gemini:
            return defaultGeminiContextBudget
        case .lmStudio:
            if let detectedLimit, detectedLimit > 0 {
                return detectedLimit
            }
            return max(4_096, defaultLMStudioLimit)
        }
    }

    public static func shouldCompact(promptTokens: Int, limit: Int, historyCount: Int) -> Bool {
        guard limit > 0, historyCount >= 4 else { return false }
        return Double(promptTokens) >= Double(limit) * compactionTriggerRatio
    }

    public static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 10_000 {
            return "\(count / 1_000)k"
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(max(0, count))"
    }

    public static func estimateTokens(for record: GhostMacTaskRecord) -> Int {
        var chars = (record.contextSummary ?? "").count
        let start = max(0, min(record.summarizedMessageCount ?? 0, record.messages.count))
        for msg in record.messages[start...] {
            chars += msg.text.count + 16
        }
        return estimatedBaseOverheadTokens + (chars / 4)
    }

    // MARK: - Token Estimation

    public static func estimateTokens(in entries: [[String: Any]], provider: ModelProvider) -> Int {
        var chars = 0
        var images = 0

        for entry in entries {
            switch provider {
            case .gemini:
                if let parts = entry["parts"] as? [[String: Any]] {
                    for part in parts {
                        if let text = part["text"] as? String {
                            chars += text.count
                        } else if part["inlineData"] != nil {
                            images += 1
                        } else if let fc = part["functionCall"] {
                            chars += jsonCharCount(fc)
                        } else if let fr = part["functionResponse"] {
                            chars += jsonCharCount(fr)
                        }
                    }
                }
            case .lmStudio:
                if let text = entry["content"] as? String {
                    chars += text.count
                } else if let parts = entry["content"] as? [[String: Any]] {
                    for part in parts {
                        if (part["type"] as? String) == "image_url" {
                            images += 1
                        } else if let text = part["text"] as? String {
                            chars += text.count
                        }
                    }
                }
                if let reasoning = entry["reasoning_content"] as? String {
                    chars += reasoning.count
                }
                if let toolCalls = entry["tool_calls"] {
                    chars += jsonCharCount(toolCalls)
                }
            }
        }

        return estimatedBaseOverheadTokens + (chars / 4) + (images * estimatedTokensPerImage)
    }

    private static func jsonCharCount(_ value: Any) -> Int {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else {
            return "\(value)".count
        }
        return data.count
    }

    // MARK: - Batched Screenshot Pruning (KV-cache friendly)

    /// Only prunes screenshots once `highWater` is exceeded, dropping down to `keepAfterPrune`.
    /// Pruning in batches instead of on every step preserves the KV-cache prefix across consecutive turns.
    @discardableResult
    public static func pruneScreenshotsBatched(
        in history: inout [[String: Any]],
        provider: ModelProvider,
        highWater: Int,
        keepAfterPrune: Int
    ) -> Bool {
        let indices = imageEntryIndices(in: history, provider: provider)
        guard indices.count > max(1, highWater) else { return false }
        let keep = max(0, min(keepAfterPrune, highWater))
        stripImages(at: Array(indices.dropLast(keep)), in: &history, provider: provider)
        return true
    }

    public static func pruneScreenshots(
        in history: inout [[String: Any]],
        provider: ModelProvider,
        keepLast: Int
    ) {
        let indices = imageEntryIndices(in: history, provider: provider)
        guard indices.count > keepLast else { return }
        stripImages(at: Array(indices.dropLast(max(0, keepLast))), in: &history, provider: provider)
    }

    private static func imageEntryIndices(in history: [[String: Any]], provider: ModelProvider) -> [Int] {
        var result: [Int] = []
        for idx in history.indices {
            switch provider {
            case .gemini:
                if let parts = history[idx]["parts"] as? [[String: Any]],
                   parts.contains(where: { $0["inlineData"] != nil }) {
                    result.append(idx)
                }
            case .lmStudio:
                if let parts = history[idx]["content"] as? [[String: Any]],
                   parts.contains(where: { ($0["type"] as? String) == "image_url" }) {
                    result.append(idx)
                }
            }
        }
        return result
    }

    private static func stripImages(at indices: [Int], in history: inout [[String: Any]], provider: ModelProvider) {
        for idx in indices {
            switch provider {
            case .gemini:
                guard var parts = history[idx]["parts"] as? [[String: Any]] else { continue }
                parts.removeAll(where: { $0["inlineData"] != nil })
                if parts.isEmpty {
                    parts = [["text": "[previous screenshot omitted]"]]
                }
                history[idx]["parts"] = parts
            case .lmStudio:
                guard var parts = history[idx]["content"] as? [[String: Any]] else { continue }
                parts.removeAll(where: { ($0["type"] as? String) == "image_url" })
                let texts = parts.compactMap { $0["text"] as? String }
                if texts.isEmpty {
                    history[idx]["content"] = "[previous screenshot omitted]"
                } else {
                    history[idx]["content"] = texts.joined(separator: "\n") + "\n[previous screenshot omitted]"
                }
            }
        }
    }

    // MARK: - Aging Out Old Tool Outputs & Stale Reasoning

    /// Truncates bulky tool results and removes stale reasoning from older entries
    /// while leaving the most recent `keepRecentEntries` entries intact.
    public static func ageOutOldToolOutputs(
        in history: inout [[String: Any]],
        provider: ModelProvider,
        keepRecentEntries: Int = 10,
        maxOutputChars: Int = 500
    ) {
        let cutoff = history.count - max(0, keepRecentEntries)
        guard cutoff > 0 else { return }

        for idx in 0..<cutoff {
            switch provider {
            case .lmStudio:
                let role = history[idx]["role"] as? String
                if role == "assistant" {
                    history[idx].removeValue(forKey: "reasoning_content")
                } else if role == "tool", let content = history[idx]["content"] as? String, content.count > maxOutputChars {
                    history[idx]["content"] = String(content.prefix(maxOutputChars)) + "\n… [earlier tool output omitted]"
                }

            case .gemini:
                guard var parts = history[idx]["parts"] as? [[String: Any]] else { continue }
                let role = history[idx]["role"] as? String
                var changed = false

                if role == "model" {
                    let filtered = parts.filter { part in
                        let isThought = (part["thought"] as? Bool) == true
                        let hasSignature = part["thoughtSignature"] != nil
                        return !(isThought && !hasSignature)
                    }
                    if filtered.count != parts.count {
                        parts = filtered.isEmpty ? [["text": "[earlier thought omitted]"]] : filtered
                        changed = true
                    }
                } else if role == "user" {
                    for pIdx in parts.indices {
                        if var fr = parts[pIdx]["functionResponse"] as? [String: Any],
                           var response = fr["response"] as? [String: Any] {
                            var respChanged = false
                            for (key, value) in response {
                                if let str = value as? String, str.count > maxOutputChars {
                                    response[key] = String(str.prefix(maxOutputChars)) + "\n… [earlier tool output omitted]"
                                    respChanged = true
                                }
                            }
                            if respChanged {
                                fr["response"] = response
                                parts[pIdx]["functionResponse"] = fr
                                changed = true
                            }
                        }
                    }
                }

                if changed {
                    history[idx]["parts"] = parts
                }
            }
        }
    }

    // MARK: - Collapsing a Completed Turn

    /// Replaces the raw multi-step trace of a finished user turn (`turnStartIndex...`)
    /// with just the user's prompt and the assistant's final summary (plus an optional compact action recap).
    public static func collapseCompletedTurn(
        history: [[String: Any]],
        turnStartIndex: Int,
        userPrompt: String,
        assistantSummary: String,
        actionRecap: [String] = [],
        provider: ModelProvider
    ) -> [[String: Any]] {
        let safeStart = max(0, min(turnStartIndex, history.count))
        var result = Array(history.prefix(safeStart))

        let recap = formatActionRecap(actionRecap)
        let assistantText = recap.isEmpty ? assistantSummary : "\(assistantSummary)\n\n[Actions taken: \(recap)]"

        switch provider {
        case .gemini:
            result.append(["role": "user", "parts": [["text": userPrompt]]])
            result.append(["role": "model", "parts": [["text": assistantText]]])
        case .lmStudio:
            result.append(["role": "user", "content": userPrompt])
            result.append(["role": "assistant", "content": assistantText])
        }
        return result
    }

    private static func formatActionRecap(_ actions: [String]) -> String {
        guard !actions.isEmpty else { return "" }
        let limited = actions.prefix(12)
        var text = limited.joined(separator: ", ")
        if actions.count > 12 {
            text += ", +\(actions.count - 12) more"
        }
        if text.count > 300 {
            text = String(text.prefix(297)) + "…"
        }
        return text
    }

    // MARK: - Compaction / Summarization

    /// Chooses an index `split` such that `history[0..<split]` can be summarized and
    /// `history[split...]` kept verbatim (or with safe leading-entry adaptation).
    public static func findSafeSplitIndex(
        in history: [[String: Any]],
        provider: ModelProvider,
        keepRecentEntries: Int = 6
    ) -> Int? {
        guard history.count >= 4 else { return nil }
        let target = max(2, history.count - max(2, keepRecentEntries))

        // Prefer splitting right before a clean user entry (no orphaned tool/functionResponse).
        for idx in stride(from: target, through: 2, by: -1) {
            if isCleanUserBoundary(history[idx], provider: provider) {
                return idx
            }
        }
        // Fallback: split right before any user entry (applyCompaction converts orphaned leading tool responses).
        for idx in stride(from: target, through: 2, by: -1) {
            if (history[idx]["role"] as? String) == "user" {
                return idx
            }
        }
        // Last resort (e.g. long alternating sequence without a clean boundary): split at target.
        return min(target, history.count - 1)
    }

    private static func isCleanUserBoundary(_ entry: [String: Any], provider: ModelProvider) -> Bool {
        guard (entry["role"] as? String) == "user" else { return false }
        switch provider {
        case .lmStudio:
            return true
        case .gemini:
            if let parts = entry["parts"] as? [[String: Any]] {
                return !parts.contains(where: { $0["functionResponse"] != nil })
            }
            return true
        }
    }

    public static func renderTranscriptForSummary(
        _ entries: [[String: Any]],
        provider: ModelProvider,
        maxChars: Int = 20_000
    ) -> String {
        var lines: [String] = []
        for entry in entries {
            let role = (entry["role"] as? String) ?? "unknown"
            switch provider {
            case .gemini:
                guard let parts = entry["parts"] as? [[String: Any]] else { continue }
                for part in parts {
                    if (part["thought"] as? Bool) == true { continue }
                    if let text = part["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let label = role == "model" ? "Assistant" : "User"
                        lines.append("\(label): \(truncate(text, limit: 1_200))")
                    } else if let fc = part["functionCall"] as? [String: Any], let name = fc["name"] as? String {
                        let args = (fc["args"] as? [String: Any]).map(formatShortArgs) ?? ""
                        lines.append("Tool call: \(name)(\(args))")
                    } else if let fr = part["functionResponse"] as? [String: Any], let name = fr["name"] as? String {
                        let resp = fr["response"].map { truncate(compactJSON($0), limit: 600) } ?? ""
                        lines.append("Tool result (\(name)): \(resp)")
                    }
                }
            case .lmStudio:
                if role == "user" {
                    let text = extractOpenAIText(entry["content"])
                    if !text.isEmpty {
                        lines.append("User: \(truncate(text, limit: 1_200))")
                    }
                } else if role == "assistant" {
                    let text = extractOpenAIText(entry["content"])
                    if !text.isEmpty {
                        lines.append("Assistant: \(truncate(text, limit: 1_200))")
                    }
                    if let calls = entry["tool_calls"] as? [[String: Any]] {
                        for call in calls {
                            if let fn = call["function"] as? [String: Any], let name = fn["name"] as? String {
                                let args = (fn["arguments"] as? String).map { truncate($0, limit: 200) } ?? ""
                                lines.append("Tool call: \(name)(\(args))")
                            }
                        }
                    }
                } else if role == "tool" {
                    let name = (entry["name"] as? String) ?? "tool"
                    let text = extractOpenAIText(entry["content"])
                    lines.append("Tool result (\(name)): \(truncate(text, limit: 600))")
                }
            }
        }

        let joined = lines.joined(separator: "\n")
        if joined.count <= maxChars { return joined }
        // Keep the first ~30% (original goal) and last ~70% (most recent progress).
        let headLen = maxChars * 3 / 10
        let tailLen = maxChars - headLen - 40
        return String(joined.prefix(headLen)) + "\n… [middle of transcript omitted] …\n" + String(joined.suffix(max(0, tailLen)))
    }

    public static func renderMessagesForSummary(_ messages: [TaskMessage], maxChars: Int = 20_000) -> String {
        let joined = messages.map { msg in
            let label = msg.role == "user" ? "User" : "Assistant"
            return "\(label): \(truncate(msg.text, limit: 1_500))"
        }.joined(separator: "\n")
        if joined.count <= maxChars { return joined }
        let headLen = maxChars * 3 / 10
        let tailLen = maxChars - headLen - 40
        return String(joined.prefix(headLen)) + "\n… [middle of conversation omitted] …\n" + String(joined.suffix(max(0, tailLen)))
    }

    public static func buildSummarizationPrompt(existingSummary: String?, transcript: String) -> String {
        var prompt = """
        Summarize the following conversation between a user and an autonomous computer-control agent into concise, factual notes so the agent can continue seamlessly without losing track.

        Include:
        1. The user's overall goal(s) and preferences.
        2. Actions already completed and their outcomes.
        3. Key discovered facts (file paths, URLs, identifiers, command outputs, errors, decisions).
        4. What remains to be done (if anything).

        Be concise (bullet points, under ~350 words). Do not invent details.
        """
        if let existing = existingSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            prompt += "\n\nExisting summary of even earlier context (merge and keep still-relevant facts):\n\(existing)"
        }
        prompt += "\n\nTranscript to summarize:\n\(transcript)"
        return prompt
    }

    /// Combines a newly produced summary with the kept tail of `history`, guaranteeing
    /// valid role alternation and no orphaned `functionResponse` or `tool` messages.
    public static func applyCompaction(
        summary: String,
        keptTail: [[String: Any]],
        provider: ModelProvider
    ) -> [[String: Any]] {
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryText = "\(summaryHeader)\n\(cleanSummary)"
        let ackText = "Understood. I have the summary of earlier context and will continue from here."

        var result: [[String: Any]]
        switch provider {
        case .gemini:
            result = [
                ["role": "user", "parts": [["text": summaryText]]],
                ["role": "model", "parts": [["text": ackText]]]
            ]
            var tail = keptTail
            if let first = tail.first {
                let firstRole = first["role"] as? String
                if firstRole == "model" {
                    result.append(["role": "user", "parts": [["text": "Continue from the state summarized above."]]])
                } else if firstRole == "user", let parts = first["parts"] as? [[String: Any]],
                          parts.contains(where: { $0["functionResponse"] != nil }) {
                    // Convert orphaned leading functionResponse parts to plain text while preserving any screenshot.
                    var convertedParts: [[String: Any]] = []
                    for part in parts {
                        if let fr = part["functionResponse"] as? [String: Any] {
                            let name = (fr["name"] as? String) ?? "tool"
                            let resp = fr["response"].map { truncate(compactJSON($0), limit: 600) } ?? ""
                            convertedParts.append(["text": "Recent tool result (\(name)): \(resp)"])
                        } else {
                            convertedParts.append(part)
                        }
                    }
                    tail[0] = ["role": "user", "parts": convertedParts.isEmpty ? [["text": "Continue."]] : convertedParts]
                }
            }
            for entry in tail {
                appendGeminiMergingSameRole(entry, to: &result)
            }

        case .lmStudio:
            result = [
                ["role": "user", "content": summaryText],
                ["role": "assistant", "content": ackText]
            ]
            var tail = keptTail
            var orphanedTools: [String] = []
            while let first = tail.first, (first["role"] as? String) == "tool" {
                let name = (first["name"] as? String) ?? "tool"
                let content = extractOpenAIText(first["content"])
                orphanedTools.append("\(name): \(truncate(content, limit: 500))")
                tail.removeFirst()
            }
            if !orphanedTools.isEmpty {
                result.append(["role": "user", "content": "Recent tool results:\n" + orphanedTools.joined(separator: "\n")])
            }
            result.append(contentsOf: tail)
        }

        return result
    }

    private static func appendGeminiMergingSameRole(_ entry: [String: Any], to list: inout [[String: Any]]) {
        guard let role = entry["role"] as? String,
              let newParts = entry["parts"] as? [[String: Any]],
              var last = list.last,
              (last["role"] as? String) == role,
              var lastParts = last["parts"] as? [[String: Any]] else {
            list.append(entry)
            return
        }
        lastParts.append(contentsOf: newParts)
        last["parts"] = lastParts
        list[list.count - 1] = last
    }

    // MARK: - Restart / Provider-Switch Reconstruction

    public static func rebuildHistoryFromRecord(
        _ record: GhostMacTaskRecord,
        provider: ModelProvider,
        excludingLastUserMessage: Bool
    ) -> [[String: Any]] {
        var result: [[String: Any]] = []

        if let summary = record.contextSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            let text = "\(summaryHeader)\n\(summary)"
            let ack = "Understood. I will continue using this earlier context."
            switch provider {
            case .gemini:
                result.append(["role": "user", "parts": [["text": text]]])
                result.append(["role": "model", "parts": [["text": ack]]])
            case .lmStudio:
                result.append(["role": "user", "content": text])
                result.append(["role": "assistant", "content": ack])
            }
        }

        let end = excludingLastUserMessage && record.messages.last?.role == "user"
            ? max(0, record.messages.count - 1)
            : record.messages.count
        let start = max(0, min(record.summarizedMessageCount ?? 0, end))

        for msg in record.messages[start..<end] {
            switch provider {
            case .gemini:
                let role = msg.role == "user" ? "user" : "model"
                appendGeminiMergingSameRole(["role": role, "parts": [["text": msg.text]]], to: &result)
            case .lmStudio:
                let role = msg.role == "user" ? "user" : "assistant"
                result.append(["role": role, "content": msg.text])
            }
        }

        return result
    }

    // MARK: - Error Classification

    public static func isContextLengthError(_ error: Error) -> Bool {
        let msg = error.localizedDescription.lowercased()
        let keywords = [
            "context length",
            "context_length_exceeded",
            "maximum context",
            "token count exceeds",
            "exceeds the maximum number of tokens",
            "too many tokens",
            "prompt is too long",
            "input is too long",
            "request payload size exceeds",
            "n_ctx"
        ]
        if keywords.contains(where: { msg.contains($0) }) {
            return true
        }
        let nsError = error as NSError
        if nsError.code == 413 { return true }
        return false
    }

    // MARK: - Private Formatting Helpers

    private static func truncate(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }

    private static func extractOpenAIText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let parts = content as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    private static func formatShortArgs(_ args: [String: Any]) -> String {
        let pairs = args.keys.sorted().map { key -> String in
            let val = truncate("\(args[key] ?? "")", limit: 60)
            return "\(key)=\(val)"
        }
        return truncate(pairs.joined(separator: ", "), limit: 200)
    }

    private static func compactJSON(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let str = String(data: data, encoding: .utf8) else {
            return "\(value)"
        }
        return str
    }
}
