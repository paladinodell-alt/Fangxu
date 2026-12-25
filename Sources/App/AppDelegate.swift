// MARK: - 功能模块：应用生命周期与领域协调器装配
// 职责：薄启动器，负责生命周期转发、四个领域 Coordinator 装配与 IslandKit 桥接路由。
// 主要入口：AppDelegate.applicationDidFinishLaunching / applicationWillTerminate
// 数据与边界：具体采样、状态机与指令逻辑分别归属 Device / Telemetry / Usage / Personal 四个 Coordinator。
// 维护索引：../../docs/功能索引.md

import AppKit
import IslandKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let runtimeLog = RuntimeLogStore()
    private let islandHost = HostBridge()

    private lazy var telemetry = TelemetryCoordinator(runtimeLog: runtimeLog)
    private lazy var usage = UsageCoordinator()
    private lazy var personal = PersonalCoordinator()
    private lazy var snapshotAssembler = SnapshotAssembler(
        telemetry: telemetry,
        usage: usage,
        personal: personal
    )

    @MainActor private lazy var platformAccess = DeepSeekAccess(
        onAPIKeySaved: { [weak self] in
            self?.usage.clearDeepSeekBalanceFailureAndFlush()
        }
    )

    private var refreshScheduler: AppRefreshScheduler?

    private lazy var snapshotPublisher: SnapshotPublisher<HostSnapshot> = SnapshotPublisher(
        snapshot: { [weak self] in
            guard let self else { return HostSnapshot(storeDigest: HostStoreDigest(), rawPayload: [:]) }
            return MainActor.assumeIsolated { self.snapshotAssembler.assembleHostSnapshot() }
        },
        isEmpty: { $0.isEmpty },
        deliver: { [weak self] snapshot in self?.islandHost.consume(snapshot) }
    )

    // MARK: - 应用生命周期

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        islandHost.showPanel()
        return true
    }

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        if !ApplicationIdentity.isDiagnosticLaunch { AgentCollectionPolicy.shared.prepareForCollection() }
        wireCoordinators()
        if !ApplicationIdentity.isDiagnosticLaunch { platformAccess.start() }
        NSApp.appearance = AppTheme.appearance
        runtimeLog.append("\(ProductPresentation.displayName) 已启动（\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-")）")
        // Identity migration is an explicit offline operation before
        // startup; never silently import an older product's defaults.
        if !ApplicationIdentity.isDiagnosticLaunch { AppTheme.startAutomaticSwitching() }

        usage.start()

        personal.start()
        // The settings switch uses SMAppService; no parallel legacy agent.

        if !ApplicationIdentity.isDiagnosticLaunch {
            startIslandHost(notification)
        }

        telemetry.refreshTemperature()
        // 首次采样建立 CPU 累计计数基线；短延迟后补采一次以立即显示占用率。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.telemetry.refreshTemperature()
        }

        let scheduler = AppRefreshScheduler(
            isDashboardVisible: { [weak self] in self?.islandHost.needsLiveRefresh == true },
            hasActiveTasks: { [weak self] in self?.usage.hasActiveTasks == true },
            hasSystemAlert: { [weak self] in self?.telemetry.hasSystemAlert == true },
            refreshBattery: {},
            refreshSystem: { [weak self] in self?.telemetry.refreshTemperature() },
            refreshTokens: { [weak self] in self?.usage.refreshScheduled() },
            hasChargingDevice: { false }
        )
        refreshScheduler = scheduler
        scheduler.start()

        usage.initialRefresh()

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(workspaceDidWake), name: NSWorkspace.didWakeNotification, object: nil
        )
    }

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !ApplicationIdentity.isDiagnosticLaunch else { return .terminateNow }
        if islandHost.prepareNotesForTermination() { return .terminateNow }
        waitForNoteSaveBeforeExit(sender, deadline: Date().addingTimeInterval(12))
        return .terminateLater
    }

    @MainActor private func waitForNoteSaveBeforeExit(_ sender: NSApplication, deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { sender.reply(toApplicationShouldTerminate: false); return }
            if self.islandHost.prepareNotesForTermination() {
                sender.reply(toApplicationShouldTerminate: true)
            } else if self.islandHost.notesTerminationError != nil || Date() >= deadline {
                // Do not exit with an unacknowledged draft. The user can retry or explicitly discard it in Notes.
                sender.reply(toApplicationShouldTerminate: false)
                let alert = NSAlert()
                alert.messageText = "便签尚未保存，已取消退出"
                alert.informativeText = self.islandHost.notesTerminationError ?? "尚未收到写入回执。请在便签页重试，或确认放弃草稿后再退出。"
                alert.addButton(withTitle: "知道了")
                alert.runModal()
            } else {
                self.waitForNoteSaveBeforeExit(sender, deadline: deadline)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        snapshotPublisher.hide()
        if !ApplicationIdentity.isDiagnosticLaunch {
            islandHost.stop(notification)
        }
        runtimeLog.append("App 正在退出，释放监测资源")
        refreshScheduler?.stop()
        personal.stop()
        usage.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 协调器装配与路由

    private func wireCoordinators() {
        let isSuspended: () -> Bool = { [weak self] in self?.refreshScheduler?.isSuspended == true }
        let isSleeping: () -> Bool = { [weak self] in self?.refreshScheduler?.isSystemSleeping == true }
        let isDockVisible: () -> Bool = { [weak self] in self?.snapshotPublisher.isVisible == true }
        let reconsider: () -> Void = { [weak self] in self?.refreshScheduler?.reconsider() }
        let flushDock: () -> Void = { [weak self] in
            self?.snapshotPublisher.flush()
        }

        telemetry.isSystemSuspended = isSuspended
        telemetry.isDockVisible = isDockVisible
        telemetry.onScheduleReconsider = reconsider
        telemetry.onFlushDock = flushDock

        usage.isSystemSleeping = isSleeping
        usage.isDockVisible = isDockVisible
        usage.isAntigravityQuotaPageVisible = { [weak self] in self?.islandHost.isAntigravityQuotaPageVisible == true }
        usage.onScheduleReconsider = reconsider
        usage.onFlushDock = flushDock
        usage.onQuotaRepair = { [weak self] report in
            Task { @MainActor in self?.islandHost.publishQuotaRepair(report) }
        }
        personal.onNoteReminder = { [weak self] in
            _ = self?.islandHost.presentNoteReminder(title: "便签提醒", detail: "还有待处理便签或例行事项。")
        }

        personal.onFlushDock = flushDock
    }

    @MainActor private func startIslandHost(_ notification: Notification) {
        islandHost.start(
            notification,
            previewOnly: false,
            refresh: { [weak self] in self?.usage.refreshAllManual() },
            device: { [weak self] command in
                self?.dispatchDockCommand(command)
                self?.snapshotPublisher.flush()
            },
            notes: { [weak self] command in
                self?.personal.applyNotesCommand(command)
            }
        )
        snapshotPublisher.pollSources = { [weak self] in
            guard let self else { return }
            let now = Date()
            let sleeping = self.refreshScheduler?.isSystemSleeping == true
            self.usage.pollSources(now: now)
            self.personal.pollSources(isSleeping: sleeping, remindersSuspended: self.refreshScheduler?.isSuspended ?? true)
        }
        snapshotPublisher.needsLiveRefresh = { [weak self] in
            guard let self else { return false }
            return self.islandHost.needsLiveRefresh
                || self.usage.hasActiveTasks
        }
        snapshotPublisher.show()
    }

    @MainActor private func dispatchDockCommand(_ command: DockCommand) {
        switch command {
        case .editCountdown:
            personal.editCountdownTarget()
        case .refreshOfficial:
            usage.refreshDeepSeekBalanceIfNeeded(now:Date(), force:true)
        case .quotaRepair(let mode):
            usage.checkQuota(mode)
        case .prepareAntigravityQuotaSetup:
            usage.prepareQuotaSetup()
        case .prepareCodexQuotaSetup:
            usage.prepareCodexQuotaSetup()
        case .toggleTheme:
            AppTheme.setMode(AppTheme.isDay ? .night : .day)
        case .openUsage:
            if let url = URL(string: "https://chatgpt.com/codex/settings/usage") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc private func workspaceDidWake() {
        runtimeLog.append("电脑已唤醒，准备刷新系统状态")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.telemetry.refreshTemperature()
        }
    }



}
