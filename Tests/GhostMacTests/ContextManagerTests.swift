import Foundation
import Testing
import GhostMacShared
@testable import GhostMacAgent

@Suite("Context Management & Multi-Chat Models")
struct ContextManagerTests {
    @Test func legacyTaskRecordAndStatusDecodeCleanly() throws {
        let legacyTaskJSON = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "title": "Open Safari",
          "createdAt": "2026-01-01T00:00:00Z",
          "updatedAt": "2026-01-01T00:01:00Z",
          "state": "idle",
          "model": "gemini-4-neon",
          "messages": [
            {"id": "00000000-0000-0000-0000-000000000002", "role": "user", "text": "Open Safari", "timestamp": "2026-01-01T00:00:00Z"}
          ],
          "logs": []
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(GhostMacTaskRecord.self, from: legacyTaskJSON)
        #expect(record.contextSummary == nil)
        #expect(record.summarizedMessageCount == nil)
        #expect(record.isSummaryOnly == nil)
        #expect(record.effectiveMessageCount == 1)

        let summary = record.summaryCopy()
        #expect(summary.isSummaryOnly == true)
        #expect(summary.messages.isEmpty)
        #expect(summary.effectiveMessageCount == 1)

        let legacyStatusJSON = """
        {
          "state": "idle",
          "model": "gemini-4-neon",
          "stepCount": 0,
          "maxSteps": 100,
          "logs": [],
          "tasks": [],
          "schedules": []
        }
        """.data(using: .utf8)!
        let status = try decoder.decode(AgentStatusResponse.self, from: legacyStatusJSON)
        #expect(status.selectedTask == nil)
        #expect(status.promptTokens == nil)
        #expect(status.contextLimit == nil)
    }

    @Test func tokenEstimationUsesFixedCostPerImage() {
        let hugeBase64 = String(repeating: "A", count: 200_000)
        let geminiHistory: [[String: Any]] = [
            ["role": "user", "parts": [
                ["text": "Look at this screen"],
                ["inlineData": ["mimeType": "image/jpeg", "data": hugeBase64]]
            ]]
        ]
        let geminiEst = ContextManager.estimateTokens(in: geminiHistory, provider: .gemini)
        #expect(geminiEst < 5_000)
        #expect(geminiEst >= ContextManager.estimatedBaseOverheadTokens + ContextManager.estimatedTokensPerImage)

        let lmHistory: [[String: Any]] = [
            LMStudioAPIClient.makeUserMessage(text: "Look", jpeg: Data(repeating: 0xAB, count: 100_000))
        ]
        let lmEst = ContextManager.estimateTokens(in: lmHistory, provider: .lmStudio)
        #expect(lmEst < 5_000)
        #expect(lmEst >= ContextManager.estimatedBaseOverheadTokens + ContextManager.estimatedTokensPerImage)
    }

    @Test func batchedScreenshotPruningWaitsForHighWater() {
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        var history: [[String: Any]] = []
        for i in 1...4 {
            history.append(LMStudioAPIClient.makeUserMessage(text: "Step \(i)", jpeg: jpeg))
        }
        // At highWater (4), nothing should be pruned yet (preserves KV cache).
        let prunedAtFour = ContextManager.pruneScreenshotsBatched(in: &history, provider: .lmStudio, highWater: 4, keepAfterPrune: 2)
        #expect(!prunedAtFour)
        #expect(history.filter { ($0["content"] as? [[String: Any]]) != nil }.count == 4)

        // Adding a 5th image crosses highWater and drops down to keepAfterPrune (2).
        history.append(LMStudioAPIClient.makeUserMessage(text: "Step 5", jpeg: jpeg))
        let prunedAtFive = ContextManager.pruneScreenshotsBatched(in: &history, provider: .lmStudio, highWater: 4, keepAfterPrune: 2)
        #expect(prunedAtFive)
        #expect(history.filter { ($0["content"] as? [[String: Any]]) != nil }.count == 2)
        #expect((history[0]["content"] as? String)?.contains("[previous screenshot omitted]") == true)
        #expect(history[3]["content"] as? [[String: Any]] != nil)
        #expect(history[4]["content"] as? [[String: Any]] != nil)
    }

    @Test func ageOutOldToolOutputsAndStaleReasoning() {
        let longOutput = String(repeating: "x", count: 2_000)
        var lmHistory: [[String: Any]] = [
            ["role": "assistant", "content": "", "reasoning_content": "old reasoning"],
            ["role": "tool", "tool_call_id": "c1", "name": "run_shell", "content": longOutput],
            ["role": "assistant", "content": "", "reasoning_content": "recent reasoning"],
            ["role": "tool", "tool_call_id": "c2", "name": "run_shell", "content": longOutput]
        ]
        ContextManager.ageOutOldToolOutputs(in: &lmHistory, provider: .lmStudio, keepRecentEntries: 2, maxOutputChars: 200)
        #expect(lmHistory[0]["reasoning_content"] == nil)
        let oldToolText = lmHistory[1]["content"] as? String ?? ""
        #expect(oldToolText.count < 300)
        #expect(oldToolText.contains("omitted"))
        #expect(lmHistory[2]["reasoning_content"] as? String == "recent reasoning")
        #expect((lmHistory[3]["content"] as? String)?.count == 2_000)

        var geminiHistory: [[String: Any]] = [
            ["role": "model", "parts": [
                ["thought": true, "text": "unsigned old thought"],
                ["thought": true, "text": "signed old thought", "thoughtSignature": "sig123"],
                ["text": "visible"]
            ]],
            ["role": "user", "parts": [
                ["functionResponse": ["name": "run_shell", "response": ["output": longOutput]]]
            ]],
            ["role": "model", "parts": [["text": "recent"]]]
        ]
        ContextManager.ageOutOldToolOutputs(in: &geminiHistory, provider: .gemini, keepRecentEntries: 1, maxOutputChars: 200)
        let modelParts = geminiHistory[0]["parts"] as? [[String: Any]] ?? []
        #expect(modelParts.count == 2)
        #expect(modelParts.contains(where: { ($0["thoughtSignature"] as? String) == "sig123" }))
        let frParts = geminiHistory[1]["parts"] as? [[String: Any]] ?? []
        let resp = (frParts.first?["functionResponse"] as? [String: Any])?["response"] as? [String: Any]
        #expect((resp?["output"] as? String ?? "").count < 300)
    }

    @Test func collapseCompletedTurnPreservesEarlierHistory() {
        let history: [[String: Any]] = [
            ["role": "user", "content": "Earlier question"],
            ["role": "assistant", "content": "Earlier answer"],
            ["role": "user", "content": "Check disk space"],
            ["role": "assistant", "content": "", "reasoning_content": "run df", "tool_calls": [["id": "1", "type": "function", "function": ["name": "run_shell", "arguments": "{}"]]]],
            ["role": "tool", "tool_call_id": "1", "name": "run_shell", "content": "100G free"],
            ["role": "assistant", "content": "You have 100G free."]
        ]
        let collapsed = ContextManager.collapseCompletedTurn(
            history: history,
            turnStartIndex: 2,
            userPrompt: "Check disk space",
            assistantSummary: "You have 100G free.",
            actionRecap: ["run_shell(df -h)"],
            provider: .lmStudio
        )
        #expect(collapsed.count == 4)
        #expect(collapsed[0]["content"] as? String == "Earlier question")
        #expect(collapsed[1]["content"] as? String == "Earlier answer")
        #expect(collapsed[2]["content"] as? String == "Check disk space")
        let reply = collapsed[3]["content"] as? String ?? ""
        #expect(reply.contains("100G free"))
        #expect(reply.contains("run_shell(df -h)"))
    }

    @Test func applyCompactionEliminatesOrphanedToolResponses() {
        // Gemini: leading functionResponse gets converted to text while keeping inlineData screenshot.
        let geminiTail: [[String: Any]] = [
            ["role": "user", "parts": [
                ["functionResponse": ["name": "click_at", "response": ["ok": true]]],
                ["inlineData": ["mimeType": "image/jpeg", "data": "AAAA"]]
            ]],
            ["role": "model", "parts": [["text": "Continuing"]]]
        ]
        let geminiCompacted = ContextManager.applyCompaction(summary: "Goal: test.", keptTail: geminiTail, provider: .gemini)
        #expect(geminiCompacted.count == 4)
        #expect(geminiCompacted[0]["role"] as? String == "user")
        #expect(geminiCompacted[1]["role"] as? String == "model")
        #expect(geminiCompacted[2]["role"] as? String == "user")
        let parts = geminiCompacted[2]["parts"] as? [[String: Any]] ?? []
        #expect(!parts.contains(where: { $0["functionResponse"] != nil }))
        #expect(parts.contains(where: { $0["inlineData"] != nil }))

        // LM Studio: leading orphaned tool messages are converted into a user recap.
        let lmTail: [[String: Any]] = [
            ["role": "tool", "tool_call_id": "c1", "name": "run_shell", "content": "done"],
            ["role": "user", "content": "Next screenshot"]
        ]
        let lmCompacted = ContextManager.applyCompaction(summary: "Goal: test.", keptTail: lmTail, provider: .lmStudio)
        #expect(lmCompacted[2]["role"] as? String == "user")
        #expect((lmCompacted[2]["content"] as? String)?.contains("run_shell") == true)
        #expect(!lmCompacted.contains(where: { ($0["role"] as? String) == "tool" }))
    }

    @Test func rebuildHistoryFromRecordUsesSummaryAndOffset() {
        let record = GhostMacTaskRecord(
            title: "Test",
            messages: [
                TaskMessage(role: "user", text: "Turn 1"),
                TaskMessage(role: "assistant", text: "Reply 1"),
                TaskMessage(role: "user", text: "Turn 2"),
                TaskMessage(role: "assistant", text: "Reply 2"),
                TaskMessage(role: "user", text: "New follow-up")
            ],
            contextSummary: "User asked Turn 1; agent replied Reply 1.",
            summarizedMessageCount: 2
        )
        let rebuilt = ContextManager.rebuildHistoryFromRecord(record, provider: .lmStudio, excludingLastUserMessage: true)
        // [summary user, summary ack, Turn 2, Reply 2]
        #expect(rebuilt.count == 4)
        #expect((rebuilt[0]["content"] as? String)?.contains("Turn 1") == true)
        #expect(rebuilt[2]["content"] as? String == "Turn 2")
        #expect(rebuilt[3]["content"] as? String == "Reply 2")
    }

    @Test func parseUsageAndContextLengthFromLMStudio() throws {
        let json: [String: Any] = [
            "usage": ["prompt_tokens": 12_345, "completion_tokens": 42],
            "choices": [[
                "finish_reason": "stop",
                "message": ["role": "assistant", "content": "Done."]
            ]]
        ]
        let turn = try LMStudioAPIClient.parseChatCompletion(json, model: "qwen4-35b-a3b")
        #expect(turn.promptTokens == 12_345)

        let v1JSON: [String: Any] = [
            "models": [[
                "type": "llm",
                "key": "qwen4-35b-a3b",
                "loaded_instances": [["id": "inst", "config": ["context_length": 32_768]]]
            ]]
        ]
        let models = LMStudioAPIClient.parseLMStudioV1Models(v1JSON)
        #expect(models?.first?.contextLength == 32_768)
    }

    @Test func contextLengthErrorDetection() {
        let e1 = NSError(domain: "LMStudioAPI", code: 400, userInfo: [NSLocalizedDescriptionKey: "Cannot truncate prompt with n_keep because context_length_exceeded"])
        let e2 = NSError(domain: "GeminiAPI", code: 400, userInfo: [NSLocalizedDescriptionKey: "The input token count exceeds the maximum number of tokens allowed."])
        let e3 = NSError(domain: "GeminiAPI", code: 429, userInfo: [NSLocalizedDescriptionKey: "Rate limit exceeded"])
        #expect(ContextManager.isContextLengthError(e1))
        #expect(ContextManager.isContextLengthError(e2))
        #expect(!ContextManager.isContextLengthError(e3))
    }

    @Test func tokenCountFormatting() {
        #expect(ContextManager.formatTokenCount(850) == "850")
        #expect(ContextManager.formatTokenCount(1_500) == "1.5k")
        #expect(ContextManager.formatTokenCount(14_200) == "14k")
        #expect(ContextManager.formatTokenCount(128_000) == "128k")
    }

    @Test func formattedTranscriptIncludesMessagesAndOptionalSteps() {
        let record = GhostMacTaskRecord(
            title: "Test",
            messages: [
                TaskMessage(role: "user", text: "Hello"),
                TaskMessage(role: "assistant", text: "Hi there")
            ],
            logs: [
                AgentLogEntry(kind: .action, title: "open_app", detail: "name=Safari")
            ]
        )
        let plain = record.formattedTranscript(includeSteps: false)
        #expect(plain == "You:\nHello\n\nAssistant:\nHi there")

        let withSteps = record.formattedTranscript(includeSteps: true)
        #expect(withSteps.contains("You:\nHello"))
        #expect(withSteps.contains("--- Steps ---"))
        #expect(withSteps.contains("[action] open_app: name=Safari"))

        let logsOnly = GhostMacTaskRecord(
            title: "Running",
            messages: [],
            logs: [AgentLogEntry(kind: .info, title: "Starting")]
        )
        #expect(logsOnly.formattedTranscript(includeSteps: false) == "[info] Starting")
    }
}
