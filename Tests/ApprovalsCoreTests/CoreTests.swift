import Foundation
import SQLite3
import Testing
@testable import ApprovalsCore

// MARK: - Fixtures

/// A throwaway database with only the T3 columns the app reads.
final class FakeT3 {
    let path = NSTemporaryDirectory() + "t3-\(UUID().uuidString).sqlite"
    private var db: OpaquePointer?

    init() {
        sqlite3_open(path, &db)
        run("""
        CREATE TABLE orchestration_v2_projection_runtime_requests (runtime_request_id TEXT PRIMARY KEY, thread_id TEXT, node_id TEXT, kind TEXT, status TEXT, created_at TEXT, payload_json TEXT);
        CREATE TABLE orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT, node_id TEXT, type TEXT, payload_json TEXT, run_id TEXT);
        CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, payload_json TEXT);
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, deleted_at TEXT);
        CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT);
        CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, payload_json TEXT);
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('pt', '{"nativeThreadRef":{"nativeId":"session-1"}}');
        INSERT INTO projection_projects VALUES ('p', 'web-shop');
        INSERT INTO orchestration_v2_projection_threads VALUES ('t', 'p', 'Fix columns', NULL);
        """)
    }

    deinit { sqlite3_close(db); try? FileManager.default.removeItem(atPath: path) }

    func run(_ sql: String) {
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
    }

    func add(_ id: String, kind: String = "command", status: String = "pending", at: String = "2026-12-29T19:00:00.000Z",
             capability: String = "live", itemType: String = "approval_request", item: String = #"{"prompt":"ls"}"#) {
        run("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('\(id)','t','n-\(id)','\(kind)','\(status)','\(at)','{\"responseCapability\":{\"type\":\"\(capability)\"}}')")
        run("INSERT INTO orchestration_v2_projection_turn_items VALUES ('i-\(id)','t','n-\(id)','\(itemType)','\(item)','run')")
    }

    func pending() throws -> [ApprovalRequest] { try RequestStore(path: path).pending() }
}

// MARK: - Reading requests

@Suite struct StoreTests {
    @Test func readsAPendingCommandWithItsContext() throws {
        let t3 = FakeT3()
        t3.add("r1", item: #"{"prompt":"git push","reason":"Pushes to origin"}"#)
        let r = try #require(try t3.pending().first)
        #expect(r.id == "r1" && r.threadId == "t")
        #expect(r.threadTitle == "Fix columns" && r.projectTitle == "web-shop")
        #expect(r.text == "git push" && r.reason == "Pushes to origin")
        #expect(r.createdAt == ISO8601DateFormatter().date(from: "2026-12-29T19:00:00Z"))
        #expect(r.canAnswer)
    }

    @Test func anUnreadableTimeDoesNotMakeARequestLookChangedOnEveryRead() throws {
        let t3 = FakeT3()
        t3.add("r1", at: "soon")
        #expect(try t3.pending() == t3.pending())
    }

    @Test(arguments: [(#"{"startedAt":"2026-12-29T18:36:00.000Z"}"#, "2026-12-29T18:36:00Z"), (#"{"startedAt":null}"#, nil), (nil, nil)] as [(String?, String?)])
    func knowsWhenTheRunBehindARequestStarted(run: String?, expected: String?) throws {
        let t3 = FakeT3()
        t3.add("r1")
        if let run { t3.run("INSERT INTO orchestration_v2_projection_runs VALUES ('run','\(run)')") }
        let r = try #require(try t3.pending().first)
        #expect(r.runStartedAt == expected.flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    @Test func theExplanationFollowsFilesThatAppearWhileItWaits() throws {
        let t3 = FakeT3(), file = NSTemporaryDirectory() + "t3-\(UUID().uuidString)"
        t3.add("r1", item: "{\"prompt\":\"echo hi > \(file)\"}")
        let request = try #require(try t3.pending().first)
        let before = Explanation(request, call: nil)
        #expect(before == Explanation(request, call: nil))
        try "x".write(toFile: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: file) }
        #expect(before != Explanation(request, call: nil))
    }

    @Test func findsTheSessionAndToolCallBehindARequest() throws {
        let t3 = FakeT3()
        t3.add("r1", item: #"{"prompt":"ls","providerThreadId":"pt","nativeItemRef":{"nativeId":"toolu_1"}}"#)
        let r = try #require(try t3.pending().first)
        #expect(r.session == "session-1" && r.tool == "toolu_1")
    }

    /// T3 files unknown tools under "command" too, with only a title as the prompt.
    @Test(arguments: [("command_execution", "ls", true), ("command_execution", "ls -la", false), ("dynamic_tool", "ls", false)])
    func knowsAShellCommandFromAnotherTool(type: String, input: String, isShell: Bool) throws {
        let t3 = FakeT3()
        t3.add("r1", item: #"{"prompt":"ls","nativeItemRef":{"nativeId":"toolu_1"}}"#)
        t3.run("INSERT INTO orchestration_v2_projection_turn_items VALUES ('c','t','other','\(type)','{\"input\":\"\(input)\",\"nativeItemRef\":{\"nativeId\":\"toolu_1\"}}',NULL)")
        #expect(try t3.pending().first?.isShell == isShell)
    }

    @Test func skipsResolvedAndOrdersOldestFirst() throws {
        let t3 = FakeT3()
        t3.add("new", at: "2026-12-29T20:00:00.000Z")
        t3.add("done", status: "resolved")
        t3.add("old", at: "2026-12-29T18:00:00.000Z")
        #expect(try t3.pending().map(\.id) == ["old", "new"])
    }

    @Test func skipsDeletedThreads() throws {
        let t3 = FakeT3()
        t3.add("r1")
        t3.run("UPDATE orchestration_v2_projection_threads SET deleted_at='2026-12-29'")
        #expect(try t3.pending().isEmpty)
    }

    @Test func otherItemsOnTheSameNodeDoNotDuplicateARequest() throws {
        let t3 = FakeT3()
        t3.add("r1")
        t3.run("INSERT INTO orchestration_v2_projection_turn_items VALUES ('m','t','n-r1','user_message','{}',NULL)")
        #expect(try t3.pending().count == 1)
    }

    @Test func questionsCannotBeAnsweredHere() throws {
        let t3 = FakeT3()
        t3.add("q", kind: "user_input", itemType: "user_input_request", item: #"{"questions":[{"question":"Which corner?"}]}"#)
        let r = try #require(try t3.pending().first)
        #expect(r.text == "Which corner?" && !r.canAnswer)
    }

    @Test func aRequestWithNoReadableCommandCannotBeAnswered() throws {
        let t3 = FakeT3()
        t3.add("r1", item: "{}")
        #expect(try t3.pending().first?.canAnswer == false)
    }

    @Test(arguments: ["file-change", "file-read", "permission", "mcp-elicitation", "something-new"])
    func otherKindsOpenInT3(kind: String) throws {
        let t3 = FakeT3()
        t3.add("r1", kind: kind)
        #expect(try t3.pending().first?.canAnswer == false)
    }

    @Test func requestsWhoseProviderIsGoneCannotBeAnswered() throws {
        let t3 = FakeT3()
        t3.add("r1", capability: "not_resumable")
        #expect(try t3.pending().first?.canAnswer == false)
    }

    @Test(arguments: [
        (#"{"prompt":"ls","options":[{"decision":"accept","label":"Yes"},{"decision":"decline","label":"No"}]}"#, true),
        (#"{"prompt":"ls","options":[{"decision":"acceptForSession","label":"Yes"},{"decision":"decline","label":"No"}]}"#, false),
        (#"{"prompt":"ls","options":[{"decision":"accept","label":"Yes","warning":"Careful"},{"decision":"decline","label":"No"}]}"#, false),
        (#"{"prompt":"ls","pushHooks":{"branch":"main","files":[],"commands":[]}}"#, false),
    ])
    func respectsTheChoicesT3Offers(item: String, answerable: Bool) throws {
        let t3 = FakeT3()
        t3.add("r1", item: item)
        #expect(try t3.pending().first?.canAnswer == answerable)
    }

    @Test func aMissingDatabaseOrChangedSchemaThrows() {
        #expect(throws: (any Error).self) { try RequestStore(path: "/nonexistent.sqlite").pending() }
        let t3 = FakeT3()
        t3.run("DROP TABLE orchestration_v2_projection_turn_items")
        #expect(throws: (any Error).self) { try t3.pending() }
    }
}

// MARK: - Display

@Suite struct DisplayTests {
    @Test func hiddenCharactersAreShown() {
        #expect(visible("rm \u{202E}x\u{200B}\u{1B}[0m") == "rm ⟨U+202E⟩x⟨U+200B⟩⟨U+001B⟩[0m")
        #expect(visible("a\n\tb é 🎉") == "a\n\tb é 🎉")
    }

    @Test(arguments: ["r\u{200D}m", "r\u{3164}m", "r\u{2800}m", "r\u{FE0F}m", "r\u{034F}m", "r\u{A0}m", "\u{202E}"])
    func noInvisibleCharacterSlipsThrough(text: String) { #expect(visible(text).contains("⟨U+")) }

    @Test(arguments: ["👨\u{200D}👩\u{200D}👧", "❤\u{FE0F}", "👍🏽"])
    func ordinaryEmojiStayReadable(text: String) { #expect(visible(text) == text) }

    /// A clock a little behind T3's must not show a negative time.
    @Test(arguments: [(-5, "under 1 min"), (59, "under 1 min"), (60, "1 min"), (1499, "24 min"), (3600, "1 hr"), (7500, "2 hr 5 min"), (93_600, "26 hr")])
    func timesAreShort(seconds: Int, text: String) {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(elapsed(since: now.addingTimeInterval(-Double(seconds)), now: now) == text)
    }

    @Test func onlyKnownTimesAreShown() {
        let now = Date(timeIntervalSince1970: 1_000_000), run = now.addingTimeInterval(-1440), asked = now.addingTimeInterval(-120)
        #expect(times(run: run, asked: asked, now: now) == "running 24 min · waiting 2 min")
        #expect(times(run: nil, asked: asked, now: now) == "waiting 2 min")
        #expect(times(run: run, asked: .distantPast, now: now) == "running 24 min")
        #expect(times(run: nil, asked: .distantPast, now: now) == "")
    }

    @Test func threadLinkEscapesTheThreadId() {
        #expect(threadLink(environment: "env", thread: "thread:x%3Ay/z")?.absoluteString
            == "t3code://threads/env/thread%3Ax%253Ay%2Fz")
    }
}

// MARK: - Which card is showing

@Suite struct QueueTests {
    private func req(_ id: String, text: String = "ls") -> ApprovalRequest {
        ApprovalRequest(id: id, threadId: "t", threadTitle: "T", projectTitle: "P", kind: "command",
                        text: text, reason: nil, session: nil, tool: nil, isShell: true, createdAt: t0, runStartedAt: nil, canAnswer: true)
    }
    private let t0 = Date(timeIntervalSince1970: 1000)

    @Test func reportsNewArrivalsOnce() {
        var q = CardQueue()
        let results = [["a"], ["a"], ["a", "b"], ["b"]].map { q.update($0.map { req($0) }, now: t0) }
        #expect(results == [true, false, true, false])
    }

    @Test func aNewRequestNeverReplacesTheOneBeingRead() {
        var q = CardQueue()
        _ = q.update([req("b")], now: t0)
        _ = q.update([req("a"), req("b")], now: t0)
        #expect(q.current?.id == "b" && q.position == 2)
    }

    @Test func clicksAreIgnoredJustAfterTheCardChanges() {
        var q = CardQueue()
        _ = q.update([req("a"), req("b")], now: t0)
        #expect(!q.acceptsClicks(at: t0.addingTimeInterval(0.2)))
        #expect(q.acceptsClicks(at: t0.addingTimeInterval(1)))
        let t1 = t0.addingTimeInterval(5)
        q.markAnswered("a", now: t1)
        #expect(q.current?.id == "b")
        #expect(!q.acceptsClicks(at: t1.addingTimeInterval(0.2)))
        #expect(q.acceptsClicks(at: t1.addingTimeInterval(1)))
    }

    @Test func clicksAreIgnoredJustAfterAHiddenCardComesBack() {
        var q = CardQueue()
        _ = q.update([req("a")], now: t0)
        let t1 = t0.addingTimeInterval(60)
        q.revealed(now: t1)
        #expect(!q.acceptsClicks(at: t1.addingTimeInterval(0.2)))
        #expect(q.acceptsClicks(at: t1.addingTimeInterval(1)))
    }

    @Test func clicksAreIgnoredJustAfterTheRequestItselfChanges() {
        var q = CardQueue()
        _ = q.update([req("a")], now: t0)
        let t1 = t0.addingTimeInterval(60)
        _ = q.update([req("a")], now: t1)
        #expect(q.acceptsClicks(at: t1))
        _ = q.update([req("a", text: "rm x")], now: t1)
        #expect(!q.acceptsClicks(at: t1.addingTimeInterval(0.2)))
        #expect(q.acceptsClicks(at: t1.addingTimeInterval(1)))
    }

    @Test func anAnsweredRequestStaysHiddenWhileT3CatchesUp() {
        var q = CardQueue()
        _ = q.update([req("a")], now: t0)
        q.markAnswered("a", now: t0)
        let isNew = q.update([req("a")], now: t0)
        #expect(!isNew && q.current == nil)
    }

    @Test func stepsThroughRequestsAndWraps() {
        var q = CardQueue()
        _ = q.update([req("a"), req("b")], now: t0)
        q.step(1, now: t0); #expect(q.current?.id == "b")
        q.step(1, now: t0); #expect(q.current?.id == "a")
        q.step(-1, now: t0); #expect(q.current?.id == "b")
    }
}

// MARK: - Finding T3

@Suite struct HomeTests {
    private func home(runtime: String?, cli: String? = nil) throws -> T3Home {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: "home-\(UUID().uuidString)")
        for folder in ["userdata", "bin"] { try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true) }
        try runtime?.write(to: root.appending(path: "userdata/server-runtime.json"), atomically: true, encoding: .utf8)
        if let cli {
            try cli.write(to: root.appending(path: "bin/t3"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "bin/t3").path)
        }
        return T3Home(root: root)
    }

    @Test func tellsAClosedT3FromOneItCannotFind() throws {
        let mine = #"{"pid":\#(getpid()),"port":1}"#
        #expect(try home(runtime: mine).status(appIsOpen: false) == .running)
        #expect(try home(runtime: nil).status(appIsOpen: false) == .closed)
        #expect(try home(runtime: nil).status(appIsOpen: true) == .lost)
        #expect(try home(runtime: #"{"process":1}"#).status(appIsOpen: true) == .lost)
        #expect(try home(runtime: #"{"pid":99999999,"port":1}"#).status(appIsOpen: true) == .lost)
        #expect(try home(runtime: #"{"pid":99999999,"port":1}"#).status(appIsOpen: false) == .closed)
    }

    @Test func aStuckT3CommandDoesNotLockTheCard() async throws {
        let client = AnswerClient(home: try home(runtime: #"{"pid":1,"port":9}"#, cli: "#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n"), timeout: .milliseconds(300))
        let start = Date.now
        await #expect(throws: AnswerError.noToken) { try await client.send(.decline, requestId: "r", threadId: "t") }
        #expect(Date.now.timeIntervalSince(start) < 5)
    }

    @Test func saysSoWhenNothingListens() async throws {
        let client = AnswerClient(home: try home(runtime: #"{"pid":1,"port":9}"#, cli: "#!/bin/sh\necho token\n"))
        await #expect(throws: AnswerError.unreachable) { try await client.send(.decline, requestId: "r", threadId: "t") }
    }
}

// MARK: - Talking to T3

@Suite struct WireTests {
    @Test func encodesAnAnswer() throws {
        let data = try Wire.answer(requestId: "r", threadId: "t", decision: .decline, commandId: "c")
        #expect(data.last == UInt8(ascii: "\n"))
        let o = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(o["_tag"] as? String == "Request" && o["tag"] as? String == "orchestration.dispatchCommand")
        let expected = ["type": "runtime-request.respond", "commandId": "c", "threadId": "t", "requestId": "r", "decision": "decline"]
        #expect(o["payload"] as? [String: String] == expected)
    }

    @Test func readsReplies() {
        #expect(Wire.reply(#"{"_tag":"Exit","requestId":"1","exit":{"_tag":"Success","value":{"sequence":1}}}"#) == .success)
        #expect(Wire.reply(#"{"_tag":"Exit","requestId":"1","exit":{"_tag":"Failure","cause":[{"_tag":"Fail","error":{"message":"Runtime request x is resolved."}}]}}"#)
            == .failure("Runtime request x is resolved."))
        #expect(Wire.reply(#"{"_tag":"Defect","defect":"boom"}"#) == .failure("T3 Code could not handle the answer."))
        #expect(Wire.reply(#"{"_tag":"Pong"}"#) == nil)
        #expect(Wire.reply("{\"_tag\":\"Pong\"}\n{\"_tag\":\"Exit\",\"requestId\":\"1\",\"exit\":{\"_tag\":\"Success\"}}\n") == .success)
        #expect(Wire.reply("not json") == nil)
    }

    /// Opt-in: T3_LIVE_RESOLVED="<threadId>|<requestId>" of an already resolved request.
    /// Exercises the token, handshake and reply against the running T3 without changing anything.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["T3_LIVE_RESOLVED"] != nil))
    func liveT3SaysAResolvedRequestIsResolved() async throws {
        let ids = ProcessInfo.processInfo.environment["T3_LIVE_RESOLVED"]!.split(separator: "|").map(String.init)
        await #expect { try await AnswerClient(home: T3Home()).send(.decline, requestId: ids[1], threadId: ids[0]) }
            throws: { ($0 as? AnswerError) == .alreadyAnswered }
    }
}
