import CoreGraphics
import Foundation
import Testing
import GhostMacShared
@testable import GhostMacAgent

@Suite("LM Studio & Provider Support")
struct LMStudioProviderTests {
    @Test func normalizeOpenAIBase() {
        #expect(GhostMacURL.normalizeOpenAIBase("") == "http://127.0.0.1:1234/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("   ") == "http://127.0.0.1:1234/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("localhost") == "http://localhost:1234/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("127.0.0.1:1234") == "http://127.0.0.1:1234/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("http://127.0.0.1:1234/") == "http://127.0.0.1:1234/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("http://127.0.0.1:1234/v1/") == "http://127.0.0.1:1234/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("http://127.0.0.1:1234/v1/chat/completions") == "http://127.0.0.1:1234/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("https://llm.example.com/custom/v1/") == "https://llm.example.com/custom/v1")
        #expect(GhostMacURL.normalizeOpenAIBase("localhost/v1") == "http://localhost:1234/v1")
    }

    @Test func legacyCodableBackwardCompatibility() throws {
        let legacyHealthJSON = """
        {
          "hostname": "Mac Studio",
          "state": "idle",
          "model": "gemini-4-neon",
          "hasApiKey": false,
          "screenRecordingGranted": true,
          "accessibilityGranted": true,
          "displayWidth": 1920,
          "displayHeight": 1080,
          "stepCount": 0
        }
        """.data(using: .utf8)!
        let health = try JSONDecoder().decode(AgentHealth.self, from: legacyHealthJSON)
        #expect(health.effectiveProvider == .gemini)
        #expect(health.needsApiKey)
        #expect(health.effectiveLMStudioBaseURL == GhostMacDefaults.defaultLMStudioBaseURL)

        let lmHealth = AgentHealth(
            hostname: "Mac Studio",
            state: .idle,
            model: "qwen4-35b-a3b",
            hasApiKey: false,
            screenRecordingGranted: true,
            accessibilityGranted: true,
            displayWidth: 1920,
            displayHeight: 1080,
            currentPrompt: nil,
            stepCount: 0,
            provider: .lmStudio,
            lmStudioBaseURL: "http://127.0.0.1:1234/v1"
        )
        #expect(lmHealth.effectiveProvider == .lmStudio)
        #expect(!lmHealth.needsApiKey)

        let legacyConfigJSON = #"{"apiKey":"k","model":"gemini-4-neon","autoApprove":true}"#.data(using: .utf8)!
        let cfg = try JSONDecoder().decode(AgentConfigFile.self, from: legacyConfigJSON)
        #expect(cfg.provider == nil)
        #expect(cfg.model == "gemini-4-neon")
        #expect(cfg.autoApprove == true)

        let legacyProfileJSON = """
        {"id":"00000000-0000-0000-0000-000000000001","name":"Work Mac","serverURL":"http://studio.local:7821","token":"t","model":"gemini-4-neon"}
        """.data(using: .utf8)!
        let profile = try JSONDecoder().decode(MacProfile.self, from: legacyProfileJSON)
        #expect(profile.provider == nil)
        #expect(profile.model == "gemini-4-neon")
    }

    @Test func openAIToolSchemaConversion() {
        let tools = LMStudioAPIClient.openAITools
        #expect(tools.count == GeminiAPIClient.toolDeclarations.count)

        let pressKey = tools.first {
            (($0["function"] as? [String: Any])?["name"] as? String) == "press_key"
        }
        #expect(pressKey != nil)
        let fn = pressKey?["function"] as? [String: Any]
        let params = fn?["parameters"] as? [String: Any]
        #expect(params?["type"] as? String == "object")
        let props = params?["properties"] as? [String: Any]
        let keys = props?["keys"] as? [String: Any]
        #expect(keys?["type"] as? String == "array")
        let items = keys?["items"] as? [String: Any]
        #expect(items?["type"] as? String == "string")
        #expect(params?["required"] as? [String] == ["keys"])
    }

    @Test func parseChatCompletionWithReasoningAndToolCall() throws {
        let json: [String: Any] = [
            "choices": [[
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "reasoning_content": "I should click the Safari icon.",
                    "content": "",
                    "tool_calls": [[
                        "id": "call_123",
                        "type": "function",
                        "function": [
                            "name": "click_at",
                            "arguments": #"{"x": 250, "y": 960, "button": "left"}"#
                        ]
                    ]]
                ]
            ]]
        ]

        let turn = try LMStudioAPIClient.parseChatCompletion(json, model: "qwen4-35b-a3b")
        #expect(turn.thoughts == ["I should click the Safari icon."])
        #expect(turn.textChunks.isEmpty)
        #expect(turn.toolCalls.count == 1)
        #expect(turn.toolCalls[0].id == "call_123")
        #expect(turn.toolCalls[0].name == "click_at")
        #expect(GeminiAPIClient.intArg(turn.toolCalls[0].args["x"]) == 250)
        #expect(GeminiAPIClient.intArg(turn.toolCalls[0].args["y"]) == 960)
        #expect(turn.toolCalls[0].parseError == nil)
        #expect(turn.rawAssistantMessage?["tool_calls"] != nil)
        #expect(turn.rawAssistantMessage?["reasoning_content"] as? String == "I should click the Safari icon.")
    }

    @Test func parseChatCompletionStripsThinkTagsAndHandlesInlineToolCall() throws {
        let json: [String: Any] = [
            "choices": [[
                "finish_reason": "stop",
                "message": [
                    "role": "assistant",
                    "content": "<think>Let me open Terminal.</think>\n<tool_call>{\"name\":\"open_app\",\"arguments\":{\"name\":\"Terminal\"}}</tool_call>"
                ]
            ]]
        ]

        let turn = try LMStudioAPIClient.parseChatCompletion(json, model: "qwen4-35b-a3b")
        #expect(turn.thoughts == ["Let me open Terminal."])
        #expect(turn.textChunks.isEmpty)
        #expect(turn.toolCalls.count == 1)
        #expect(turn.toolCalls[0].name == "open_app")
        #expect(turn.toolCalls[0].args["name"] as? String == "Terminal")
        let recordedCalls = turn.rawAssistantMessage?["tool_calls"] as? [[String: Any]]
        #expect(recordedCalls?.count == 1)
    }

    @Test func parseChatCompletionFlagsMalformedToolArguments() throws {
        let json: [String: Any] = [
            "choices": [[
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "tool_calls": [[
                        "id": "call_bad",
                        "type": "function",
                        "function": [
                            "name": "click_at",
                            "arguments": "{not valid json"
                        ]
                    ]]
                ]
            ]]
        ]

        let turn = try LMStudioAPIClient.parseChatCompletion(json, model: "qwen4-35b-a3b")
        #expect(turn.toolCalls.count == 1)
        #expect(turn.toolCalls[0].parseError != nil)
    }

    @Test func parseChatCompletionUnclosedThinkProducesNilAssistantMessage() throws {
        let json: [String: Any] = [
            "choices": [[
                "finish_reason": "length",
                "message": [
                    "role": "assistant",
                    "content": "<think>Still thinking about what to click..."
                ]
            ]]
        ]

        let turn = try LMStudioAPIClient.parseChatCompletion(json, model: "qwen4-35b-a3b")
        #expect(turn.thoughts == ["Still thinking about what to click..."])
        #expect(turn.textChunks.isEmpty)
        #expect(turn.toolCalls.isEmpty)
        #expect(turn.rawAssistantMessage == nil)
    }

    @Test func parseLMStudioModelListsFilterEmbeddings() {
        let v1JSON: [String: Any] = [
            "models": [
                [
                    "type": "llm",
                    "key": "qwen4-35b-a3b",
                    "display_name": "Qwen4 35B A3B",
                    "loaded_instances": [["id": "qwen4-35b-a3b"]],
                    "capabilities": ["vision": true, "trained_for_tool_use": true]
                ],
                [
                    "type": "embedding",
                    "key": "text-embedding-nomic-embed-text-v1.5",
                    "display_name": "Nomic Embed Text v1.5",
                    "loaded_instances": []
                ]
            ]
        ]
        let v1 = LMStudioAPIClient.parseLMStudioV1Models(v1JSON)
        #expect(v1?.count == 1)
        #expect(v1?.first?.id == "qwen4-35b-a3b")
        #expect(v1?.first?.displayName == "Qwen4 35B A3B")
        #expect(v1?.first?.supportsVision == true)
        #expect(v1?.first?.supportsToolUse == true)
        #expect(v1?.first?.isLoaded == true)

        let v0JSON: [String: Any] = [
            "data": [
                ["id": "gemma-4-26b-a4b-it-qat", "type": "vlm", "state": "not-loaded", "capabilities": ["tool_use"]],
                ["id": "text-embedding-nomic-embed-text-v1.5", "type": "embeddings", "state": "not-loaded"]
            ]
        ]
        let v0 = LMStudioAPIClient.parseLMStudioV0Models(v0JSON)
        #expect(v0?.count == 1)
        #expect(v0?.first?.supportsVision == true)
        #expect(v0?.first?.isLoaded == false)

        let openAIJSON: [String: Any] = [
            "data": [
                ["id": "qwen4-35b-a3b", "object": "model"],
                ["id": "text-embedding-nomic-embed-text-v1.5", "object": "model"]
            ]
        ]
        let openAI = LMStudioAPIClient.parseOpenAIModels(openAIJSON)
        #expect(openAI?.map(\.id) == ["qwen4-35b-a3b"])
    }

    @Test func launcherOnlyActsOnThisMac() {
        #expect(LMStudioLauncher.isThisMac("http://127.0.0.1:1234/v1"))
        #expect(LMStudioLauncher.isThisMac("localhost:1234"))
        #expect(!LMStudioLauncher.isThisMac("http://studio.local:1234/v1"))
        #expect(!LMStudioLauncher.isThisMac("https://studio.example.com/llm/v1"))
        #expect(GhostMacURL.normalizeOpenAIBase("https://studio.example.com/llm/v1/") == "https://studio.example.com/llm/v1")
        #expect(!LMStudioLauncher.isThisMac("http://127.0.0.1.example.com/v1"))
    }

    @Test func launcherContextFitsMemory() {
        #expect(LMStudioLauncher.contextLength(physicalMemory: 32 * 1_073_741_824) == 16_384)
        #expect(LMStudioLauncher.contextLength(physicalMemory: 64 * 1_073_741_824) == 32_768)
    }

    @Test func coordinateAcceptsNumbersInRange() throws {
        #expect(try GeminiAPIClient.coordinate(["x": 0], "x") == 0)
        #expect(try GeminiAPIClient.coordinate(["x": 749.5], "x") == 749.5)
        #expect(try GeminiAPIClient.coordinate(["x": "1000"], "x") == 1000)
    }

    @Test func coordinateRejectsUnreadableValues() {
        let badValues: [Any] = [[325, 635], "center", "", "inf", "nan", -1, 1001, NSNull()]
        for bad in badValues {
            #expect(throws: (any Error).self) { try GeminiAPIClient.coordinate(["x": bad], "x") }
        }
        #expect(throws: (any Error).self) { try GeminiAPIClient.coordinate([:], "x") }
    }

    @Test func stretchedScreenshotIsSquare() throws {
        let ctx = CGContext(
            data: nil, width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
        let image = try #require(ctx?.makeImage())
        let square = try ScreenCaptureService.stretched(image, toSquare: 1000)
        #expect(square.width == 1000)
        #expect(square.height == 1000)
    }

    @Test func toolResultMessagesAndScreenshotPruning() {
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        let call = AgentToolCall(id: "call_1", name: "screenshot", args: [:])
        var messages: [[String: Any]] = [
            LMStudioAPIClient.makeUserMessage(text: "Step 1", jpeg: jpeg)
        ]
        messages.append(contentsOf: LMStudioAPIClient.makeToolResultMessages(results: [(call, ["ok": true])], jpeg: jpeg))
        messages.append(contentsOf: LMStudioAPIClient.makeToolResultMessages(results: [(call, ["ok": true])], jpeg: jpeg))

        #expect(messages[1]["role"] as? String == "tool")
        #expect(messages[1]["tool_call_id"] as? String == "call_1")
        #expect(messages[2]["role"] as? String == "user")

        LMStudioAPIClient.pruneOldScreenshots(in: &messages, keepLast: 2)
        #expect((messages[0]["content"] as? String)?.contains("[previous screenshot omitted]") == true)
        #expect(messages[2]["content"] as? [[String: Any]] != nil)
        #expect(messages[4]["content"] as? [[String: Any]] != nil)
    }
}
