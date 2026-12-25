import Foundation

/// Coalesces UI refreshes separately from periodic source polling.
final class SnapshotPublisher<Payload> {
    private let snapshot: () -> Payload
    private let isEmpty: (Payload) -> Bool
    private let deliver: (Payload) -> Void
    var needsLiveRefresh: () -> Bool = { true }
    var pollSources: () -> Void = {}
    private var timer: Timer?
    private var pendingFlush: DispatchWorkItem?
    private let minimumInterval: TimeInterval = 0.15
    private var lastFlushAt: TimeInterval = 0

    private(set) var isVisible = false

    init(
        snapshot: @escaping () -> Payload,
        isEmpty: @escaping (Payload) -> Bool,
        deliver: @escaping (Payload) -> Void
    ) {
        self.snapshot = snapshot
        self.isEmpty = isEmpty
        self.deliver = deliver
    }

    convenience init(
        snapshot: @escaping () -> [String: Any],
        deliver: @escaping ([String: Any]) -> Void
    ) where Payload == [String: Any] {
        self.init(snapshot: snapshot, isEmpty: { $0.isEmpty }, deliver: deliver)
    }

    deinit {
        hide()
    }

    func show() {
        guard !isVisible else { return }
        isVisible = true
        pollSources()
        flushNow()
        let timer = Timer(timeInterval: 4.0, repeats: true) { [weak self] _ in
            guard let self, self.isVisible else { return }
            self.pollSources()
            let age = ProcessInfo.processInfo.systemUptime - self.lastFlushAt
            if age >= (self.needsLiveRefresh() ? self.minimumInterval : 6) { self.flushNow() }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func hide() {
        isVisible = false
        pendingFlush?.cancel()
        pendingFlush = nil
        timer?.invalidate()
        timer = nil
    }

    func flush() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.flush() }
            return
        }
        guard isVisible else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - lastFlushAt
        if elapsed >= minimumInterval {
            flushNow()
            return
        }
        guard pendingFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingFlush = nil
            self?.flushNow()
        }
        pendingFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, minimumInterval - elapsed), execute: work)
    }

    private func flushNow() {
        guard isVisible else { return }
        // A periodic delivery also satisfies any pending interactive request.
        pendingFlush?.cancel()
        pendingFlush = nil
        lastFlushAt = ProcessInfo.processInfo.systemUptime
        let payload = autoreleasepool { snapshot() }
        guard !isEmpty(payload) else { return }
        deliver(payload)
    }
}
