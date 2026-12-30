import AppKit
import ApprovalsCore

@MainActor @Observable final class CardModel {
    private(set) var queue = CardQueue()
    private(set) var clickable = false
    private(set) var sending = false
    private(set) var answerError: String?
    private(set) var readError: String?
    /// What the current request does, in words. Nil until worked out.
    private(set) var explanation: Explanation?
    /// How far the thread's plan has got. Nil when it isn't working from one.
    private(set) var progress: PlanProgress?
    private(set) var hidden = false

    var isVisible: Bool { !hidden && (queue.current != nil || readError != nil) }

    private let home = T3Home()
    private let client: AnswerClient
    private var failures = 0
    private var lost = 0
    private var explaining: Task<Void, Never>?
    private var tracking: Task<Void, Never>?

    init() { client = AnswerClient(home: home) }

    func run() async {
        let store = RequestStore(path: home.database)
        while !Task.isCancelled {
            let open = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.t3tools.t3code").isEmpty
            let status = home.status(appIsOpen: open)
            // T3 needs a moment to start, so only speak up when it stays lost.
            lost = status == .lost ? lost + 1 : 0
            if status != .closed {
                let result = await Task.detached { Result { try store.pending() } }.value
                switch result {
                case .success(let pending):
                    failures = 0
                    report(lost >= 15 ? "Can't find T3 Code's connection. It may have been updated. Check T3 Code for anything waiting." : nil)
                    change { $0.update(pending, now: .now) }
                case .failure(let error):
                    // One busy moment is normal. Several in a row means T3 changed.
                    failures += 1
                    if failures == 5 { NSLog("T3 Approvals cannot read requests: \(error.localizedDescription)") }
                    if failures >= 5 { report("Can't read requests from T3 Code. It may have been updated. Check T3 Code for anything waiting.") }
                }
            } else {
                failures = 0
                report(nil)
                change { $0.update([], now: .now) }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func report(_ problem: String?) {
        guard problem != readError else { return }
        readError = problem
        if problem != nil { show() }
    }

    func hide() { hidden = true }
    func show() {
        guard hidden else { return }
        hidden = false
        queue.revealed(now: .now)
        settle()
    }

    /// Whether the card may offer Allow and Deny for what it shows.
    func offersAnswer(_ request: ApprovalRequest) -> Bool { request.canAnswer && explanation?.isShell == true }

    func step(_ by: Int) { change { $0.step(by, now: .now); return false } }

    func answer(_ decision: Decision, _ request: ApprovalRequest) {
        guard !sending, offersAnswer(request), request == queue.current, queue.acceptsClicks(at: .now) else { return }
        sending = true
        answerError = nil
        Task {
            do {
                try await client.send(decision, requestId: request.id, threadId: request.threadId)
                change { $0.markAnswered(request.id, now: .now); return false }
            } catch {
                if queue.current?.id == request.id { answerError = error.localizedDescription }
            }
            sending = false
        }
    }

    func openInT3() {
        guard let request = queue.current, let environment = home.environmentId,
              let link = threadLink(environment: environment, thread: request.threadId) else {
            NSWorkspace.shared.open(URL(string: "t3code://")!)
            return
        }
        NSWorkspace.shared.open(link)
    }

    private func change(_ body: (inout CardQueue) -> Bool) {
        let before = queue.current
        var next = queue
        let hasNew = body(&next)
        if next != queue { queue = next }
        if hasNew {
            show()
            NSSound(named: "Glass")?.play()
        }
        if queue.current != before {
            answerError = nil
            explanation = nil
            progress = nil
            explaining?.cancel()
            explaining = queue.current.map { request in Task { await explain(request) } }
            tracking?.cancel()
            tracking = queue.current?.plan.map { plan in Task { await track(plan) } }
            settle()
        }
    }

    private func settle() {
        clickable = false
        Task {
            try? await Task.sleep(for: .seconds(CardQueue.settleTime))
            clickable = queue.acceptsClicks(at: .now)
        }
    }

    /// Kept apart from the explanation, so a slow plan file never holds up the buttons.
    private func track(_ plan: String) async {
        while !Task.isCancelled {
            let found = await Task.detached { PlanProgress(file: plan) }.value
            guard !Task.isCancelled else { return }
            if found != progress {
                let moves = (found == nil) != (progress == nil)
                progress = found
                // The bar coming or going moves the buttons.
                if moves { queue.revealed(now: .now); settle() }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Keeps the explanation true while the card waits, as files can appear or go meanwhile.
    private func explain(_ request: ApprovalRequest) async {
        var call: Transcript.Call?, tries = 0
        while !Task.isCancelled {
            // The agent's log can land just after the request does.
            if call == nil, tries < 5 {
                tries += 1
                call = await Task.detached { Transcript().call(for: request) }.value
            }
            let found = await Task.detached { [call] in Explanation(request, call: call) }.value
            guard !Task.isCancelled, let found else { return }
            if found != explanation {
                explanation = found
                // New text moves the buttons, so a click already on its way must not count.
                queue.revealed(now: .now)
                settle()
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
