import Foundation

/// How far a plan file's checkboxes have been ticked.
public struct PlanProgress: Equatable, Sendable {
    public let done, total: Int
    init(done: Int, total: Int) { self.done = done; self.total = total }

    /// Nil when there is no ordinary file there or it has no checkboxes.
    public init?(file: String?) {
        guard let file, let info = try? FileManager.default.attributesOfItem(atPath: file),
              info[.type] as? FileAttributeType == .typeRegular, info[.size] as? Int ?? .max < 1_000_000,
              let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        var done = 0, total = 0, fence: Substring?
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.drop(while: \.isWhitespace)
            // Checkboxes in a code sample are not steps.
            if let open = fence {
                if line.hasPrefix(open), line.allSatisfy({ $0 == open.first || $0.isWhitespace }) { fence = nil }
            } else if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = line.prefix { $0 == line.first }
            } else if let box = line.prefixMatch(of: #/[-*] \[([ xX])\] /#) {
                total += 1
                if box.1 != " " { done += 1 }
            }
        }
        guard total > 0 else { return nil }
        self.init(done: done, total: total)
    }
}

/// The plan a message asks for: an existing Markdown file with the word "plan" in its name.
/// Nil when it names several, as there is no telling which one is being worked on.
func planFile(in message: String, roots: [String]) -> String? {
    let around = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`'\"()<>[]"))
    let found = message.components(separatedBy: around).compactMap { word -> String? in
        // Leaves off Markdown marks, a line number or heading, and the end of a sentence.
        let start = word.drop { "*@".contains($0) }.prefix { !":#".contains($0) }
        let path = String(start.reversed().drop { "*,;.!?".contains($0) }.reversed())
        guard path.hasSuffix(".md"), let name = path.split(separator: "/").last,
              name.lowercased().split(whereSeparator: { !$0.isLetter }).contains("plan") else { return nil }
        return (path.hasPrefix("/") ? [path] : roots.map { $0 + "/" + path })
            .first { FileManager.default.fileExists(atPath: $0) }
            .map { URL(filePath: $0).resolvingSymlinksInPath().path }
    }
    return Set(found).count == 1 ? found[0] : nil
}
