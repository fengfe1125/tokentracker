import Foundation

extension Resume {
    /// Start a fresh interactive agent. Conversation text stays out of argv and shell history.
    public func newAgentCommand(tool: String, directory: String) -> String? {
        guard let name = Self.resumePrefix[tool]?.first, let executable = cliResolver(name),
              directory.isEmpty || (directory.hasPrefix("/") && !directory.contains(where: \.isNewline))
        else { return nil }
        let prefix = directory.isEmpty ? "" : "cd \(Self.shlexQuote(directory)) && "
        return prefix + Self.shlexQuote(executable)
    }

    public static func handoffText(_ entries: [TranscriptEntry]) -> String {
        entries.lazy.filter { $0.kind == .user || $0.kind == .assistant }
            .suffix(8).map { entry in
                let body = entry.text.count > 1500 ? "… " + entry.text.suffix(1500) : entry.text
                return "\(entry.kind.rawValue): \(body)"
            }.joined(separator: "\n\n")
    }
}
