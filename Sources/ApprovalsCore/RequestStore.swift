import Foundation
import SQLite3

public struct ApprovalRequest: Identifiable, Equatable, Sendable {
    public let id, threadId, threadTitle, projectTitle, kind, text: String
    public let reason: String?
    /// The agent's own ids for its session and this tool call.
    public let session, tool: String?
    /// T3 itself recorded this as a shell command with exactly this text.
    public let isShell: Bool
    /// `distantPast` when T3 gave no readable time.
    public let createdAt: Date
    /// When the agent began the work that led to this request. Nil when T3 doesn't say.
    public let runStartedAt: Date?
    /// The plan file this thread was started to work on, if its first message names one.
    public let plan: String?
    /// False means the card only offers "Open in T3". True still needs proof that `text`
    /// is the whole of a shell command: see `Explanation.isShell`.
    public let canAnswer: Bool
}

public struct StoreError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

/// Reads pending requests from T3's database. Opens and closes it on every call,
/// so a lingering reader never stops T3 from checkpointing its WAL.
public struct RequestStore: Sendable {
    let path: String
    public init(path: String) { self.path = path }

    private static let query = """
    SELECT r.runtime_request_id, r.thread_id, coalesce(t.title, 'Untitled thread'), coalesce(p.title, ''),
           r.kind, r.created_at, json_extract(r.payload_json, '$.responseCapability.type'), i.payload_json,
           json_extract(s.payload_json, '$.nativeThreadRef.nativeId'), json_extract(i.payload_json, '$.nativeItemRef.nativeId'),
           EXISTS (SELECT 1 FROM orchestration_v2_projection_turn_items c
                   WHERE c.thread_id = r.thread_id AND c.type = 'command_execution'
                     AND json_extract(c.payload_json, '$.nativeItemRef.nativeId') = json_extract(i.payload_json, '$.nativeItemRef.nativeId')
                     AND json_extract(c.payload_json, '$.input') = json_extract(i.payload_json, '$.prompt')),
           json_extract(u.payload_json, '$.startedAt'),
           (SELECT json_extract(m.payload_json, '$.text') FROM orchestration_v2_projection_turn_items m
            WHERE m.thread_id = r.thread_id AND m.type = 'user_message' ORDER BY m.ordinal LIMIT 1),
           json_extract(t.payload_json, '$.worktreePath'), p.workspace_root
    FROM orchestration_v2_projection_runtime_requests r
    LEFT JOIN orchestration_v2_projection_turn_items i
           ON i.node_id = r.node_id AND i.type IN ('approval_request', 'user_input_request')
    LEFT JOIN orchestration_v2_projection_provider_threads s
           ON s.provider_thread_id = json_extract(i.payload_json, '$.providerThreadId')
    LEFT JOIN orchestration_v2_projection_runs u ON u.run_id = i.run_id
    LEFT JOIN orchestration_v2_projection_threads t ON t.thread_id = r.thread_id
    LEFT JOIN projection_projects p ON p.project_id = t.project_id
    WHERE r.status = 'pending' AND t.deleted_at IS NULL
    ORDER BY r.created_at, r.runtime_request_id
    """

    public func pending() throws -> [ApprovalRequest] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        func check(_ code: Int32, _ expected: Int32 = SQLITE_OK) throws {
            if code != expected { throw StoreError(message: String(cString: sqlite3_errmsg(db))) }
        }
        try check(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil))
        sqlite3_busy_timeout(db, 500)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_prepare_v2(db, Self.query, -1, &statement, nil))

        var requests: [ApprovalRequest] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let column = { (n: Int32) in sqlite3_column_text(statement, n).map { String(cString: $0) } }
            requests.append(Self.request(column))
            code = sqlite3_step(statement)
        }
        try check(code, SQLITE_DONE)
        return requests
    }

    private static func request(_ column: (Int32) -> String?) -> ApprovalRequest {
        let kind = column(4) ?? ""
        let item = column(7).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        let question = (item["questions"] as? [[String: Any]])?.first?["question"] as? String
        let prompt = item["prompt"] as? String
        let dates = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return ApprovalRequest(
            id: column(0) ?? "", threadId: column(1) ?? "",
            threadTitle: column(2) ?? "", projectTitle: column(3) ?? "",
            kind: kind, text: prompt ?? question ?? "", reason: item["reason"] as? String,
            session: column(8), tool: column(9), isShell: column(10) == "1",
            createdAt: column(5).flatMap { try? dates.parse($0) } ?? .distantPast,
            runStartedAt: column(11).flatMap { try? dates.parse($0) },
            plan: planFile(in: column(12) ?? "", roots: [column(13), column(14)].compactMap { $0 }),
            canAnswer: kind == "command" && column(6) == "live" && !(prompt ?? "").isEmpty
                && item["pushHooks"] == nil && offersPlainChoice(item["options"])
        )
    }

    /// T3 may send its own list of choices. Allow and Deny only fit when both are on
    /// it without a warning, which needs T3's fuller screen.
    private static func offersPlainChoice(_ options: Any?) -> Bool {
        guard let options else { return true }
        guard let options = options as? [[String: Any]] else { return false }
        return ["accept", "decline"].allSatisfy { wanted in
            options.contains { $0["decision"] as? String == wanted && $0["warning"] == nil }
        }
    }
}
