import Foundation

public enum Decision: String, Sendable { case accept, decline }

public enum AnswerError: LocalizedError, Equatable {
    case alreadyAnswered, unauthorized, incompatible, unreachable, noReply, noToken, refused(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyAnswered: "This was already answered in T3 Code."
        case .unauthorized: "T3 Code refused the connection. Answer in T3 Code instead."
        case .incompatible: "T3 Code was updated and this card no longer matches it. Answer in T3 Code instead."
        case .unreachable: "Can't connect to T3 Code. Answer there instead."
        case .noReply: "T3 Code didn't confirm. Check the thread before trying again."
        case .noToken: "Couldn't get access from T3 Code. Answer there instead."
        case .refused(let message): message
        }
    }
}

/// Where T3 keeps its state on this Mac.
public struct T3Home: Sendable {
    /// T3CODE_HOME is T3's own setting. It also lets this app run against a dummy folder.
    let root: URL
    public init(root: URL? = nil) {
        self.root = root ?? ProcessInfo.processInfo.environment["T3CODE_HOME"].map { URL(filePath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".t3")
    }

    public var database: String { root.appending(path: "userdata/statev2.sqlite").path }
    public var environmentId: String? {
        (try? String(contentsOf: root.appending(path: "userdata/environment-id"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var cli: URL { root.appending(path: "bin/t3") }

    private var runtime: [String: Any]? {
        guard let data = try? Data(contentsOf: root.appending(path: "userdata/server-runtime.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
    /// Read every time: the port can change when T3 restarts.
    var port: Int? { runtime?["port"] as? Int }

    public enum Status: Sendable { case running, closed, lost }
    /// Lost means T3's window is open but its server can't be found, which must not look like "nothing waiting".
    public func status(appIsOpen: Bool) -> Status {
        if let pid = runtime?["pid"] as? Int32, port != nil, kill(pid, 0) == 0 { return .running }
        return appIsOpen ? .lost : .closed
    }
}

enum Wire {
    enum Reply: Equatable { case success, failure(String) }

    static func answer(requestId: String, threadId: String, decision: Decision, commandId: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "_tag": "Request", "id": "1", "tag": "orchestration.dispatchCommand", "headers": [],
            "payload": ["type": "runtime-request.respond", "commandId": commandId, "threadId": threadId,
                        "requestId": requestId, "decision": decision.rawValue],
        ] as [String: Any]) + Data("\n".utf8)
    }

    /// Nil when the frame holds no final reply, such as a keepalive.
    static func reply(_ frame: String) -> Reply? {
        for line in frame.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            switch o["_tag"] as? String {
            case "Exit":
                let exit = o["exit"] as? [String: Any]
                if exit?["_tag"] as? String == "Success" { return .success }
                let error = (exit?["cause"] as? [[String: Any]])?.first?["error"] as? [String: Any]
                return .failure(error?["message"] as? String ?? "T3 Code refused the answer.")
            case "Defect", "ClientProtocolError":
                return .failure("T3 Code could not handle the answer.")
            default: continue
            }
        }
        return nil
    }
}

public actor AnswerClient {
    private let home: T3Home
    private var token: String?
    private let timeout: Duration
    public init(home: T3Home, timeout: Duration = .seconds(10)) { self.home = home; self.timeout = timeout }

    public func send(_ decision: Decision, requestId: String, threadId: String) async throws {
        let frame = try Wire.answer(requestId: requestId, threadId: threadId, decision: decision, commandId: UUID().uuidString)
        do {
            try await exchange(frame)
        } catch AnswerError.unauthorized where token != nil {
            // The handshake was refused, so nothing was sent and one retry is safe.
            token = nil
            try await exchange(frame)
        }
    }

    private func exchange(_ frame: Data) async throws {
        guard let port = home.port, let url = URL(string: "ws://127.0.0.1:\(port)/ws?orchestrationProtocol=2") else {
            throw AnswerError.unreachable
        }
        if token == nil { token = try await mintToken() }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token!)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.resume()
        let timer = Task { [timeout] in try await Task.sleep(for: timeout); socket.cancel() }
        defer { timer.cancel(); socket.cancel(with: .normalClosure, reason: nil) }

        do {
            try await socket.send(.string(String(decoding: frame, as: UTF8.self)))
            while true {
                let text = switch try await socket.receive() {
                case .string(let s): s
                case .data(let d): String(decoding: d, as: UTF8.self)
                @unknown default: ""
                }
                switch Wire.reply(text) {
                case .success: return
                case .failure(let message):
                    throw message.hasSuffix(" is resolved.") ? AnswerError.alreadyAnswered : .refused(message)
                case nil: continue
                }
            }
        } catch let error as AnswerError {
            throw error
        } catch {
            switch (socket.response as? HTTPURLResponse)?.statusCode {
            case 401, 403: throw AnswerError.unauthorized
            case 426: throw AnswerError.incompatible
            // Connected, so the answer may have arrived even though no reply did.
            case 101: throw AnswerError.noReply
            default: throw AnswerError.unreachable
            }
        }
    }

    /// Asks for one T3 permission, the one that answering needs. It allows more than answering.
    /// The token lives in memory and lasts a day.
    private func mintToken() async throws -> String {
        let process = Process()
        process.executableURL = home.cli
        process.arguments = ["auth", "session", "issue", "--scope", "orchestration:operate",
                             "--ttl", "1d", "--label", "T3 Approvals card", "--token-only"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw AnswerError.noToken }
        let killer = Task { [timeout] in try await Task.sleep(for: timeout); kill(process.processIdentifier, SIGKILL) }
        defer { killer.cancel() }
        let data = await Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
        process.waitUntilExit()
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, !token.isEmpty else { throw AnswerError.noToken }
        return token
    }
}
