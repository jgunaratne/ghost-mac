import Foundation
import GhostMacShared

final class AgentBrainStore: @unchecked Sendable {
    static let shared = AgentBrainStore()

    let baseDir: String
    let memoryPath: String
    let skillsDir: String
    let secretsPath: String

    init() {
        self.baseDir = GhostMacDefaults.configDirPath
        self.memoryPath = (baseDir as NSString).appendingPathComponent("memory.md")
        self.skillsDir = (baseDir as NSString).appendingPathComponent("skills")
        self.secretsPath = (baseDir as NSString).appendingPathComponent("secrets.json")

        let fm = FileManager.default
        try? fm.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: skillsDir, withIntermediateDirectories: true)

        if !fm.fileExists(atPath: memoryPath) {
            let starter = "# GhostMac Memory\n\n- Notes and preferences learned across tasks.\n"
            try? starter.write(toFile: memoryPath, atomically: true, encoding: .utf8)
        }
        if !fm.fileExists(atPath: secretsPath) {
            let starter = "{\n}\n"
            try? starter.write(toFile: secretsPath, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretsPath)
        }
    }

    // MARK: - Memory

    func readMemory() -> String {
        let raw = (try? String(contentsOfFile: memoryPath, encoding: .utf8)) ?? ""
        if raw.count > 4000 {
            return String(raw.suffix(4000))
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func writeMemory(_ content: String) {
        try? content.write(toFile: memoryPath, atomically: true, encoding: .utf8)
    }

    func appendMemory(_ fact: String) -> String {
        let cleaned = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Empty memory ignored." }
        var current = (try? String(contentsOfFile: memoryPath, encoding: .utf8)) ?? "# GhostMac Memory\n"
        if !current.hasSuffix("\n") { current += "\n" }
        current += "- \(cleaned)\n"
        try? current.write(toFile: memoryPath, atomically: true, encoding: .utf8)
        return "Saved to memory.md"
    }

    // MARK: - Skills

    func listSkills() -> [(name: String, summary: String)] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: skillsDir) else { return [] }
        return files
            .filter { $0.hasSuffix(".md") }
            .sorted()
            .map { file in
                let name = String(file.dropLast(3))
                let fullPath = (skillsDir as NSString).appendingPathComponent(file)
                let content = (try? String(contentsOfFile: fullPath, encoding: .utf8)) ?? ""
                let firstLine = content
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty }) ?? "Custom skill"
                return (name: name, summary: String(firstLine.prefix(120)))
            }
    }

    func readSkill(name: String) -> String? {
        let safe = sanitizeSkillName(name)
        guard !safe.isEmpty else { return nil }
        let path = (skillsDir as NSString).appendingPathComponent("\(safe).md")
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        if raw.count > 12_000 {
            return String(raw.prefix(12_000)) + "\n... [truncated]"
        }
        return raw
    }

    func saveSkill(name: String, content: String) -> String {
        let safe = sanitizeSkillName(name)
        guard !safe.isEmpty else { return "Invalid skill name." }
        let path = (skillsDir as NSString).appendingPathComponent("\(safe).md")
        try? content.write(toFile: path, atomically: true, encoding: .utf8)
        return "Saved skill '\(safe)' at ~/.ghostmac/skills/\(safe).md"
    }

    private func sanitizeSkillName(_ name: String) -> String {
        let lower = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = lower.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        return String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    // MARK: - Blind Secrets Vault (values NEVER exposed to Gemini)

    func listSecretKeys() -> [String] {
        loadSecretsDict().keys.sorted()
    }

    func secretValue(forKey key: String) -> String? {
        loadSecretsDict()[key]
    }

    @discardableResult
    func saveSecrets(_ updates: [String: String]) -> [String] {
        var dict = loadSecretsDict()
        for (rawKey, value) in updates {
            let cleanKey = sanitizeSecretKey(rawKey)
            guard !cleanKey.isEmpty, !value.isEmpty else { continue }
            dict[cleanKey] = value
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(dict) {
            try? data.write(to: URL(fileURLWithPath: secretsPath), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretsPath)
        }
        return dict.keys.sorted()
    }

    private func sanitizeSecretKey(_ key: String) -> String {
        let lower = key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = lower.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
    }

    private func loadSecretsDict() -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: secretsPath)),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    // MARK: - Dynamic Context Block for System Prompt

    func buildSystemContextBlock() -> String {
        var sections: [String] = []

        let memory = readMemory()
        if !memory.isEmpty {
            sections.append("## Persistent Memory (~/.ghostmac/memory.md)\n\(memory)")
        }

        let skills = listSkills()
        if !skills.isEmpty {
            let list = skills.map { "- `\($0.name)`: \($0.summary)" }.joined(separator: "\n")
            sections.append("## Available Custom Skills (~/.ghostmac/skills/)\nCall `read_skill(name)` when a skill matches the user's request:\n\(list)")
        }

        let secretKeys = listSecretKeys()
        if !secretKeys.isEmpty {
            let keys = secretKeys.map { "`\($0)`" }.joined(separator: ", ")
            sections.append("## Local Secrets Vault (~/.ghostmac/secrets.json)\nAvailable secret key names (values are private and never shown to you): \(keys)\nTo enter a credential into a focused field, click the field and call `type_secret(key, press_enter)`.")
        }

        return sections.joined(separator: "\n\n")
    }
}
