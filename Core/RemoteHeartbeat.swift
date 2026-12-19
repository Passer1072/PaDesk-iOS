/// Echoes may arrive after a newer ping. Keep only the probes actually
/// sent on this route and accept each at most once within the live window.
struct RemoteHeartbeat {
    static let timeout = 10_000
    private var pending: [Int] = []
    private(set) var lastSent: Int?

    func isDue(_ now: Int) -> Bool {
        guard let lastSent else { return true }
        return now - lastSent >= 2_000
    }

    mutating func sent(_ now: Int) {
        guard isDue(now) else { return }
        pending.removeAll { now - $0 > Self.timeout }
        pending.append(now)
        lastSent = now
    }

    mutating func acknowledge(_ echo: Int, now: Int) -> Int? {
        guard let index = pending.firstIndex(of: echo), now >= echo else { return nil }
        pending.remove(at: index)
        guard now - echo <= Self.timeout else { return nil }
        return max(1, now - echo)
    }
}
