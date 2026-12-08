struct CaptionRevisionWindow {
    private var firstRevision: ContinuousClock.Instant?
    private(set) var deadline: ContinuousClock.Instant?

    mutating func deferRevision(at now: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let start = firstRevision ?? now
        firstRevision = start
        let nextDeadline = min(now + .milliseconds(150), start + .milliseconds(250))
        deadline = nextDeadline
        return nextDeadline
    }

    mutating func reset() {
        firstRevision = nil
        deadline = nil
    }
}

enum CaptionTextTransition {
    static func shouldFade(from previous: String, to current: String, finalized: Bool) -> Bool {
        !current.isEmpty && current != previous && (previous.isEmpty || finalized || !current.hasPrefix(previous))
    }
}
