// MARK: - 功能模块：采样调度与节能
// 职责：按窗口可见、任务活动、异常状态及系统睡眠/锁屏调整采样频率。
// 主要入口：AppRefreshScheduler.start / stop / reconsider
// 数据与边界：只拥有采样计时器；输入监听与 Token 记账仍由原服务负责，睡眠唤醒后补刷新。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import AppKit
import CoreGraphics

/// Owns sampling timers only. Input listeners and token accounting stay in their existing services.
final class AppRefreshScheduler {
    private enum Stream: CaseIterable {
        case system, tokens
    }

    private let isDashboardVisible: () -> Bool
    private let hasActiveTasks: () -> Bool
    private let hasSystemAlert: () -> Bool
    private let hasChargingDevice: () -> Bool
    private let refreshBattery: () -> Void
    private let refreshSystem: () -> Void
    private let refreshTokens: () -> Void
    private var timers: [Stream: Timer] = [:]
    private var intervals: [Stream: TimeInterval] = [:]
    private var removeObservers: [() -> Void] = []
    private var running = false
    private var evaluationQueued = false
    private var wasVisible = false
    private var wasSuspended = false
    private var wasSystemSleeping = false
    private var systemSleeping = false
    private var screenSleeping = false
    private var sessionInactive = false
    private var screenLocked = false

    var isSystemSleeping: Bool { systemSleeping }

    var isSuspended: Bool {
        systemSleeping || screenSleeping || sessionInactive || screenLocked
    }

    init(isDashboardVisible: @escaping () -> Bool,
         hasActiveTasks: @escaping () -> Bool,
         hasSystemAlert: @escaping () -> Bool,
         refreshBattery: @escaping () -> Void,
         refreshSystem: @escaping () -> Void,
         refreshTokens: @escaping () -> Void,
         hasChargingDevice: @escaping () -> Bool = { false }) {
        self.isDashboardVisible = isDashboardVisible
        self.hasActiveTasks = hasActiveTasks
        self.hasSystemAlert = hasSystemAlert
        self.refreshBattery = refreshBattery
        self.refreshSystem = refreshSystem
        self.refreshTokens = refreshTokens
        self.hasChargingDevice = hasChargingDevice
    }

    func start() {
        guard !running else { return }
        running = true
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        screenLocked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        screenSleeping = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { $0.systemSleeping = true }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.systemSleeping = false }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.screenSleeping = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.screenSleeping = false }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.screenLocked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.screenLocked = false }
        for name in [NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.queueVisibilityUpdate()
            }
            removeObservers.append { NotificationCenter.default.removeObserver(token) }
        }
        wasVisible = isDashboardVisible()
        wasSuspended = isSuspended
        wasSystemSleeping = systemSleeping
        reconsider()
    }

    func stop() {
        running = false
        invalidateTimers()
        removeObservers.forEach { $0() }
        removeObservers.removeAll()
    }

    deinit {
        timers.values.forEach { $0.invalidate() }
        removeObservers.forEach { $0() }
    }

    /// Called after a sample as well as on window/session transitions.
    func reconsider() {
        guard running else { return }
        let visible = !NSApp.isHidden && isDashboardVisible()
        let suspended = isSuspended
        let sleeping = systemSleeping
        let refreshDisplayNow = !suspended && (wasSuspended || (visible && !wasVisible))
        let refreshTokensNow = !sleeping && wasSystemSleeping
        wasVisible = visible
        wasSuspended = suspended
        wasSystemSleeping = sleeping

        if sleeping {
            invalidateTimers()
            return
        }

        let desired: [Stream: TimeInterval?] = [
            .system: suspended ? nil : (visible || hasSystemAlert() ? RuntimePolicy.systemRefreshInterval : 30),
            .tokens: visible || hasActiveTasks() ? RuntimePolicy.tokenRefreshInterval : 30,
        ]
        for stream in Stream.allCases {
            guard let desiredInterval = desired[stream] else { continue }
            guard let interval = desiredInterval else {
                timers[stream]?.invalidate()
                timers.removeValue(forKey: stream)
                intervals.removeValue(forKey: stream)
                continue
            }
            guard intervals[stream] != interval else { continue }
            timers[stream]?.invalidate()
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                guard let self, self.running, !self.isStreamPaused(stream) else { return }
                self.sample(stream)
                self.reconsider()
            }
            timer.tolerance = min(5, interval * 0.15)
            timers[stream] = timer
            intervals[stream] = interval
            RunLoop.main.add(timer, forMode: .common)
        }
        if refreshDisplayNow {
            // Existing per-service in-flight guards coalesce concurrent refresh requests.
            sample(.system)
            sample(.tokens)
        } else if refreshTokensNow {
            sample(.tokens)
        }
    }

    private func isStreamPaused(_ stream: Stream) -> Bool {
        switch stream {
        case .system: return isSuspended
        case .tokens: return systemSleeping
        }
    }

    private func sample(_ stream: Stream) {
        switch stream {
        case .system: refreshSystem()
        case .tokens: refreshTokens()
        }
    }

    private func invalidateTimers() {
        timers.values.forEach { $0.invalidate() }
        timers.removeAll()
        intervals.removeAll()
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         change: @escaping (AppRefreshScheduler) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            change(self)
            self.reconsider()
        }
        removeObservers.append { center.removeObserver(token) }
    }

    private func queueVisibilityUpdate() {
        guard running, !evaluationQueued else { return }
        evaluationQueued = true
        // willClose arrives before isVisible changes; inspect on the next main-loop turn.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.evaluationQueued = false
            self.reconsider()
        }
    }
}
