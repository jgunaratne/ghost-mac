import CryptoKit
import Foundation
import Network
import GhostMacShared

struct HTTPRequest {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data
}

final class GhostMacHTTPServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.ghostmac.httpserver", qos: .userInitiated)
    private let port: UInt16
    private var authToken: String

    var onStatusChange: ((Bool, String) -> Void)?

    init(port: Int = GhostMacDefaults.defaultPort, authToken: String) {
        self.port = UInt16(clamping: port)
        self.authToken = authToken
    }

    func updateToken(_ token: String) {
        queue.async {
            self.authToken = token
        }
    }

    func start() {
        stop()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let listener = try NWListener(using: params, on: nwPort)
            self.listener = listener

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.onStatusChange?(true, "Listening on port \(self.port)")
                case .failed(let error):
                    self.onStatusChange?(false, "Server failed: \(error.localizedDescription)")
                case .cancelled:
                    self.onStatusChange?(false, "Stopped")
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            listener.start(queue: queue)
        } catch {
            onStatusChange?(false, "Failed to start server: \(error.localizedDescription)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        var buffer = Data()

        func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else {
                    connection.cancel()
                    return
                }
                if let data, !data.isEmpty {
                    buffer.append(data)
                }

                if let req = Self.parseIfComplete(buffer) {
                    if req.method == "GET" && req.path == "/stream" && req.headers["upgrade"]?.lowercased() == "websocket" {
                        self.handleWebSocketUpgrade(req, on: connection)
                        return
                    }
                    Task {
                        let responseData = await self.route(req)
                        self.send(responseData, on: connection)
                    }
                    return
                }

                if isComplete || error != nil || buffer.count > 8_000_000 {
                    connection.cancel()
                    return
                }
                receiveNext()
            }
        }

        receiveNext()
    }

    private static func parseIfComplete(_ data: Data) -> HTTPRequest? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerEndRange = data.range(of: separator) else {
            return nil
        }

        let headerData = data.subdata(in: 0..<headerEndRange.lowerBound)
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            return nil
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEndRange.upperBound
        let availableBody = data.count - bodyStart
        if availableBody < contentLength {
            return nil
        }

        let body = contentLength > 0 ? data.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()

        let comps = URLComponents(string: "http://localhost" + rawTarget)
        let path = comps?.path ?? rawTarget
        var queryItems: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }

        return HTTPRequest(method: method, path: path, queryItems: queryItems, headers: headers, body: body)
    }

    private func route(_ req: HTTPRequest) async -> Data {
        if !authToken.isEmpty {
            let expected = "Bearer \(authToken)"
            if req.headers["authorization"] != expected {
                return jsonResponse(status: 401, body: SimpleResponse(ok: false, message: "Unauthorized"))
            }
        }

        switch (req.method, req.path) {
        case ("GET", "/health"):
            let health = await MainActor.run { GeminiNeonAgent.shared.health() }
            return jsonResponse(status: 200, body: health)

        case ("GET", "/status"):
            let compactFlag = req.queryItems["compact"]?.lowercased()
            let compact = compactFlag == "1" || compactFlag == "true"
            let requestedTaskId = req.queryItems["taskId"].flatMap(UUID.init(uuidString:))
            let status = await MainActor.run {
                GeminiNeonAgent.shared.statusResponse(compact: compact, requestedTaskId: requestedTaskId)
            }
            return jsonResponse(status: 200, body: status)

        case ("GET", "/tasks"):
            guard let idStr = req.queryItems["id"], let uuid = UUID(uuidString: idStr) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Missing or invalid id"))
            }
            if let record = await MainActor.run(body: { GeminiNeonAgent.shared.taskRecord(id: uuid) }) {
                return jsonResponse(status: 200, body: record)
            }
            return jsonResponse(status: 404, body: SimpleResponse(ok: false, message: "Chat not found"))

        case ("DELETE", "/tasks"):
            guard let idStr = req.queryItems["id"], let uuid = UUID(uuidString: idStr) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Missing or invalid id"))
            }
            let result = await MainActor.run { GeminiNeonAgent.shared.deleteTask(id: uuid) }
            return jsonResponse(status: result.ok ? 200 : 400, body: result)

        case ("POST", "/tasks/rename"):
            guard let payload = try? JSONDecoder().decode(TaskRenameRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            let result = await MainActor.run { GeminiNeonAgent.shared.renameTask(id: payload.taskId, title: payload.title) }
            return jsonResponse(status: result.ok ? 200 : 400, body: result)

        case ("POST", "/tasks/compact"):
            let payload = (try? JSONDecoder().decode(TaskCompactRequest.self, from: req.body)) ?? TaskCompactRequest()
            let result = await GeminiNeonAgent.shared.compactTask(id: payload.taskId)
            return jsonResponse(status: result.ok ? 200 : 400, body: result)

        case ("GET", "/models"):
            let (configuredURL, apiKey) = await MainActor.run {
                (GeminiNeonAgent.shared.lmStudioBaseURL, GeminiNeonAgent.shared.effectiveLMStudioApiKey)
            }
            let requested = req.queryItems["baseURL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let targetURL = requested.isEmpty ? configuredURL : requested
            // Never send the saved key to a server other than the one it was saved for.
            let isConfiguredServer = GhostMacURL.normalizeOpenAIBase(targetURL) == GhostMacURL.normalizeOpenAIBase(configuredURL)
            let response = await LMStudioLauncher.shared.listModels(baseURL: targetURL, apiKey: isConfiguredServer ? apiKey : "")
            return jsonResponse(status: 200, body: response)

        // Lets another of the user's Macs use this Mac's local model: its agent is pointed at
        // https://this-mac/llm/v1 with this agent's token as the key. LM Studio itself stays private.
        case ("GET", "/llm/v1/models"):
            let result = await LMStudioRelay.models()
            return rawResponse(status: result.status, contentType: "application/json", data: result.body)

        case ("POST", "/llm/v1/chat/completions"):
            let result = await LMStudioRelay.chatCompletion(body: req.body)
            return rawResponse(status: result.status, contentType: "application/json", data: result.body)

        case ("GET", "/memory"):
            let mem = AgentBrainStore.shared.readMemory()
            return jsonResponse(status: 200, body: ["memory": mem])

        case ("POST", "/memory"):
            if let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
               let content = obj["memory"] as? String {
                AgentBrainStore.shared.writeMemory(content)
                return jsonResponse(status: 200, body: SimpleResponse(ok: true, message: "Saved memory.md"))
            }
            return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Expected {\"memory\":\"...\"}"))

        case ("GET", "/skills"):
            let list = AgentBrainStore.shared.listSkills().map { ["name": $0.name, "summary": $0.summary] }
            return jsonResponse(status: 200, body: list)

        case ("POST", "/skills"):
            if let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
               let name = obj["name"] as? String,
               let content = obj["content"] as? String {
                let msg = AgentBrainStore.shared.saveSkill(name: name, content: content)
                return jsonResponse(status: 200, body: SimpleResponse(ok: true, message: msg))
            }
            return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Expected {\"name\":\"...\",\"content\":\"...\"}"))

        case ("GET", "/secrets"):
            // Only returns key names, NEVER secret values
            let keys = AgentBrainStore.shared.listSecretKeys()
            return jsonResponse(status: 200, body: ["keys": keys])

        case ("POST", "/secrets"):
            guard let updates = try? JSONDecoder().decode([String: String].self, from: req.body), !updates.isEmpty else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Expected {\"key\":\"value\"} JSON"))
            }
            let keys = AgentBrainStore.shared.saveSecrets(updates)
            return jsonResponse(status: 200, body: ["keys": keys])

        case ("GET", "/screen"):
            let width = Int(req.queryItems["width"] ?? "640") ?? 640
            let quality = Double(req.queryItems["quality"] ?? "0.65") ?? 0.65
            do {
                let jpeg = try await ScreenCaptureService.shared.captureJPEG(maxWidth: width, quality: quality)
                return rawResponse(status: 200, contentType: "image/jpeg", data: jpeg)
            } catch {
                return jsonResponse(status: 503, body: SimpleResponse(ok: false, message: error.localizedDescription))
            }

        case ("POST", "/prompt"):
            guard let payload = try? JSONDecoder().decode(PromptRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            let result = await MainActor.run {
                GeminiNeonAgent.shared.startPrompt(
                    payload.prompt,
                    modelOverride: payload.model,
                    maxStepsOverride: payload.maxSteps,
                    providerOverride: payload.provider
                )
            }
            return jsonResponse(status: result.ok ? 200 : 400, body: result)

        case ("POST", "/stop"):
            await MainActor.run { GeminiNeonAgent.shared.stop() }
            return jsonResponse(status: 200, body: SimpleResponse(ok: true, message: "Stopped"))

        case ("POST", "/config"):
            guard let payload = try? JSONDecoder().decode(ConfigUpdateRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            await MainActor.run {
                GeminiNeonAgent.shared.saveConfig(
                    apiKey: payload.apiKey,
                    model: payload.model,
                    autoApprove: payload.autoApprove,
                    maxSteps: payload.maxSteps,
                    provider: payload.provider,
                    lmStudioBaseURL: payload.lmStudioBaseURL,
                    lmStudioApiKey: payload.lmStudioApiKey
                )
            }
            return jsonResponse(status: 200, body: SimpleResponse(ok: true, message: "Configuration saved on this Mac"))

        case ("POST", "/followup"):
            guard let payload = try? JSONDecoder().decode(FollowUpRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            let result = await MainActor.run {
                GeminiNeonAgent.shared.continueTask(taskId: payload.taskId, message: payload.message, maxStepsOverride: payload.maxSteps)
            }
            return jsonResponse(status: result.ok ? 200 : 400, body: result)

        case ("POST", "/approve"):
            guard let payload = try? JSONDecoder().decode(ApprovalDecisionRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            let result = await MainActor.run {
                GeminiNeonAgent.shared.resolveApproval(id: payload.approvalId, approved: payload.approved, note: payload.note)
            }
            return jsonResponse(status: result.ok ? 200 : 400, body: result)

        case ("POST", "/schedules"):
            guard let payload = try? JSONDecoder().decode(ScheduleCreateRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            let created = await MainActor.run {
                GeminiNeonAgent.shared.addSchedule(name: payload.name, prompt: payload.prompt, intervalMinutes: payload.intervalMinutes)
            }
            return jsonResponse(status: 200, body: created)

        case ("POST", "/schedules/toggle"):
            guard let payload = try? JSONDecoder().decode(ScheduleToggleRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            let ok = await MainActor.run {
                GeminiNeonAgent.shared.toggleSchedule(id: payload.id, enabled: payload.enabled)
            }
            return jsonResponse(status: ok ? 200 : 404, body: SimpleResponse(ok: ok, message: ok ? "Updated" : "Not found"))

        case ("DELETE", "/schedules"):
            guard let idStr = req.queryItems["id"], let uuid = UUID(uuidString: idStr) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Missing or invalid id"))
            }
            let ok = await MainActor.run {
                GeminiNeonAgent.shared.deleteSchedule(id: uuid)
            }
            return jsonResponse(status: ok ? 200 : 404, body: SimpleResponse(ok: ok, message: ok ? "Deleted" : "Not found"))

        case ("POST", "/input"):
            guard let payload = try? JSONDecoder().decode(ManualInputRequest.self, from: req.body) else {
                return jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Invalid JSON payload"))
            }
            let result = await Task.detached(priority: .userInitiated) { () -> SimpleResponse in
                do {
                    switch payload.action.lowercased() {
                    case "click":
                        guard let x = payload.x, let y = payload.y else {
                            return SimpleResponse(ok: false, message: "Missing x/y coordinates")
                        }
                        try InputController.shared.clickAt(normX: x, normY: y, button: "left", clickCount: 1)
                        return SimpleResponse(ok: true, message: "Clicked (\(Int(x)), \(Int(y)))")
                    case "double_click":
                        guard let x = payload.x, let y = payload.y else {
                            return SimpleResponse(ok: false, message: "Missing x/y coordinates")
                        }
                        try InputController.shared.clickAt(normX: x, normY: y, button: "left", clickCount: 2)
                        return SimpleResponse(ok: true, message: "Double-clicked (\(Int(x)), \(Int(y)))")
                    case "triple_click":
                        guard let x = payload.x, let y = payload.y else {
                            return SimpleResponse(ok: false, message: "Missing x/y coordinates")
                        }
                        try InputController.shared.clickAt(normX: x, normY: y, button: "left", clickCount: 3)
                        return SimpleResponse(ok: true, message: "Triple-clicked (\(Int(x)), \(Int(y)))")
                    case "drag":
                        guard let x = payload.x, let y = payload.y, let toX = payload.toX, let toY = payload.toY else {
                            return SimpleResponse(ok: false, message: "Missing x/y/toX/toY coordinates")
                        }
                        try InputController.shared.dragAndDrop(fromX: x, fromY: y, toX: toX, toY: toY)
                        return SimpleResponse(ok: true, message: "Dragged to (\(Int(toX)), \(Int(toY)))")
                    case "right_click":
                        guard let x = payload.x, let y = payload.y else {
                            return SimpleResponse(ok: false, message: "Missing x/y coordinates")
                        }
                        try InputController.shared.clickAt(normX: x, normY: y, button: "right", clickCount: 1)
                        return SimpleResponse(ok: true, message: "Right-clicked (\(Int(x)), \(Int(y)))")
                    case "type":
                        let text = payload.text ?? ""
                        try InputController.shared.typeText(text, pressEnter: payload.pressEnter ?? false)
                        return SimpleResponse(ok: true, message: "Typed \(text.count) chars")
                    case "key":
                        guard let keys = payload.keys, !keys.isEmpty else {
                            return SimpleResponse(ok: false, message: "Missing keys")
                        }
                        try InputController.shared.pressKey(keys: keys)
                        return SimpleResponse(ok: true, message: "Pressed \(keys.joined(separator: "+"))")
                    case "scroll":
                        let x = payload.x ?? 500
                        let y = payload.y ?? 500
                        try InputController.shared.scroll(normX: x, normY: y, deltaX: payload.deltaX ?? 0, deltaY: payload.deltaY ?? -3)
                        return SimpleResponse(ok: true, message: "Scrolled")
                    case "wake":
                        _ = InputController.shared.runShell("caffeinate -u -t 5", timeoutSeconds: 6)
                        return SimpleResponse(ok: true, message: "Woke display")
                    default:
                        return SimpleResponse(ok: false, message: "Unknown action: \(payload.action)")
                    }
                } catch {
                    return SimpleResponse(ok: false, message: error.localizedDescription)
                }
            }.value
            return jsonResponse(status: result.ok ? 200 : 400, body: result)

        default:
            return jsonResponse(status: 404, body: SimpleResponse(ok: false, message: "Not found: \(req.method) \(req.path)"))
        }
    }

    private func jsonResponse<T: Encodable>(status: Int, body: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = (try? encoder.encode(body)) ?? Data("{\"ok\":false}".utf8)
        return rawResponse(status: status, contentType: "application/json", data: payload)
    }

    private func rawResponse(status: Int, contentType: String, data: Data) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 502: reason = "Bad Gateway"
        case 503: reason = "Service Unavailable"
        default: reason = "Error"
        }
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(data.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(data)
        return response
    }

    private func send(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func handleWebSocketUpgrade(_ req: HTTPRequest, on connection: NWConnection) {
        if !authToken.isEmpty {
            let headerOK = req.headers["authorization"] == "Bearer \(authToken)"
            let queryOK = req.queryItems["token"] == authToken
            if !headerOK && !queryOK {
                send(jsonResponse(status: 401, body: SimpleResponse(ok: false, message: "Unauthorized")), on: connection)
                return
            }
        }

        guard let wsKey = req.headers["sec-websocket-key"], !wsKey.isEmpty else {
            send(jsonResponse(status: 400, body: SimpleResponse(ok: false, message: "Missing Sec-WebSocket-Key")), on: connection)
            return
        }

        let acceptSource = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let sha1 = Insecure.SHA1.hash(data: Data(acceptSource.utf8))
        let accept = Data(sha1).base64EncodedString()

        let handshake = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"

        connection.send(content: Data(handshake.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            self.startWebSocketSession(on: connection)
        })
    }

    private func startWebSocketSession(on connection: NWConnection) {
        let sendLock = NSLock()
        var inFlight = 0
        var isClosed = false

        let subscriberID = H264StreamService.shared.addSubscriber { packet in
            sendLock.lock()
            if isClosed {
                sendLock.unlock()
                return
            }
            // Backpressure: allow parameter sets & keyframes through, drop P-frames if client lags
            let isParam = packet.first == H264PacketType.parameterSets.rawValue
            let isKey = packet.count > 1 && packet.first == H264PacketType.videoFrame.rawValue && (packet[1] & 0x01) != 0
            if inFlight >= 4 && !isParam && !isKey {
                sendLock.unlock()
                return
            }
            inFlight += 1
            sendLock.unlock()

            let frame = Self.makeWebSocketFrame(opcode: 0x02, payload: packet)
            connection.send(content: frame, completion: .contentProcessed { error in
                sendLock.lock()
                inFlight = max(0, inFlight - 1)
                if error != nil {
                    isClosed = true
                }
                sendLock.unlock()
                if error != nil {
                    connection.cancel()
                }
            })
        }

        func cleanup() {
            sendLock.lock()
            let alreadyClosed = isClosed
            isClosed = true
            sendLock.unlock()
            if !alreadyClosed {
                H264StreamService.shared.removeSubscriber(subscriberID)
                connection.cancel()
            }
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                cleanup()
            default:
                break
            }
        }

        func readControlFrames() {
            connection.receive(minimumIncompleteLength: 2, maximumLength: 4096) { data, _, isComplete, error in
                if error != nil || isComplete {
                    cleanup()
                    return
                }
                if let data, let parsed = Self.parseClientWebSocketFrame(data) {
                    if parsed.opcode == 0x08 { // Close frame
                        let closeFrame = Self.makeWebSocketFrame(opcode: 0x08, payload: Data())
                        connection.send(content: closeFrame, completion: .contentProcessed { _ in
                            cleanup()
                        })
                        return
                    } else if parsed.opcode == 0x09 { // Ping -> Pong (RFC 6455: must echo ping payload)
                        let pong = Self.makeWebSocketFrame(opcode: 0x0A, payload: parsed.payload)
                        connection.send(content: pong, completion: .contentProcessed { _ in })
                    }
                }
                readControlFrames()
            }
        }

        readControlFrames()
    }

    private static func parseClientWebSocketFrame(_ data: Data) -> (opcode: UInt8, payload: Data)? {
        guard data.count >= 2 else { return nil }
        let opcode = data[0] & 0x0F
        let masked = (data[1] & 0x80) != 0
        var payloadLen = Int(data[1] & 0x7F)
        var offset = 2

        if payloadLen == 126 {
            guard data.count >= 4 else { return nil }
            payloadLen = (Int(data[2]) << 8) | Int(data[3])
            offset = 4
        } else if payloadLen == 127 {
            guard data.count >= 10 else { return nil }
            var u64: UInt64 = 0
            for i in 2..<10 {
                u64 = (u64 << 8) | UInt64(data[i])
            }
            guard u64 <= 65536 else { return nil }
            payloadLen = Int(u64)
            offset = 10
        }

        var maskKey: [UInt8] = []
        if masked {
            guard data.count >= offset + 4 else { return nil }
            maskKey = [data[offset], data[offset + 1], data[offset + 2], data[offset + 3]]
            offset += 4
        }

        guard data.count >= offset + payloadLen else { return nil }
        var payload = Data(data[offset..<(offset + payloadLen)])
        if masked {
            for i in 0..<payload.count {
                payload[i] ^= maskKey[i % 4]
            }
        }
        return (opcode, payload)
    }

    private static func makeWebSocketFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F)) // FIN=1
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len))
        } else if len <= 65535 {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(127)
            let u64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((u64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }
}
