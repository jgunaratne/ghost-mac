import Foundation
import GhostMacShared

/// Starts LM Studio's local server and loads the chosen model when they are needed, so a local
/// model can be selected remotely. Only ever acts on this Mac, through LM Studio's own `lms` tool.
actor LMStudioLauncher {
    static let shared = LMStudioLauncher()

    /// How long an idle model stays in memory.
    private static let idleUnloadSeconds = 1800

    private var serverStart: Task<Void, Never>?

    static func isThisMac(_ baseURL: String) -> Bool {
        let host = URLComponents(string: GhostMacURL.normalizeOpenAIBase(baseURL))?.host?.lowercased() ?? ""
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }

    /// Long tasks need more context than LM Studio's default; smaller Macs get a smaller window.
    static func contextLength(physicalMemory: UInt64) -> Int {
        physicalMemory >= 48 * 1_073_741_824 ? 32_768 : 16_384
    }

    private static var toolURL: URL? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lmstudio/bin/lms")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Lists models, starting the server first if it is on this Mac and not running.
    func listModels(baseURL: String, apiKey: String) async -> AvailableModelsResponse {
        let first = await LMStudioAPIClient.listModels(baseURL: baseURL, apiKey: apiKey)
        guard !first.ok, Self.isThisMac(baseURL), let tool = Self.toolURL else { return first }

        if serverStart == nil {
            let port = URLComponents(string: GhostMacURL.normalizeOpenAIBase(baseURL))?.port ?? GhostMacDefaults.defaultLMStudioPort
            serverStart = Task {
                _ = await Self.run(tool, ["server", "start", "--port", String(port)], timeout: 60)
            }
        }
        await serverStart?.value
        serverStart = nil
        return await LMStudioAPIClient.listModels(baseURL: baseURL, apiKey: apiKey)
    }

    /// Makes sure `model` is ready to answer. Returns the model's known context length when available.
    @discardableResult
    func prepare(baseURL: String, apiKey: String, model: String) async throws -> Int? {
        let listing = await listModels(baseURL: baseURL, apiKey: apiKey)
        guard listing.ok else {
            throw Self.failure(listing.error ?? "LM Studio is not responding.")
        }
        let matching = listing.models.first(where: { $0.id == model })
        // Servers other than LM Studio don't report whether a model is loaded; leave those alone.
        guard Self.isThisMac(baseURL), listing.models.contains(where: { $0.isLoaded != nil }) else {
            return matching?.contextLength
        }
        guard let entry = matching else {
            let installed = listing.models.map(\.id).joined(separator: ", ")
            throw Self.failure("\(model) is not installed in LM Studio on this Mac. Installed models: \(installed).")
        }
        guard entry.isLoaded == false, let tool = Self.toolURL else {
            return entry.contextLength
        }

        let context = Self.contextLength(physicalMemory: ProcessInfo.processInfo.physicalMemory)
        let result = await Self.run(
            tool,
            ["load", model, "--context-length", String(context), "--ttl", String(Self.idleUnloadSeconds), "-y"],
            timeout: 300
        )
        guard result.succeeded else {
            throw Self.failure("LM Studio could not load \(model). It may need more memory than this Mac has free. \(result.output.suffix(300))")
        }
        return context
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "LMStudioLauncher", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func run(_ tool: URL, _ arguments: [String], timeout: TimeInterval) async -> (succeeded: Bool, output: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = tool
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = pipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (false, error.localizedDescription))
                    return
                }
                let watchdog = DispatchWorkItem { process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                process.waitUntilExit()
                watchdog.cancel()
                // Read only what is already buffered: a helper started by `lms` may keep the pipe open.
                let data = pipe.fileHandleForReading.availableDataWithoutBlocking()
                let text = String(decoding: data, as: UTF8.self)
                    .components(separatedBy: .newlines)
                    .filter { $0.lowercased().contains("error") }
                    .joined(separator: " ")
                continuation.resume(returning: (process.terminationStatus == 0, text))
            }
        }
    }
}

private extension FileHandle {
    func availableDataWithoutBlocking() -> Data {
        let flags = fcntl(fileDescriptor, F_GETFL)
        _ = fcntl(fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let count = Darwin.read(fileDescriptor, &buffer, buffer.count)
        return count > 0 ? Data(buffer[0..<count]) : Data()
    }
}
