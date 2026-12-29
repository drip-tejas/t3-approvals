import Foundation

/// Looks up what Claude wrote next to a command in its own session log. Best effort:
/// other agents have no such log, and the card works without it.
public struct Transcript: Sendable {
    public struct Call: Equatable, Sendable { public let note: String?, cwd: String? }

    let projects: URL
    public init(projects: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")) { self.projects = projects }

    public func call(for request: ApprovalRequest) -> Call? {
        guard let session = request.session, let tool = request.tool else { return nil }
        return call(session: session, tool: tool, command: request.text, since: request.createdAt)
    }

    /// Only returns a Bash call whose command is exactly the one waiting for approval.
    public func call(session: String, tool: String, command: String, since: Date) -> Call? {
        guard session.unicodeScalars.allSatisfy({ isNameScalar($0) || $0 == "-" }), !session.isEmpty else { return nil }
        for file in logs(of: session, since: since) {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            // Logs reach hundreds of MB. A waiting request holds its session up, so it sits near the end.
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > 8_000_000 ? size - 8_000_000 : 0)
            guard let data = try? handle.readToEnd() else { continue }
            let id = Data(tool.utf8)
            for line in data.split(separator: UInt8(ascii: "\n")).reversed() where line.range(of: id) != nil {
                guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let content = (entry["message"] as? [String: Any])?["content"] as? [[String: Any]],
                      let call = content.first(where: { $0["id"] as? String == tool }), call["name"] as? String == "Bash",
                      let input = call["input"] as? [String: Any], input["command"] as? String == command else { continue }
                return Call(note: input["description"] as? String, cwd: entry["cwd"] as? String)
            }
        }
        return nil
    }

    /// The session's own log and its subagents', leaving out any not written to since the request.
    private func logs(of session: String, since: Date) -> [URL] {
        let files = FileManager.default
        func inside(_ folder: URL) -> [URL] { (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] }
        return inside(projects).flatMap { project in
            [project.appending(path: session + ".jsonl")] + inside(project.appending(path: session + "/subagents")).filter { $0.pathExtension == "jsonl" }
        }.filter {
            guard let changed = try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
            return changed > since.addingTimeInterval(-60)
        }
    }
}

/// Everything the card says about a command beyond the command itself.
public struct Explanation: Equatable, Sendable {
    public let summary: CommandSummary
    public let note: String?
    /// The text is proven to be a whole shell command. Other tools can arrive looking like
    /// one, with only a title to show, and those must be answered in T3.
    public let isShell: Bool

    /// `call` is what `Transcript.call(for:)` found. It is passed in because finding it reads
    /// a large log, while the rest is worked out again as files on disk change.
    public init?(_ request: ApprovalRequest, call: Transcript.Call?) {
        guard request.kind == "command", !request.text.isEmpty else { return nil }
        note = call?.note
        isShell = request.isShell || call != nil
        summary = summarize(request.text, cwd: call?.cwd, home: NSHomeDirectory(), temp: NSTemporaryDirectory(), state: fileState)
    }
}
