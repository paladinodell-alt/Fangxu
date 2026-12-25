import AppKit
import Foundation
import IslandKit

/// 负责 Codex、Antigravity、DeepSeek 云端用量与额度。
final class UsageCoordinator {
    private let collection = AgentCollectionPolicy.shared
    let codexTokenMonitor = CodexTokenMonitor()
    let codexDailyTrendStore = CodexDailyTrendStore()
    func codexRecordedDays(now: Date) -> [String:Int64] {
        codexDailyTrendStore.recordedDays(scopedTotals:codexTokenMonitor.recordedScopedDailyTokens,now:now)
    }
    let codexProfiles = CodexProfileMenuController(collectionAuthorization: {
        let policy = AgentCollectionPolicy.shared
        guard let permit = policy.permit(.codex) else { return nil }
        return { policy.permits(permit) }
    })
    let antigravityQuota = AntigravityQuotaCoordinator(collectionAuthorization: {
        let policy = AgentCollectionPolicy.shared
        guard let permit = policy.permit(.antigravity) else { return nil }
        return { policy.permits(permit) }
    })

    private let tokenQueue = DispatchQueue(label: "com.codex.x100.token-refresh", qos: .utility)
    private let deepSeekQueue = DispatchQueue(label: "app.usage.deepseek", qos: .utility)
    var isSystemSleeping: () -> Bool = { false }
    var isDockVisible: () -> Bool = { false }
    var isAntigravityQuotaPageVisible: () -> Bool = { false }
    var onScheduleReconsider: () -> Void = {}
    var onFlushDock: () -> Void = {}

    private(set) var latestCodexTokenSnapshot: CodexTokenSnapshot?
    private var isReadingCodexTokens = false

    private(set) var deepSeekUsage: DeepSeekTokenUsageSnapshot?
    private var isRefreshingDeepSeekBalance = false
    private var deepSeekBalanceTask: URLSessionDataTask?
    private var deepSeekBalanceLastAttempt = Date.distantPast
    private(set) var deepSeekBalanceRefreshFailed = false
    private var deepSeekRefreshInFlight = false
    private var deepSeekRequestedAt: TimeInterval?

    private(set) var harnessRecent: [[Double]] = []
    private(set) var harnessOutputRecent: [[Double]] = []
    private(set) var harnessActivity: [Date] = []
    private(set) var harnessUsage: (total: Int64, today: Int64, count: Int)?
    private(set) var harnessTodayRecorded = false
    private(set) var harnessDayKey: String?


    private var deepSeekUsageObserver: NSObjectProtocol?
    private var antigravityUsageObserver: NSObjectProtocol?
    private var collectionObserver: NSObjectProtocol?
    private var observedCollection: [AgentCollectionSource:AgentCollectionPermit] = [:]
    private var lastHistoryDay: Date?
    private(set) var antigravityLivePermit: AgentCollectionPermit?

    private(set) var quotaRepairReport = QuotaRepairReport()
    var onQuotaRepair: ((QuotaRepairReport) -> Void)?
    private var repairStartedAt: Date?

    // A user-initiated, bounded verification; no new polling task or trust writes.
    @MainActor func checkQuota(_ mode: QuotaRepairMode) {
        guard !quotaRepairReport.isChecking else { return }
        let started = Date()
        repairStartedAt = started
        let codexEnabled = collection.isEnabled(.codex)
        let antigravityEnabled = collection.isEnabled(.antigravity)
        quotaRepairReport = QuotaRepairReport(
            codex: codexEnabled ? .init(.checking, detail: "正在通过官方接口查询") : .init(.idle, detail: "智能体已关闭；启用后再检查"),
            antigravity: antigravityEnabled ? .init(.checking, detail: "正在通过官方 CLI 查询") : .init(.idle, detail: "智能体已关闭；启用后再检查"),
            mode: mode)
        onQuotaRepair?(quotaRepairReport)
        if let permit = collection.permit(.codex) { codexProfiles.refreshUsage(force: true) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.repairStartedAt == started else { return }
                guard self.collection.permits(permit) else {
                    self.quotaRepairReport.codex = .init(.idle, detail: "智能体已关闭；启用后再检查")
                    self.onQuotaRepair?(self.quotaRepairReport)
                    return
                }
                let verified = self.codexProfiles.verifiedCurrentUsage
                if let verified, self.codexProfiles.usageErrorText == nil,
                   let confirmed = self.codexProfiles.lastVerifiedQuotaRefreshAt, confirmed >= started {
                    self.quotaRepairReport.codex = .init(.healthy, detail: "读取正常", verifiedAt: verified.updatedAt)
                } else {
                    self.quotaRepairReport.codex = .init(self.codexProfiles.lastUsageNeedsSignIn ? .signInRequired : .failed,
                        detail: self.codexProfiles.usageErrorText ?? "本次未取得新的有效官方额度，请重试")
                }
                self.onQuotaRepair?(self.quotaRepairReport)
            }
        } }
        if let permit = collection.permit(.antigravity) { antigravityQuota.refresh(force: true, createWorkspace: mode == .match) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.repairStartedAt == started else { return }
                if self.collection.permits(permit) { self.applyAntigravityRepairResult(result) }
                else { self.quotaRepairReport.antigravity = .init(.idle, detail: "接入状态已改变，请重新检查") }
                self.onQuotaRepair?(self.quotaRepairReport)
            }
        } }
    }

    @MainActor private func applyAntigravityRepairResult(_ result: Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError>) {
        let previousStatus = quotaRepairReport.antigravity.status
        if !collection.isEnabled(.antigravity) {
            quotaRepairReport.antigravity = .init(.idle, detail: "智能体已关闭；启用后再检查")
            quotaRepairReport.setupDirectory = nil
            quotaRepairReport.actionNotice = nil
            return
        }
        switch result {
        case .success(let quota):
            let both = quota.gemini != nil && quota.claude != nil
            // Both parsers accept nil 5h only with explicit official Disabled
            // and weekly exhausted; never infer this from missing cache.
            let disabled: [String] = [("Gemini", quota.gemini), ("Claude/GPT", quota.claude)].compactMap { name, group in
                guard let group, group.weekly.percent == 0, group.fiveHour == nil else { return nil }
                return name
            }
            let summary = both ? "读取正常" : "仅读取到一个模型组；另一个暂不可用"
            quotaRepairReport.antigravity = .init(both ? .healthy : .partial,
                detail: summary + (disabled.isEmpty ? "" : " · " + disabled.joined(separator: "、") + " 周额度耗尽，5 小时官方停用"),
                verifiedAt: antigravityQuota.lastCompactOfficialRead)
            quotaRepairReport.setupDirectory = nil
            quotaRepairReport.actionNotice = nil
        case .failure(let error):
            let status: QuotaRepairStatus
            switch error {
            case .trustRequired: status = .trustRequired
            case .initialSetup: status = .setupRequired
            case .signInRequired: status = .signInRequired
            case .missingCLI: status = .missingCLI
            case .untrustedCLI: status = .untrustedCLI
            case .workspaceMissing: status = .workspaceMissing
            case .unsafeWorkspace: status = .unsafeWorkspace
            case .unavailable: status = .failed
            }
            let target = [.trustRequired, .setupRequired, .signInRequired].contains(status)
                ? (try? AntigravityOfficialQuota.setupTarget().get()) : nil
            quotaRepairReport.antigravity = .init(status, detail: error.message)
            quotaRepairReport.setupDirectory = target.map { ($0.directory.path as NSString).abbreviatingWithTildeInPath }
            if previousStatus != status { quotaRepairReport.actionNotice = nil }
        }
    }

    /// Auto status reflects actual completed official checks, not disk caches,
    /// and never initiates an extra query. Explicit in-flight rows own their result.
    @MainActor private func publishAutomaticCodexQuotaStatus() {
        guard quotaRepairReport.codex.status != .checking else { return }
        if !collection.isEnabled(.codex) {
            quotaRepairReport.codex = .init(.idle, detail: "智能体已关闭；启用后再检查")
        } else if let confirmed = codexProfiles.lastVerifiedQuotaRefreshAt, codexProfiles.usageErrorText == nil {
            quotaRepairReport.codex = .init(.healthy, detail: "读取正常", verifiedAt: confirmed)
        } else {
            quotaRepairReport.codex = .init(codexProfiles.lastUsageNeedsSignIn ? .signInRequired : .failed,
                detail: codexProfiles.usageErrorText ?? "本次未取得新的有效官方额度，请重试")
        }
        onQuotaRepair?(quotaRepairReport)
    }

    @MainActor func prepareCodexQuotaSetup() {
        guard collection.isEnabled(.codex) else { return }
        do {
            let command = try CodexUsageReader.independentLoginCommand()
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(command,forType:.string) {
                quotaRepairReport.actionNotice = "已复制独立官方 CLI 登录命令；请在终端本人执行，完成后再检查额度。"
            }
        } catch {
            quotaRepairReport.actionNotice = "请安装受信任的 OpenAI 官方客户端，并检查独立目录权限。"
        }
        onQuotaRepair?(quotaRepairReport)
    }

    @MainActor func prepareQuotaSetup() {
        guard !quotaRepairReport.isChecking, collection.isEnabled(.antigravity),
              [.trustRequired, .setupRequired, .signInRequired].contains(quotaRepairReport.antigravity.status)
        else { return }
        switch AntigravityOfficialQuota.setupTarget() {
        case .failure(let error):
            quotaRepairReport.actionNotice = error.message
        case .success(let target):
            guard quotaRepairReport.setupDirectory == (target.directory.path as NSString).abbreviatingWithTildeInPath else {
                quotaRepairReport.actionNotice = "专用目录已变化，请先重新检查额度并确认正确目录。"
                onQuotaRepair?(quotaRepairReport); return
            }
            // Only a user-confirmed gesture copies a quoted command. The native
            // Terminal is opened without executing it, submitting input or
            // modifying Trust / login configuration.
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(target.command, forType: .string) else {
                quotaRepairReport.actionNotice = "命令复制失败，未启动官方设置"
                onQuotaRepair?(quotaRepairReport); return
            }
            quotaRepairReport.actionNotice = "已复制专用空目录启动命令，请在终端自行粘贴并完成官方设置；完成后再次检查额度。"
            if let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                NSWorkspace.shared.openApplication(at: terminal, configuration: .init()) { [weak self] _, error in
                    if error != nil {
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.quotaRepairReport.actionNotice = "命令已复制；终端未能自动打开，请手动打开终端。"
                            self.onQuotaRepair?(self.quotaRepairReport)
                        }
                    }
                }
            } else {
                quotaRepairReport.actionNotice = "命令已复制；未找到系统终端，请手动打开终端。"
            }
        }
        onQuotaRepair?(quotaRepairReport)
    }

    var hasActiveTasks: Bool {
        collection.isEnabled(.codex) && (latestCodexTokenSnapshot?.activeTaskCount ?? 0) > 0
    }

    func start() {
        observedCollection = Dictionary(uniqueKeysWithValues:AgentCollectionSource.allCases.compactMap { source in
            collection.permit(source).map { (source,$0) }
        })
        collectionObserver = NotificationCenter.default.addObserver(forName:AgentCollectionPolicy.changed, object:nil,queue:.main) { [weak self] _ in
            self?.reconcileCollection()
        }
        deepSeekUsageObserver = NotificationCenter.default.addObserver(
            forName: .deepSeekTokenUsageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.deepSeekRequestedAt = nil
            if self.isDockVisible() { self.refreshDeepSeekUsage() }
        }
        antigravityUsageObserver = NotificationCenter.default.addObserver(
            forName: .antigravityTokenUsageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.antigravityLivePermit = self.collection.permit(.antigravity)
            self.onFlushDock()
        }
        let refreshUsage: () -> Void = { [weak self] in self?.onFlushDock() }
        codexProfiles.onUsageUpdated = { [weak self] in
            refreshUsage()
            DispatchQueue.main.async { self?.publishAutomaticCodexQuotaStatus() }
        }
        antigravityQuota.onUpdated = refreshUsage
        antigravityQuota.onReadResult = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.quotaRepairReport.antigravity.status != .checking else { return }
                self.applyAntigravityRepairResult(result)
                self.onQuotaRepair?(self.quotaRepairReport)
            }
        }
        codexTokenMonitor.onStatisticsUpdated = { [weak self] in
            self?.refreshCodexTokenUsage()
        }
    }

    private func reconcileCollection() {
        for source in AgentCollectionSource.allCases {
            let next = collection.permit(source)
            guard next != observedCollection[source] else { continue }
            let wasEnabled = observedCollection[source] != nil
            observedCollection[source] = next
            switch source {
            case .codex:
                if wasEnabled { codexProfiles.collectionInterrupted() }
                latestCodexTokenSnapshot = nil
                if next == nil { quotaRepairReport.codex = .init(.idle,detail:"智能体已关闭；已暂停采集") }
                else { refreshCodexTokenUsage() }
            case .antigravity:
                antigravityQuota.collectionInterrupted()
                antigravityLivePermit = nil
                if next == nil { quotaRepairReport.antigravity = .init(.idle,detail:"智能体已关闭；已暂停采集") }
                else { antigravityQuota.refresh() }
            case .deepSeek:
                deepSeekBalanceTask?.cancel()
                deepSeekBalanceRefreshFailed = true
                deepSeekBalanceLastAttempt = .distantPast
                lastHistoryDay = nil
                deepSeekRequestedAt = nil
                if next != nil { refreshDeepSeekBalanceIfNeeded(now:Date()) }
            }
        }
        onQuotaRepair?(quotaRepairReport)
        onScheduleReconsider()
        onFlushDock()
    }

    func stop() {
        if let deepSeekUsageObserver { NotificationCenter.default.removeObserver(deepSeekUsageObserver) }
        if let antigravityUsageObserver { NotificationCenter.default.removeObserver(antigravityUsageObserver) }
        if let collectionObserver { NotificationCenter.default.removeObserver(collectionObserver) }
        collectionObserver = nil
        deepSeekBalanceTask?.cancel()
        deepSeekUsageObserver = nil
        antigravityUsageObserver = nil
        antigravityQuota.onReadResult = nil
    }

    func clearDeepSeekBalanceFailureAndFlush() {
        deepSeekBalanceRefreshFailed = false
        onFlushDock()
    }

    func refreshAllManual() {
        refreshDeepSeekBalanceIfNeeded(now:Date(), force:true)
        if let permit = collection.permit(.codex) {
            codexProfiles.refreshUsage(force: true) { [weak self] in
                guard let self, self.collection.permits(permit) else { return }
                self.refreshCodexTokenUsage()
                self.onFlushDock()
            }
        }
        if collection.isEnabled(.antigravity) { antigravityQuota.refresh(force: true) }
    }

    func refreshScheduled() {
        refreshCodexTokenUsage()
        if collection.isEnabled(.antigravity) {
            antigravityQuota.refresh(visibleQuotaPage: isAntigravityQuotaPageVisible())
        }
        refreshDeepSeekBalanceIfNeeded(now:Date())
    }

    func initialRefresh() {
        refreshCodexTokenUsage()
        if let permit = collection.permit(.codex) {
            codexProfiles.refreshUsage(force: false) { [weak self] in
                guard let self, self.collection.permits(permit) else { return }
                self.refreshCodexTokenUsage()
            }
        }
    }

    func pollSources(now: Date) {
        if !isSystemSleeping() {
            // Existing visible-page refresh remains subject to the shared collection gate.
            if isAntigravityQuotaPageVisible(), collection.isEnabled(.antigravity) {
                antigravityQuota.refresh(visibleQuotaPage: true)
            }
            if let permit = collection.permit(.deepSeek) {
                HarnessDeepSeekUsageImporter.shared.refreshIfNeeded(allowed: { [collection] in collection.permits(permit) },
                    allowsFile: { permit.allowsNewFile($0) }, allowsEvent: { permit.allowsEvent(at:$0) }, strictEventScope:permit.earliestNewFile != nil,scopeStart:permit.earliestNewFile)
                refreshDeepSeekBalanceIfNeeded(now: now)
            }
            if let permit = collection.permit(.antigravity) {
                AntigravityTokenUsageService.shared.refreshIfNeeded(allowed: { [collection] in collection.permits(permit) },
                    allowsFile: { permit.allowsNewFile($0) }, allowsEvent: { permit.allowsEvent(at:$0) }, strictEventScope:permit.earliestNewFile != nil,scopeStart:permit.earliestNewFile)
            }
        }
        refreshDeepSeekUsage()
    }

    func refreshCodexTokenUsage() {
        guard let permit = collection.permit(.codex), !isSystemSleeping(), !isReadingCodexTokens else { return }
        isReadingCodexTokens = true
        tokenQueue.async { [weak self] in
            guard let self else { return }
            let snapshot = self.collection.permits(permit) ? self.codexTokenMonitor.readCurrentUsage(allowed: { [collection = self.collection] in collection.permits(permit) },
                allowsFile: { permit.allowsNewFile($0) }, scopeStart: permit.earliestNewFile) : nil
            DispatchQueue.main.async {
                self.isReadingCodexTokens = false
                guard self.collection.permits(permit) else { return }
                self.latestCodexTokenSnapshot = snapshot
                self.onScheduleReconsider()
                guard !self.isSystemSleeping() else { return }
                if permit.earliestNewFile == nil, let snapshot, snapshot.todayMeasured {
                    self.codexDailyTrendStore.update(todayTotal: snapshot.todayTotalTokens)
                }
                self.codexProfiles.refreshUsage(force: false) {}
            }
        }
    }

    func refreshDeepSeekUsage() {
        let now = ProcessInfo.processInfo.systemUptime
        let day = Calendar.current.startOfDay(for:Date())
        // With DSH off only read own saved history on first load, ledger
        // notification or a calendar boundary; no repeated inactive polling.
        if !collection.isEnabled(.deepSeek), lastHistoryDay == day, deepSeekRequestedAt != nil { return }
        guard !deepSeekRefreshInFlight,
              deepSeekRequestedAt.map({ now - $0 >= 30 }) ?? true else { return }
        deepSeekRefreshInFlight = true
        deepSeekRequestedAt = now; lastHistoryDay = day
        deepSeekQueue.async { [weak self] in
            let usage = DeepSeekTokenUsageStore.shared.usageSnapshot()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.deepSeekUsage = usage.snapshot
                self.harnessUsage = usage.harness
                self.harnessTodayRecorded = usage.harnessTodayRecorded
                self.harnessDayKey = usage.harnessDayKey
                self.harnessRecent = usage.harnessRecent
                self.harnessOutputRecent = usage.harnessOutputRecent
                self.harnessActivity = usage.harnessActivity
                self.deepSeekRefreshInFlight = false
                self.onFlushDock()
            }
        }
    }

    func refreshDeepSeekBalanceIfNeeded(now: Date, force: Bool = false) {
        guard !isSystemSleeping(), let permit = collection.permit(.deepSeek) else { return }
        let service = DeepSeekBalanceService.shared
        guard !isRefreshingDeepSeekBalance,
              service.hasAPIKey,
              force || now.timeIntervalSince(deepSeekBalanceLastAttempt) >= 300,
              force || (service.cachedSnapshot.map({ now.timeIntervalSince($0.fetchedAt) >= 300 }) ?? true) else { return }
        deepSeekBalanceLastAttempt = now
        isRefreshingDeepSeekBalance = true
        deepSeekBalanceTask = service.fetchBalance(allowed: { [collection] in collection.permits(permit) }) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingDeepSeekBalance = false
                self.deepSeekBalanceTask = nil
                guard self.collection.permits(permit) else { return }
                if case .failure(.apiKeyMissing) = result { return }
                switch result {
                case .success:
                    self.deepSeekBalanceRefreshFailed = false
                case .failure:
                    self.deepSeekBalanceRefreshFailed = true
                }
                self.onFlushDock()
            }
        }
    }

}
