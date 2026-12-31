import Foundation
import GhostMacShared
import Network

/// Answers GhostMac on this phone only: it listens on the loopback address and needs the shared token.
final class PhoneAgentServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ghostmac.phone-helper")
    private let agent: PhoneAgent
    private let authorization: String
    private var listener: NWListener?

    init(agent: PhoneAgent, token: String) {
        self.agent = agent
        self.authorization = "Bearer \(token)"
    }

    func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: PhoneAgentLink.port)!)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            buffer.append(data ?? Data())
            if let request = Self.parse(buffer) {
                Task {
                    let reply = await self.route(request)
                    connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if isComplete || error != nil || buffer.count > 1_000_000 {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private struct Request {
        let route: String
        let authorization: String?
        let body: Data
    }

    private static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let words = lines[0].split(separator: " ")
        guard words.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = max(0, Int(headers["content-length"] ?? "0") ?? 0)
        guard data.distance(from: end.upperBound, to: data.endIndex) >= length else { return nil }
        let path = words[1].split(separator: "?").first.map(String.init) ?? "/"
        return Request(route: "\(words[0]) \(path)", authorization: headers["authorization"], body: Data(data[end.upperBound...].prefix(length)))
    }

    @MainActor
    private func route(_ request: Request) -> Data {
        guard request.authorization == authorization else {
            return reply(401, SimpleResponse(ok: false, message: "Unauthorized"))
        }
        func decode<T: Decodable>(_ type: T.Type) -> T? { try? JSONDecoder().decode(type, from: request.body) }
        switch request.route {
        case "GET /health":
            return reply(200, agent.health())
        case "GET /status":
            return reply(200, agent.status())
        case "GET /screen":
            guard let image = agent.lastScreenshot else { return reply(404, SimpleResponse(ok: false, message: "No screenshot yet")) }
            return raw(200, "image/jpeg", image)
        case "POST /prompt":
            guard let body = decode(PromptRequest.self) else { break }
            return result(agent.start(prompt: body.prompt, taskID: nil, model: body.model, maxSteps: body.maxSteps))
        case "POST /followup":
            guard let body = decode(FollowUpRequest.self) else { break }
            return result(agent.start(prompt: body.message, taskID: body.taskId, model: nil, maxSteps: body.maxSteps))
        case "POST /approve":
            guard let body = decode(ApprovalDecisionRequest.self) else { break }
            return result(agent.resolve(body))
        case "POST /config":
            guard let body = decode(ConfigUpdateRequest.self) else { break }
            agent.configure(body)
            return reply(200, SimpleResponse(ok: true, message: "Saved"))
        case "POST /stop":
            agent.stop()
            return reply(200, SimpleResponse(ok: true, message: "Stopped"))
        default:
            return reply(404, SimpleResponse(ok: false, message: "Not available on this iPhone"))
        }
        return reply(400, SimpleResponse(ok: false, message: "Invalid request"))
    }

    private func result(_ response: SimpleResponse) -> Data {
        reply(response.ok ? 200 : 400, response)
    }

    private func reply<T: Encodable>(_ status: Int, _ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return raw(status, "application/json", (try? encoder.encode(value)) ?? Data("{}".utf8))
    }

    private func raw(_ status: Int, _ type: String, _ body: Data) -> Data {
        Data("HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8) + body
    }
}
