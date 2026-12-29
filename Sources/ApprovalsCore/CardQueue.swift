import Foundation

/// Decides which request the card shows and when its buttons may be clicked.
public struct CardQueue: Equatable {
    public private(set) var requests: [ApprovalRequest] = []
    private var seen: Set<String> = []
    private var answered: Set<String> = []
    private var currentId: String?
    private var shownAt = Date.distantPast

    public init() {}

    public var current: ApprovalRequest? { requests.first { $0.id == currentId } }
    public var position: Int { (requests.firstIndex { $0.id == currentId } ?? -1) + 1 }

    /// Returns true when something not seen before has arrived.
    public mutating func update(_ pending: [ApprovalRequest], now: Date) -> Bool {
        let ids = Set(pending.map(\.id))
        let hasNew = !ids.subtracting(seen).isEmpty
        seen = ids
        answered.formIntersection(ids)
        let before = current
        requests = pending.filter { !answered.contains($0.id) }
        if current == nil { show(requests.first?.id, now) }
        else if current != before { shownAt = now }
        return hasNew
    }

    public mutating func markAnswered(_ id: String, now: Date) {
        answered.insert(id)
        requests.removeAll { $0.id == id }
        if current == nil { show(requests.first?.id, now) }
    }

    public mutating func step(_ by: Int, now: Date) {
        guard requests.count > 1 else { return }
        show(requests[(position - 1 + by + requests.count) % requests.count].id, now)
    }

    /// The card came back after being hidden, or its text changed, so what it shows may never have been seen.
    public mutating func revealed(now: Date) { shownAt = now }

    /// A click just after the card changed was meant for whatever was there before.
    public func acceptsClicks(at now: Date) -> Bool { now.timeIntervalSince(shownAt) >= Self.settleTime }
    public static let settleTime: TimeInterval = 0.7

    private mutating func show(_ id: String?, _ now: Date) {
        currentId = id
        shownAt = now
    }
}
