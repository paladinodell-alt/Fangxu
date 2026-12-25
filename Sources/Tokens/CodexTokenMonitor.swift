// MARK: - 功能模块：Codex Token 会话监控与统计编排
// 职责：扫描本机 Codex 会话日志，结合持久化 v3 事件账本输出实时任务、今日、近 60 秒速率与历史累计 Token。
// 主要入口：CodexTokenMonitor.readCurrentUsage；CodexTokenSnapshot；CodexTaskIndicatorState
// 数据与边界：单批次释放大日志缓冲，不保存原始对话正文；账本具备并发锁和损坏保护。
// 维护索引：../../docs/功能索引.md

import AppKit
import Foundation
#if canImport(IslandKit)
import IslandKit
#endif

struct CodexTokenSnapshot {
    let currentTaskTokens: Int64
    let historicalTotalTokens: Int64
    let contextWindow: Int?
    let indicatorState: CodexTaskIndicatorState
    let activeTaskCount: Int
    let todayTotalTokens: Int64
    /// 当前账号本轮周额度窗口开始后，本机 Codex 会话日志实际产生的 Token。
    var historicalAccountingStatus: String? = nil
    var recentTokensPerMinute: Double? = nil
    var recentOutputTokensPerMinute: Double? = nil
    var outputRateSampledAt: Date? = nil
    var activeTaskUsage: [Int64] = []
    var todayModels: [String: Int64] = [:]
    var todayMeasured: Bool = true
    var latestModel: String?

    var menuBarText: String {
        let value = Double(currentTaskTokens)
        if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", value / 1_000) }
        return "\(currentTaskTokens)"
    }
}

// MARK: - 功能注释：任务活动状态
// 按真实活动判断空闲/工作/等待状态，供状态显示使用。
enum CodexTaskIndicatorState {
    case idle
    case lowUsage
    case mediumUsage
    case highUsage

    var accessibilityText: String {
        switch self {
        case .idle: return "无任务，Token 无消耗"
        case .lowUsage: return "任务运行中，Token 消耗较低"
        case .mediumUsage: return "任务运行中，Token 消耗中等"
        case .highUsage: return "任务运行中，Token 消耗较高"
        }
    }
}

// MARK: - 功能注释：Codex 会话统计编排
// 扫描会话并调用持久账本，分别维护当前、今日、本周与累计口径。
final class CodexTokenMonitor {
    private static let historicalCacheKey = "x100.codexTokenHistoricalTotal.v1"
    private static let durableLedgerKey = "x100.codexTokenDurableLedger.v2"
    private static let todayCacheKey = "x100.codexTokenTodayTotal.v1"
    private static let todayCacheDayKey = "x100.codexTokenTodayDay.v1"
    private static let dailyLedgerKey = "x100.codexTokenDailyLedger.v1"
    private let sessionsURL: URL
    private let archivedSessionsURL: URL
    private let defaults: UserDefaults

    private struct SessionTokenRecord {
        let currentTaskTokens: Int64
        let sessionTotalTokens: Int64
        let contextWindow: Int?
        let isTaskTerminal: Bool
        let latestEventType: String?
        var sessionOutputTokens: Int64 = 0
        var model: String? = nil
    }

    private struct SessionFileMetadata {
        let url: URL
        let modifiedAt: Date
        let fileSize: Int
    }

    private struct CachedSessionTotal {
        let modifiedAt: Date
        let fileSize: Int
        let record: SessionTokenRecord
    }

    private struct AggregateStatistics {
        let historical: Int64
        let dayKey: String
        let scanComplete: Bool
        let sessionTotals: [String: Int64]
        let dailySessions: [String: DailySessionUsage]
        var latestModel: String?
    }

    private struct DailySessionUsage: Codable {
        let tokens: Int64
        let models: [String: Int64]

        var attributedTokens: Int64 { TokenCountMath.sum(models.values) ?? 0 }
        var valid: Bool {
            guard let sum = TokenCountMath.sum(models.values) else { return false }
            return tokens >= 0 && sum <= tokens
        }
    }

    private struct DailyTokenLedger: Codable {
        let dayKey: String
        let carriedTokens: Int64
        var sessions: [String: DailySessionUsage]

        var checkedTotal: Int64? {
            guard let sum = TokenCountMath.sum(sessions.values.lazy.map(\.tokens)),
                  sessions.values.allSatisfy(\.valid) else { return nil }
            return TokenCountMath.sum([carriedTokens, sum])
        }
        var total: Int64 { checkedTotal ?? 0 }

        var models: [String: Int64] {
            var result: [String: Int64] = [:]
            for session in sessions.values {
                for (model, tokens) in session.models { result[model, default: 0] += tokens }
            }
            return result
        }

        mutating func merge(_ readings: [String: DailySessionUsage]) {
            for (id, reading) in readings {
                if let previous = sessions[id] {
                    // A vanished, truncated, or restored log must not undo or repeat credited usage.
                    guard reading.tokens >= previous.tokens else { continue }
                    if reading.attributedTokens < previous.attributedTokens {
                        sessions[id] = DailySessionUsage(tokens: reading.tokens, models: previous.models)
                        continue
                    }
                }
                sessions[id] = reading
            }
        }
    }

    /// 已删除的会话进入 preservedOffset，当前会话按 ID 持久化。
    /// 这样既不会丢掉被删日志的历史，也不会因每次扫描重复累加。
    private struct DurableTokenLedger: Codable {
        var preservedOffset: Int64
        var sessionTotals: [String: Int64]
        var initializedAt: Date

        var checkedTotal: Int64? {
            guard let sum = TokenCountMath.sum(sessionTotals.values) else { return nil }
            return TokenCountMath.sum([preservedOffset, sum])
        }
        var total: Int64 { checkedTotal ?? 0 }
    }

    private var consumptionRateSampler = ConsumptionRateSampler()
    private var outputRateSampler = ConsumptionRateSampler()
    private var activeFileURL: URL?
    private var activeSessionURLs: [URL] = []
    private var historicalTotals: [String: CachedSessionTotal] = [:]
    // 只在 statisticsQueue 上访问，未变化的历史文件不再每分钟重复解析。
    private var aggregateTotals: [String: CachedSessionTotal] = [:]
    private var dailyBaselineKey = ""
    private var dailyBaselines: [String: Int64] = [:]
    // 保持原 4 秒采样、60 秒速率衰减；只在活跃日志有变化时重新解析尾部。
    private var liveTailCache = ActiveTokenTailCache<SessionTokenRecord>()
    private var lastFileScanAt = Date.distantPast
    private var lastLiveCollectionScope: Date?
    private var lastLiveCollectionGeneration = false
    private let statisticsQueue = DispatchQueue(label: "com.codex.x100.token-statistics", qos: .utility)
    private let statisticsLock = NSLock()
    private var statisticsRefreshInProgress = false
    private var lastStatisticsRefreshAt = Date.distantPast
    private var cachedScopedDailyTokens: [String:[String:Int64]] = [:]
    /// Already persisted app ledger metadata only, never scans source files.
    var recordedScopedDailyTokens: [String:[String:Int64]] {
        statisticsLock.lock(); defer { statisticsLock.unlock() }
        return cachedScopedDailyTokens
    }
    private var cachedHistoricalTotal: Int64
    private var cachedTodayTotal: Int64
    private var latestModelScanCache: [String: (stamp: Date, size: Int, reading: (at: Date, name: String)?)] = [:]
    private var cachedTodayModels: [String: Int64] = [:]
    private var cachedLatestModel: String?
    private var modelScanCache: [String: (stamp: Date, size: Int, models: [String: Int64])] = [:]
    private var cachedTodayDayKey: String
    private var dailyLedger: DailyTokenLedger?
    private var durableLedger: DurableTokenLedger?
    private var eventLedger: CodexTokenEventLedger?
    private var usesEventLedger = false
    private var eventLedgerStatus: String?
    private var legacyOpeningSnapshot: Data?
    var onStatisticsUpdated: (() -> Void)?

    init(
        sessionsURL: URL? = nil,
        archivedSessionsURL: URL? = nil,
        defaults: UserDefaults = .standard
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.sessionsURL = sessionsURL
            ?? home.appendingPathComponent(".codex/sessions", isDirectory: true)
        self.archivedSessionsURL = archivedSessionsURL
            ?? home.appendingPathComponent(".codex/archived_sessions", isDirectory: true)
        self.defaults = defaults
        let todayKey = Self.dayKey()
        cachedHistoricalTotal =
            (defaults.object(forKey: Self.historicalCacheKey) as? NSNumber)?.int64Value ?? 0
        cachedTodayDayKey = defaults.string(forKey: Self.todayCacheDayKey) ?? ""
        cachedTodayTotal = cachedTodayDayKey == todayKey
            ? (defaults.object(forKey: Self.todayCacheKey) as? NSNumber)?.int64Value ?? 0
            : 0
        if let data = defaults.data(forKey: Self.dailyLedgerKey),
           let ledger = try? JSONDecoder().decode(DailyTokenLedger.self, from: data),
           ledger.dayKey == todayKey, ledger.checkedTotal != nil {
            dailyLedger = ledger
            cachedTodayDayKey = ledger.dayKey
            cachedTodayTotal = ledger.total
            cachedTodayModels = ledger.models
        }
        if let data = defaults.data(forKey: Self.durableLedgerKey) {
            if let ledger = try? JSONDecoder().decode(DurableTokenLedger.self, from: data), ledger.checkedTotal != nil {
                durableLedger = ledger
            }
            // Keep the original legacy bytes as a recoverable reference even when invalid.
            legacyOpeningSnapshot = data
        }
        usesEventLedger = sessionsURL == nil && archivedSessionsURL == nil
            && defaults === UserDefaults.standard && !ApplicationIdentity.isDiagnosticLaunch
            && !CommandLine.arguments.contains(where: { $0.hasPrefix("--diagnose-") || $0.hasPrefix("--reconcile-") })
        if usesEventLedger {
            do {
                let url = AppDataDirectory.fileURL(named: CodexTokenEventLedger.filename, migrateLegacy: false)
                let ledger = try CodexTokenEventLedger(file: url, openingBalance: cachedHistoricalTotal)
                eventLedger = ledger
                cachedHistoricalTotal = ledger.state.total
                cachedScopedDailyTokens = ledger.state.scopedDailyTokens ?? [:]
                eventLedgerStatus = ledger.state.statusText
                ledger.releaseHeavyMemory()
            } catch {
                eventLedgerStatus = "累计账本读取失败，保留上次显示；未回退旧算法，需核对"
            }
        }
    }

    func readCurrentUsage(allowed: @escaping () -> Bool = { true },
                          allowsFile: @escaping (URL) -> Bool = { _ in true },
                          scopeStart: Date? = nil) -> CodexTokenSnapshot? {
        guard allowed() else { return nil }
        if !lastLiveCollectionGeneration || lastLiveCollectionScope != scopeStart {
            lastLiveCollectionGeneration=true;lastLiveCollectionScope=scopeStart
            lastFileScanAt = .distantPast
            activeFileURL=nil;activeSessionURLs.removeAll();historicalTotals.removeAll()
            liveTailCache.retain([])
            consumptionRateSampler=ConsumptionRateSampler(); outputRateSampler=ConsumptionRateSampler()
        }
        if Date().timeIntervalSince(lastFileScanAt) >= 8 {
            refreshSessionIndex(allowed: allowed, allowsFile: allowsFile, scopeStart:scopeStart)
            lastFileScanAt = Date()
        }

        var rateTotals: [String: Int64] = [:]
        var outputRateTotals: [String: Int64] = [:]
        var runningRecords: [(url: URL, modifiedAt: Date, record: SessionTokenRecord)] = []
        for fileURL in activeSessionURLs {
            guard allowed() else { return nil }
            guard allowsFile(fileURL) else { continue }
            guard let record = liveTailCache.read(fileURL, load: { self.readLastTokenCount(from:$0,scopeStart:scopeStart) }) else { continue }
            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modifiedAt = values?.contentModificationDate ?? .distantPast
            historicalTotals[fileURL.lastPathComponent] = CachedSessionTotal(
                modifiedAt: modifiedAt,
                fileSize: values?.fileSize ?? 0,
                record: record
            )
            if Date().timeIntervalSince(modifiedAt) < 60 {
                rateTotals[fileURL.lastPathComponent] = record.sessionTotalTokens
                outputRateTotals[fileURL.lastPathComponent] = record.sessionOutputTokens
            }
            if isEffectivelyRunning(record, modifiedAt: modifiedAt) {
                runningRecords.append((fileURL, modifiedAt, record))
            }
        }
        activeSessionURLs = runningRecords.map(\.url)
        liveTailCache.retain(Set(activeSessionURLs))

        guard let aggregateTokens = TokenCountMath.sum(runningRecords.lazy.map { $0.record.currentTaskTokens }) else {
            scheduleStatisticsRefreshIfNeeded(allowed: allowed, allowsFile: allowsFile, scopeStart:scopeStart)
            return nil
        }
        let indicatorState: CodexTaskIndicatorState
        if runningRecords.isEmpty || aggregateTokens <= 0 {
            indicatorState = .idle
        } else if aggregateTokens < 100_000 {
            indicatorState = .lowUsage
        } else if aggregateTokens < 200_000 {
            indicatorState = .mediumUsage
        } else {
            indicatorState = .highUsage
        }

        let latestRunning = runningRecords.max(by: { $0.modifiedAt < $1.modifiedAt })?.record
        let fallbackRecord: SessionTokenRecord? = activeFileURL.flatMap {
            historicalTotals[$0.lastPathComponent]?.record
        }
        let displayRecord = latestRunning ?? fallbackRecord
        guard let activeHistoricalTotal = TokenCountMath.sum(historicalTotals.values.lazy.map { $0.record.sessionTotalTokens }) else {
            scheduleStatisticsRefreshIfNeeded(allowed: allowed, allowsFile: allowsFile, scopeStart:scopeStart)
            return nil
        }
        scheduleStatisticsRefreshIfNeeded(allowed: allowed, allowsFile: allowsFile, scopeStart:scopeStart)
        guard allowed() else { return nil }
        statisticsLock.lock()
        let currentDayKey = Self.dayKey()
        if cachedTodayDayKey != currentDayKey {
            cachedTodayDayKey = currentDayKey
            cachedTodayTotal = 0
            cachedTodayModels = [:]
        }
        let storedHistoricalTotal = cachedHistoricalTotal
        let todayTotal = cachedTodayTotal
        let todayModels = cachedTodayModels
        let todayMeasured = scopeStart == nil || (dailyLedger?.dayKey == currentDayKey && dailyLedger?.checkedTotal != nil)
        let latestModel = cachedLatestModel
        let accountingStatus = eventLedgerStatus
        statisticsLock.unlock()
        if historicalTotals.isEmpty && storedHistoricalTotal <= 0 && todayTotal <= 0 && !usesEventLedger {
            return nil
        }
        let historicalTotal = usesEventLedger ? storedHistoricalTotal : (storedHistoricalTotal > 0
            ? max(storedHistoricalTotal, activeHistoricalTotal)
            : activeHistoricalTotal)
        let rateSampledAt = Date()
        return CodexTokenSnapshot(currentTaskTokens: aggregateTokens,
                                  historicalTotalTokens: historicalTotal,
                                  contextWindow: displayRecord?.contextWindow,
                                  indicatorState: indicatorState,
                                  activeTaskCount: runningRecords.count,
                                  todayTotalTokens: todayTotal,
                                  historicalAccountingStatus: accountingStatus,
                                  recentTokensPerMinute: consumptionRateSampler.observe(rateTotals, at: Date().timeIntervalSince1970),
                                  recentOutputTokensPerMinute: outputRateSampler.observe(outputRateTotals, at: rateSampledAt.timeIntervalSince1970),
                                  outputRateSampledAt: rateSampledAt,
                                  activeTaskUsage: runningRecords.sorted { $0.modifiedAt > $1.modifiedAt }.map { $0.record.currentTaskTokens },
                                  todayModels: todayModels, todayMeasured: todayMeasured, latestModel: latestModel)
    }


    private func refreshSessionIndex(allowed: () -> Bool = { true }, allowsFile: (URL) -> Bool = { _ in true }, scopeStart:Date? = nil) {
        guard allowed() else { return }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        var filesBySession: [String: SessionFileMetadata] = [:]
        if let enumerator = FileManager.default.enumerator(
            at: sessionsURL, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard allowed() else { return }
                guard allowsFile(url) else { continue }
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true,
                      let modifiedAt = values.contentModificationDate else { continue }
                let metadata = SessionFileMetadata(url: url,
                                                   modifiedAt: modifiedAt,
                                                   fileSize: values.fileSize ?? 0)
                let key = url.lastPathComponent
                if let existing = filesBySession[key], existing.modifiedAt >= modifiedAt { continue }
                filesBySession[key] = metadata
            }
        }

        var refreshedTotals: [String: CachedSessionTotal] = [:]
        for (key, metadata) in filesBySession {
            guard allowed() else { return }
            if let cached = historicalTotals[key],
               cached.modifiedAt == metadata.modifiedAt,
               cached.fileSize == metadata.fileSize {
                refreshedTotals[key] = cached
            } else if let record = readLastTokenCount(from: metadata.url,scopeStart:scopeStart) {
                refreshedTotals[key] = CachedSessionTotal(modifiedAt: metadata.modifiedAt,
                                                          fileSize: metadata.fileSize,
                                                          record: record)
            }
        }
        historicalTotals = refreshedTotals
        activeFileURL = filesBySession.values
            .max(by: { $0.modifiedAt < $1.modifiedAt })?
            .url
        activeSessionURLs = filesBySession.values
            .filter {
                refreshedTotals[$0.url.lastPathComponent].map {
                        isEffectivelyRunning($0.record, modifiedAt: $0.modifiedAt)
                    } == true
            }
            .sorted(by: { $0.modifiedAt > $1.modifiedAt })
            .map(\.url)
    }

    private func availableEventRoots() -> [URL] {
        // archived_sessions is optional for a freshly onboarded Codex user;
        // a missing archive must not stop durable accounting of real sessions.
        // Existing paths are still passed to the ledger for strict enumeration.
        [sessionsURL, archivedSessionsURL].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func scheduleStatisticsRefreshIfNeeded(allowed: @escaping () -> Bool = { true },
                                                   allowsFile: @escaping (URL) -> Bool = { _ in true },
                                                   scopeStart: Date? = nil) {
        guard allowed() else { return }
        statisticsLock.lock()
        let shouldStart = !statisticsRefreshInProgress
            && Date().timeIntervalSince(lastStatisticsRefreshAt) >= 60
        if shouldStart {
            statisticsRefreshInProgress = true
            lastStatisticsRefreshAt = Date()
        }
        statisticsLock.unlock()
        guard shouldStart else { return }

        statisticsQueue.async { [weak self] in
            guard let self else { return }
            func abandon() {
                self.statisticsLock.lock()
                self.statisticsRefreshInProgress = false
                self.lastStatisticsRefreshAt = .distantPast
                self.statisticsLock.unlock()
            }
            guard allowed() else { abandon(); return }
            autoreleasepool {
                var override: Int64?
                var scopedToday: Int64?
                let scopeKey = scopeStart.map { String($0.timeIntervalSince1970.bitPattern,radix:16) }
                let scopeDay = Self.dayKey()
                if self.usesEventLedger {
                    self.statisticsLock.lock()
                    override = self.cachedHistoricalTotal
                    self.statisticsLock.unlock()
                    do {
                        guard let ledger = self.eventLedger else { throw CodexTokenLedgerError.invalidState }
                        let roots = self.availableEventRoots()
                        guard !roots.isEmpty else { throw CodexTokenLedgerError.invalidScope }
                        let state = try ledger.refresh(roots: roots,
                            legacySnapshot: self.usesEventLedger ? nil : self.legacyOpeningSnapshot,
                            legacyBackupURL: AppDataDirectory.fileURL(named: "codex-token-ledger-v2-before-v3.json", migrateLegacy: false),
                            allowed: allowed, allowsFile: allowsFile,
                            allowsEvent: { date in
                                guard let scopeStart else { return true }
                                return date.map { $0 >= scopeStart && $0 <= Date() } ?? false
                            }, scopeKey:scopeKey)
                        override = state.total
                        if let scopeKey { scopedToday = state.scopedDailyTokens?[scopeKey]?[scopeDay] }
                        let statusText = state.statusText
                        let updated = state.lastRefreshAt.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .medium) } ?? "未知"
                        ledger.releaseHeavyMemory()
                        self.statisticsLock.lock()
                        // Already committed verified event deltas; merge only
                        // this durable ledger's per-range day buckets.
                        self.cachedScopedDailyTokens = state.scopedDailyTokens ?? [:]
                        self.eventLedgerStatus = "累计 \(state.total) Token；更新于 \(updated)；\(statusText)"
                        self.statisticsLock.unlock()
                    } catch {
                        self.statisticsLock.lock()
                        self.eventLedgerStatus = "累计核对暂未完成，保留上次值；不会重复叠加或自动回填历史"
                        self.statisticsLock.unlock()
                    }
                }
                guard allowed() else { abandon(); return }
                if let scopeKey {
                    // New consent range cannot use whole-session cumulative
                    // counters. Merge only durable event-delta bins from this
                    // scope, keyed so repeated scans and restarts do not add twice.
                    if let scopedToday, let override {
                        let totals = AggregateStatistics(historical:override, dayKey:scopeDay,
                            scanComplete:false, sessionTotals:[:],
                            dailySessions:["consent:" + scopeKey:DailySessionUsage(tokens:scopedToday,models:[:])])
                        if let accepted = self.acceptStatistics(totals,historicalOverride:override,independentScope:true) {
                            self.defaults.set(NSNumber(value:accepted.historical),forKey:Self.historicalCacheKey)
                            self.defaults.set(NSNumber(value:accepted.today),forKey:Self.todayCacheKey)
                            self.defaults.set(accepted.dayKey,forKey:Self.todayCacheDayKey)
                        } else {
                            // Daily merge not provable, but verified cumulative
                            // delta remains valid and must not be hidden.
                            self.statisticsLock.lock()
                            self.cachedHistoricalTotal = override
                            self.statisticsLock.unlock()
                            self.defaults.set(NSNumber(value:override),forKey:Self.historicalCacheKey)
                        }
                    } else {
                        self.statisticsLock.lock()
                        if let override { self.cachedHistoricalTotal = override }
                        self.statisticsRefreshInProgress = false
                        self.statisticsLock.unlock()
                        if let override { self.defaults.set(NSNumber(value:override),forKey:Self.historicalCacheKey) }
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard allowed() else { return }
                        self?.onStatisticsUpdated?()
                    }
                    return
                }
                let totals = self.computeAggregateStatistics(allowed: allowed)
                guard allowed() else { abandon(); return }
                guard let accepted = self.acceptStatistics(totals, historicalOverride: override) else { return }
                self.defaults.set(NSNumber(value: accepted.historical), forKey: Self.historicalCacheKey)
                self.defaults.set(NSNumber(value: accepted.today), forKey: Self.todayCacheKey)
                self.defaults.set(accepted.dayKey, forKey: Self.todayCacheDayKey)
                DispatchQueue.main.async { [weak self] in
                    guard allowed() else { return }
                    self?.onStatisticsUpdated?()
                }
            }
        }
    }

    private func acceptStatistics(
        _ totals: AggregateStatistics, historicalOverride: Int64? = nil,
        independentScope: Bool = false
    ) -> (historical: Int64, today: Int64, dayKey: String)? {
        statisticsLock.lock()
        defer {
            statisticsRefreshInProgress = false
            statisticsLock.unlock()
        }
        guard totals.dayKey == Self.dayKey(), totals.historical >= 0 else { return nil }
        var ledger: DailyTokenLedger
        if let previous = dailyLedger, previous.dayKey == totals.dayKey {
            ledger = previous
            ledger.merge(totals.dailySessions)
        } else {
            // The old version only saved a total. Carry its unattributed remainder
            // once so remaining sessions can start adding usage immediately.
            let legacyTotal = cachedTodayDayKey == totals.dayKey ? cachedTodayTotal : 0
            // Summary-only prior data could include some already persisted
            // scope deltas if the detailed daily ledger was damaged. Do not
            // invent non-overlap. Preserve the saved lower bound and require
            // explicit recovery rather than replacing or double counting it.
            if independentScope && legacyTotal > 0 { return nil }
            guard let observedTotal = TokenCountMath.sum(totals.dailySessions.values.lazy.map(\.tokens)) else { return nil }
            ledger = DailyTokenLedger(dayKey: totals.dayKey,
                                      carriedTokens: max(0, legacyTotal - observedTotal),
                                      sessions: totals.dailySessions)
        }
        guard ledger.checkedTotal != nil, let encoded = try? JSONEncoder().encode(ledger) else { return nil }
        defaults.set(encoded, forKey: Self.dailyLedgerKey)
        dailyLedger = ledger
        cachedTodayTotal = ledger.total
        cachedTodayDayKey = totals.dayKey
        cachedTodayModels = ledger.models
        cachedLatestModel = totals.latestModel

        if let historicalOverride {
            // v3 has atomically persisted its event checkpoint before this display cache.
            // The v2 ledger remains untouched as a recoverable historical reference.
            cachedHistoricalTotal = historicalOverride
        } else if var ledger = durableLedger {
            // 扫描不完整时仍可安全接纳已读到的会话增量，但绝不把本轮缺失
            // 的会话视为删除。只有全量扫描完整时，才把真正消失的文件转入
            // preservedOffset。这样残缺历史日志不会再让“累计 Token”停止增长。
            if totals.scanComplete {
                for (sessionID, previousTotal) in ledger.sessionTotals
                    where totals.sessionTotals[sessionID] == nil {
                    guard let offset = TokenCountMath.sum([ledger.preservedOffset, previousTotal]) else { return nil }
                    ledger.preservedOffset = offset
                }
            }
            var refreshed = totals.scanComplete ? [:] : ledger.sessionTotals
            for (sessionID, currentTotal) in totals.sessionTotals {
                refreshed[sessionID] = max(currentTotal, ledger.sessionTotals[sessionID] ?? 0)
            }
            ledger.sessionTotals = refreshed
            guard ledger.checkedTotal != nil else { return nil }
            durableLedger = ledger
            cachedHistoricalTotal = ledger.total
            persistDurableLedger(ledger)
        } else if totals.scanComplete {
            // 兼容旧版：未执行过一次性历史对账前，仍保留旧历史基数。
            cachedHistoricalTotal = max(cachedHistoricalTotal, totals.historical)
        }
        return (cachedHistoricalTotal, cachedTodayTotal, cachedTodayDayKey)
    }

    private func computeAggregateStatistics(allowed: () -> Bool = { true }) -> AggregateStatistics {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        var filesBySession: [String: SessionFileMetadata] = [:]
        var scanComplete = true
        for root in [sessionsURL, archivedSessionsURL] {
            guard allowed() else { scanComplete = false; break }
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                scanComplete = false
                continue
            }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard allowed() else { scanComplete = false; break }
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true,
                      let modifiedAt = values.contentModificationDate else {
                    scanComplete = false
                    continue
                }
                let metadata = SessionFileMetadata(
                    url: url,
                    modifiedAt: modifiedAt,
                    fileSize: values.fileSize ?? 0
                )
                let key = url.lastPathComponent
                if let existing = filesBySession[key], existing.modifiedAt >= modifiedAt { continue }
                filesBySession[key] = metadata
            }
        }

        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: Date())
        let dayKey = Self.dayKey(referenceDate: dayStart, calendar: calendar)
        if dailyBaselineKey != dayKey {
            dailyBaselineKey = dayKey
            dailyBaselines.removeAll()
            modelScanCache.removeAll()
        }

        var historical: Int64 = 0
        var dailySessions: [String: DailySessionUsage] = [:]
        var refreshedAggregateTotals: [String: CachedSessionTotal] = [:]
        var latestModelReading: (at: Date, name: String)?
        let historyStart = Date().addingTimeInterval(-16 * 86_400)
        var nextModelCache: [String: (stamp: Date, size: Int, reading: (at: Date, name: String)?)] = [:]
        for (key, metadata) in filesBySession {
            guard allowed() else { scanComplete = false; break }
            let cached = aggregateTotals[key]
            var record: SessionTokenRecord?
            if let cached,
               cached.modifiedAt == metadata.modifiedAt,
               cached.fileSize == metadata.fileSize {
                record = cached.record
                refreshedAggregateTotals[key] = cached
            } else {
                record = readLastTokenCount(from: metadata.url)
                if let record {
                    refreshedAggregateTotals[key] = CachedSessionTotal(
                        modifiedAt: metadata.modifiedAt,
                        fileSize: metadata.fileSize,
                        record: record
                    )
                } else {
                    // 文件存在但暂时没有完整 token_count（例如 JSONL 正在追加）时，
                    // 这一轮不能被视为完整扫描，否则持久账本会把该会话误判为已删除。
                    scanComplete = false
                    if let cached {
                        record = cached.record
                        refreshedAggregateTotals[key] = cached
                    }
                }
            }
            guard let record else { continue }
            if let next = TokenCountMath.sum([historical, record.sessionTotalTokens]) {
                historical = next
            } else {
                // Reject this aggregate snapshot below; keep existing daily/history cache.
                scanComplete = false
                historical = -1
            }
            if metadata.modifiedAt >= historyStart {
                var reading: (at: Date, name: String)?
                if let cached = latestModelScanCache[key], cached.stamp == metadata.modifiedAt,
                   cached.size == metadata.fileSize {
                    reading = cached.reading
                } else {
                    let baseline = readSessionTotal(from: metadata.url, before: historyStart)
                    _ = readTodayModels(from: metadata.url, dayStart: historyStart, baseline: baseline,
                                        cap: max(0, record.sessionTotalTokens - baseline), collectTotals: false, onModel: { at, name in
                        if reading.map({ at >= $0.at }) ?? true { reading = (at, name) }
                    })
                }
                nextModelCache[key] = (metadata.modifiedAt, metadata.fileSize, reading)
                if let reading, reading.at >= historyStart,
                   latestModelReading.map({ reading.at >= $0.at }) ?? true {
                    latestModelReading = reading
                }
            }
            let start = sessionStartDate(from: metadata.url)
            var dailyContribution: Int64 = 0
            var dailyBaseline: Int64 = 0
            if let start, start >= dayStart {
                dailyContribution = record.sessionTotalTokens
            } else if metadata.modifiedAt >= dayStart {
                if let stored = dailyBaselines[key] {
                    dailyBaseline = stored
                } else {
                    dailyBaseline = readSessionTotal(from: metadata.url, before: dayStart)
                    dailyBaselines[key] = dailyBaseline
                }
                dailyContribution = max(0, record.sessionTotalTokens - dailyBaseline)
            }
            if dailyContribution > 0 {
                let models: [String: Int64]
                if let cached = modelScanCache[key], cached.stamp == metadata.modifiedAt,
                   cached.size == metadata.fileSize {
                    models = cached.models
                } else {
                    models = readTodayModels(from: metadata.url, dayStart: dayStart, baseline: dailyBaseline,
                                             cap: dailyContribution)
                    modelScanCache[key] = (metadata.modifiedAt, metadata.fileSize, models)
                }
                dailySessions[key] = DailySessionUsage(tokens: dailyContribution, models: models)
            }
        }
        aggregateTotals = refreshedAggregateTotals
        latestModelScanCache = nextModelCache
        return AggregateStatistics(
            historical: historical,
            dayKey: dayKey,
            scanComplete: scanComplete,
            sessionTotals: refreshedAggregateTotals.mapValues { $0.record.sessionTotalTokens },
            dailySessions: dailySessions, latestModel: latestModelReading?.name
        )
    }

    private func persistDurableLedger(_ ledger: DurableTokenLedger) {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        defaults.set(data, forKey: Self.durableLedgerKey)
    }

    /// 用已知正确的“已删除历史”作为基数，再加上当前仍存在的全部会话。
    /// 仅用于一次性迁移；后续由 DurableTokenLedger 按会话 ID 增量维护。
    func reconcileDeletedHistory(legacyTotal: Int64) -> String {
        let current = sessionTotals(before: nil)
        guard let recovered = TokenCountMath.sum(current.values), TokenCountMath.sum([recovered, legacyTotal]) != nil else {
            return "账本数值超出可核验范围，原记录保留"
        }
        let ledger = DurableTokenLedger(
            preservedOffset: legacyTotal,
            sessionTotals: current,
            initializedAt: Date()
        )
        durableLedger = ledger
        cachedHistoricalTotal = ledger.total
        persistDurableLedger(ledger)
        defaults.set(NSNumber(value: ledger.total), forKey: Self.historicalCacheKey)
        return "legacy=\(legacyTotal) recovered=\(recovered) total=\(ledger.total) sessions=\(current.count)"
    }

    private func sessionTotals(before date: Date?) -> [String: Int64] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        var filesBySession: [String: (url: URL, modifiedAt: Date)] = [:]
        for root in [sessionsURL, archivedSessionsURL] {
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true,
                      let modifiedAt = values.contentModificationDate else { continue }
                let id = url.lastPathComponent
                if let existing = filesBySession[id], existing.modifiedAt >= modifiedAt { continue }
                filesBySession[id] = (url, modifiedAt)
            }
        }
        return filesBySession.reduce(into: [:]) { result, item in
            let total: Int64
            if let date {
                total = readSessionTotal(from: item.value.url, before: date)
            } else {
                total = readLastTokenCount(from: item.value.url)?.sessionTotalTokens ?? 0
            }
            if total > 0 { result[item.key] = total }
        }
    }

    private func isEffectivelyRunning(
        _ record: SessionTokenRecord,
        modifiedAt: Date,
        now: Date = Date()
    ) -> Bool {
        if record.isTaskTerminal { return false }
        // 有 Token 的任务只由正式结束事件关闭，不能因为模型思考、工具执行或网络等待
        // 暂停写日志几秒就从监听列表移除。
        if record.latestEventType == "task_started",
           record.currentTaskTokens == 0,
           now.timeIntervalSince(modifiedAt) >= 60 {
            return false
        }
        return true
    }

    private static func dayKey(
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: referenceDate)
    }

    private func sessionStartDate(from url: URL) -> Date? {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("rollout-") else { return nil }
        let raw = String(name.dropFirst("rollout-".count).prefix(19))
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = Calendar.current.timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return formatter.date(from: raw)
    }

    private struct PreviousLogLine {
        let startOffset: UInt64
        let byteLength: UInt64
        let prefix: Data
    }

    private func readTodayModels(from url: URL, dayStart: Date, baseline: Int64, cap: Int64, collectTotals: Bool = true, onModel: ((Date, String) -> Void)? = nil) -> [String: Int64] {
        guard let handle = try? PublicSourceSafety.openRegular(url) else { return [:] }
        defer { try? handle.close() }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let basic = ISO8601DateFormatter()
        let parseDate = { self.timestamp(from: $0, fractional: fractional, basic: basic) }
        var context: String?
        var sessionStartedAt: Date?
        var prior = baseline
        var remaining = cap
        var models: [String: Int64] = [:]
        // Bound temporary Foundation objects to one candidate line during startup scans.
        func process(_ line: Data) {
            let prefix = String(decoding: line.prefix(256), as: UTF8.self)
            let isContext = prefix.contains("\"type\":\"turn_context\"") || prefix.contains("\"type\":\"session_meta\"")
            let isUsage = prefix.contains("\"type\":\"token_count\"")
            guard isContext || isUsage else { return }
            autoreleasepool {
                guard let time = parseDate(Data(line.prefix(160))),
                      isContext || time >= dayStart,
                      let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let payload = object["payload"] as? [String: Any] else { return }
                if isContext {
                    if prefix.contains("\"type\":\"session_meta\""), sessionStartedAt == nil {
                        sessionStartedAt = time
                    }
                    if payload["model"] != nil { context = PublicModelIdentity.normalize(payload["model"] as? String) }
                    return
                }
                guard let total = sessionTotal(from: payload) else { return }
                let delta = min(remaining, max(0, total - prior))
                prior = total
                remaining -= delta
                let info = payload["info"] as? [String: Any]
                let explicit = (info?["model"] ?? payload["model"]) as? String
                if let name = PublicModelIdentity.normalize(explicit ?? context), delta > 0 {
                    if collectTotals { models[name, default: 0] += delta }
                    if let sessionStartedAt, time >= sessionStartedAt { onModel?(time, name) }
                }
            }
        }
        // Read metadata across the entire session without buffering large tool-output lines.
        let maximumLineBytes = 2 * 1024 * 1024
        var partial = Data()
        var discardingLine = false
        // Foundation may autorelease the backing buffer returned by FileHandle.
        // Drain each chunk before the next read during a multi-gigabyte scan.
        while remaining > 0 {
            let readChunk = autoreleasepool { () -> Bool in
                guard let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { return false }
                var start = chunk.startIndex
                while remaining > 0 && start < chunk.endIndex {
                    let newline = chunk[start...].firstIndex(of: 0x0A)
                    let end = newline ?? chunk.endIndex
                    if !discardingLine {
                        if partial.count + end - start <= maximumLineBytes {
                            partial.append(chunk[start..<end])
                        } else {
                            partial.removeAll(keepingCapacity: true)
                            discardingLine = true
                        }
                    }
                    guard let newline else { break }
                    if !discardingLine { process(partial) }
                    partial.removeAll(keepingCapacity: true)
                    discardingLine = false
                    start = chunk.index(after: newline)
                }
                return true
            }
            if !readChunk { break }
        }
        if remaining > 0, !discardingLine, !partial.isEmpty { process(partial) }
        return models
    }

    private func readSessionTotal(from url: URL, before date: Date) -> Int64 {
        guard let handle = try? PublicSourceSafety.openRegular(url) else { return 0 }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0 else { return 0 }

        // JSONL 按时间顺序追加。先用时间戳做字节级二分定位，再从午夜边界向前
        // 找最近一条 token_count；不会再把数 GB 文件整体读入 Data 和 String。
        var lower: UInt64 = 0
        var upper = size
        var firstAtOrAfterDate = size
        for _ in 0..<64 where lower < upper {
            let midpoint = lower + (upper - lower) / 2
            guard let header = lineHeaderAtOrAfter(
                offset: midpoint,
                fileSize: size,
                handle: handle
            ) else {
                upper = midpoint
                continue
            }
            if header.date < date {
                lower = max(midpoint + 1, header.startOffset + 1)
            } else {
                firstAtOrAfterDate = min(firstAtOrAfterDate, header.startOffset)
                upper = midpoint
            }
        }

        var cursor = firstAtOrAfterDate
        var inspectedLines = 0
        while cursor > 0, inspectedLines < 20_000,
              let line = previousLine(before: cursor, handle: handle) {
            inspectedLines += 1
            cursor = line.startOffset
            guard let timestamp = timestamp(from: line.prefix) else {
                if cursor == 0 { break }
                continue
            }
            if timestamp >= date {
                if cursor == 0 { break }
                continue
            }
            if eventType(from: line.prefix) == "token_count",
               let payload = parsedPayload(from: line),
               let total = sessionTotal(from: payload) {
                return total
            }
            if cursor == 0 { break }
        }
        return 0
    }

    private func lineHeaderAtOrAfter(
        offset: UInt64,
        fileSize: UInt64,
        handle: FileHandle
    ) -> (startOffset: UInt64, date: Date)? {
        var lineStart = offset
        if offset > 0 {
            var searchOffset = offset
            var foundStart: UInt64?
            while searchOffset < fileSize {
                let data: Data? = autoreleasepool {
                    try? handle.seek(toOffset: searchOffset)
                    return try? handle.read(upToCount: 256 * 1024)
                }
                guard let data,
                      !data.isEmpty else { break }
                if let newline = data.firstIndex(of: 0x0A) {
                    foundStart = searchOffset + UInt64(data.distance(from: data.startIndex, to: newline)) + 1
                    break
                }
                searchOffset += UInt64(data.count)
            }
            guard let foundStart, foundStart < fileSize else { return nil }
            lineStart = foundStart
        }
        try? handle.seek(toOffset: lineStart)
        guard let prefix = try? handle.read(upToCount: 512),
              !prefix.isEmpty,
              let date = timestamp(from: prefix) else { return nil }
        return (lineStart, date)
    }

    private func previousLine(
        before offset: UInt64,
        handle: FileHandle,
        maximumPrefixBytes: Int = 1024 * 1024
    ) -> PreviousLogLine? {
        guard offset > 0 else { return nil }
        var lineEnd = offset

        // 跳过文件末尾或上一行末尾的换行符。
        while lineEnd > 0 {
            try? handle.seek(toOffset: lineEnd - 1)
            guard let byte = try? handle.read(upToCount: 1)?.first else { return nil }
            if byte == 0x0A || byte == 0x0D {
                lineEnd -= 1
            } else {
                break
            }
        }
        guard lineEnd > 0 else { return nil }

        var searchEnd = lineEnd
        var lineStart: UInt64 = 0
        while searchEnd > 0 {
            let chunkSize: UInt64 = 256 * 1024
            let chunkStart = searchEnd > chunkSize ? searchEnd - chunkSize : 0
            let count = Int(searchEnd - chunkStart)
            let data: Data? = autoreleasepool {
                try? handle.seek(toOffset: chunkStart)
                return try? handle.read(upToCount: count)
            }
            guard let data else { return nil }
            if let newline = data.lastIndex(of: 0x0A) {
                lineStart = chunkStart
                    + UInt64(data.distance(from: data.startIndex, to: newline))
                    + 1
                break
            }
            searchEnd = chunkStart
        }

        let length = lineEnd - lineStart
        guard length > 0 else { return nil }
        try? handle.seek(toOffset: lineStart)
        let prefixLength = Int(min(length, UInt64(maximumPrefixBytes)))
        guard let prefix = try? handle.read(upToCount: prefixLength),
              !prefix.isEmpty else { return nil }
        return PreviousLogLine(
            startOffset: lineStart,
            byteLength: length,
            prefix: prefix
        )
    }

    private func timestamp(from data: Data) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return timestamp(from: data, fractional: fractional, basic: ISO8601DateFormatter())
    }

    private func timestamp(from data: Data, fractional: ISO8601DateFormatter, basic: ISO8601DateFormatter) -> Date? {
        let text = String(decoding: data.prefix(160), as: UTF8.self)
        guard let marker = text.range(of: "\"timestamp\":\"") else { return nil }
        let tail = text[marker.upperBound...]
        guard let end = tail.firstIndex(of: "\"") else { return nil }
        let raw = String(tail[..<end])
        return fractional.date(from: raw) ?? basic.date(from: raw)
    }

    private func eventType(from data: Data) -> String? {
        let text = String(decoding: data.prefix(4096), as: UTF8.self)
        guard let payloadMarker = text.range(of: "\"payload\":") else { return nil }
        let payloadText = text[payloadMarker.upperBound...]
        guard let typeMarker = payloadText.range(of: "\"type\":\"") else { return nil }
        let tail = payloadText[typeMarker.upperBound...]
        guard let end = tail.firstIndex(of: "\"") else { return nil }
        return String(tail[..<end])
    }

    private func parsedPayload(from line: PreviousLogLine) -> [String: Any]? {
        guard line.byteLength <= UInt64(line.prefix.count),
              let object = try? JSONSerialization.jsonObject(with: line.prefix) as? [String: Any] else {
            return nil
        }
        return object["payload"] as? [String: Any]
    }

    private func numericTokenCount(_ raw: Any?) -> Int64? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue < Double(Int64.max),
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        return number.int64Value
    }

    private func sessionTotal(from payload: [String: Any]) -> Int64? {
        guard let info = payload["info"] as? [String: Any],
              let totalUsage = info["total_token_usage"] as? [String: Any] else { return nil }
        return numericTokenCount(totalUsage["total_tokens"])
    }

    private func readLastTokenCount(from url: URL,scopeStart:Date? = nil) -> SessionTokenRecord? {
        guard let handle = try? PublicSourceSafety.openRegular(url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0 else { return nil }

        var cursor = size
        var latestEventType: String?
        var latestTokenPayload: [String: Any]?
        var currentTaskTokenPayload: [String: Any]?
        var latestBoundaryType: String?
        var latestModel: String?
        var inspectedLines = 0
        var inspectedLogicalBytes: UInt64 = 0
        while cursor > 0, inspectedLines < 20_000,
              let line = previousLine(before: cursor, handle: handle) {
            inspectedLines += 1
            inspectedLogicalBytes += line.byteLength
            cursor = line.startOffset
            if let scopeStart {
                guard let at=timestamp(from:line.prefix), at >= scopeStart, at <= Date() else { continue }
            }
            let header = String(decoding: line.prefix.prefix(256), as: UTF8.self)
            if latestModel == nil && header.contains("\"type\":\"turn_context\"") {
                latestModel = PublicModelIdentity.normalize(parsedPayload(from: line)?["model"] as? String)
            }
            guard let type = eventType(from: line.prefix) else {
                if cursor == 0 { break }
                continue
            }
            if latestEventType == nil { latestEventType = type }
            if type == "token_count", latestTokenPayload == nil {
                latestTokenPayload = parsedPayload(from: line)
            }
            if latestBoundaryType == nil,
               type == "task_started" || type == "task_complete" || type == "turn_aborted" {
                latestBoundaryType = type
                if type == "task_started" {
                    // 逆序扫描到 task_started 时，已经看到的最近 Token 才属于当前任务。
                    currentTaskTokenPayload = latestTokenPayload
                }
            }
            if latestBoundaryType != nil, latestTokenPayload != nil,
               latestModel != nil || type == "task_started" { break }
            // 老格式可能没有 task_started/task_complete。找到 Token 后最多回看 32 MB，
            // 避免每两秒刷新时沿着整个历史会话继续向前扫描。
            if latestTokenPayload != nil,
               latestBoundaryType == nil,
               inspectedLogicalBytes >= 32 * 1024 * 1024 {
                break
            }
            if cursor == 0 { break }
        }

        guard let latestTokenPayload,
              let info = latestTokenPayload["info"] as? [String: Any],
              let totalUsage = info["total_token_usage"] as? [String: Any],
              let sessionTotal = numericTokenCount(totalUsage["total_tokens"]) else {
            return nil
        }

        let isTaskTerminal = latestBoundaryType == "task_complete"
            || latestBoundaryType == "turn_aborted"
        let currentPayload: [String: Any]?
        if latestBoundaryType == "task_started" {
            currentPayload = currentTaskTokenPayload
        } else if isTaskTerminal {
            currentPayload = nil
        } else {
            currentPayload = latestTokenPayload
        }
        let currentInfo = currentPayload?["info"] as? [String: Any]
        let lastUsage = currentInfo?["last_token_usage"] as? [String: Any]
        let currentTotal = numericTokenCount(lastUsage?["total_tokens"]) ?? 0
        let context = numericTokenCount(info["model_context_window"]).flatMap(Int.init(exactly:))
        let sessionOutput = numericTokenCount(totalUsage["output_tokens"]) ?? 0
        return SessionTokenRecord(currentTaskTokens: currentTotal,
                                  sessionTotalTokens: sessionTotal,
                                  contextWindow: context,
                                  isTaskTerminal: isTaskTerminal,
                                  latestEventType: latestEventType,
                                  sessionOutputTokens: sessionOutput,
                                  model: PublicModelIdentity.normalize((info["model"] ?? latestTokenPayload["model"]) as? String ?? latestModel))
    }

    func selfTestTaskBoundary() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches",isDirectory:true)
            .appendingPathComponent("mac-control-token-boundary-\(UUID().uuidString).jsonl")
        let content = """
        {"payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":5469},"total_token_usage":{"total_tokens":9000}}}}
        {"payload":{"type":"task_started"}}

        """
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = content.data(using: .utf8) else { return false }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return false
        }
        guard let record = readLastTokenCount(from: url) else { return false }
        let modelLog = """
        {"timestamp":"2026-11-27T23:59:58Z","type":"session_meta","payload":{}}
        {"timestamp":"2026-11-27T23:59:59Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":80}}}}
        {"timestamp":"2026-11-28T01:00:00Z","type":"turn_context","payload":{"model":"gpt-5"}}
        {"timestamp":"2026-11-28T01:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":90}}}}
        {"timestamp":"2026-11-28T01:00:02Z","type":"turn_context","payload":{"model":"gpt-5-mini"}}
        {"timestamp":"2026-11-28T01:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":120}}}}
        """
        guard let dayStart = ISO8601DateFormatter().date(from: "2026-11-28T00:00:00Z"),
              (try? Data(modelLog.utf8).write(to: url)) != nil,
              readTodayModels(from: url, dayStart: dayStart, baseline: 30, cap: 90)
                == ["gpt-5": 60, "gpt-5-mini": 30] else { return false }
        var latestModel: String?
        let latestOnly = readTodayModels(from: url, dayStart: dayStart, baseline: 30, cap: 90,
                                         collectTotals: false, onModel: { _, name in latestModel = name })
        guard latestModel == "gpt-5-mini", latestOnly.isEmpty else { return false }
        let modelLines = modelLog.split(separator: "\n", omittingEmptySubsequences: false)
        let largeToolOutput = String(repeating: "x", count: 9 * 1024 * 1024)
        let longModelLog = ([String(modelLines[0]), largeToolOutput] + modelLines.dropFirst().map(String.init))
            .joined(separator: "\n")
        guard (try? Data(longModelLog.utf8).write(to: url)) != nil,
              readTodayModels(from: url, dayStart: dayStart, baseline: 30, cap: 90)
                == ["gpt-5": 60, "gpt-5-mini": 30] else { return false }
        for malformed in ["true", "-1", "12.5", "9223372036854775808"] {
            let invalid = "{\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"total_tokens\":\(malformed)}}}}\n"
            guard (try? Data(invalid.utf8).write(to:url)) != nil,
                  readLastTokenCount(from:url) == nil else { return false }
        }
        let overflowDay = DailyTokenLedger(dayKey: Self.dayKey(), carriedTokens: 1,
             sessions: ["a": DailySessionUsage(tokens:Int64.max,models:[:])])
        let overflowHistory = DurableTokenLedger(preservedOffset:1,sessionTotals:["a":Int64.max],initializedAt:Date())
        guard overflowDay.checkedTotal == nil, overflowHistory.checkedTotal == nil else { return false }
        let runningRecord = SessionTokenRecord(
            currentTaskTokens: 24_680,
            sessionTotalTokens: 90_000,
            contextWindow: 258_400,
            isTaskTerminal: false,
            latestEventType: "token_count"
        )
        let terminalRecord = SessionTokenRecord(
            currentTaskTokens: 24_680,
            sessionTotalTokens: 90_000,
            contextWindow: 258_400,
            isTaskTerminal: true,
            latestEventType: "task_complete"
        )
        return record.currentTaskTokens == 0
            && record.sessionTotalTokens == 9000
            && record.latestEventType == "task_started"
            && !record.isTaskTerminal
            && isEffectivelyRunning(runningRecord, modifiedAt: Date().addingTimeInterval(-120))
            && !isEffectivelyRunning(terminalRecord, modifiedAt: Date())
    }

    func selfTestLargeLogAndDailyCache() -> Bool {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches",isDirectory:true)
            .appendingPathComponent("mac-control-token-large-\(UUID().uuidString)", isDirectory: true)
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        let archive = root.appendingPathComponent("archive", isDirectory: true)
        let log = sessions.appendingPathComponent("rollout-2026-07-26T20-00-00-test.jsonl")
        let suiteName = "mac-control-token-cache-\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else { return false }
        defer {
            try? FileManager.default.removeItem(at: root)
            testDefaults.removePersistentDomain(forName: suiteName)
        }
        do {
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: Date())
        let beforeDay = dayStart.addingTimeInterval(-60)
        let afterDay = dayStart.addingTimeInterval(60)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let largeText = String(repeating: "x", count: 400 * 1024)
        let lines = [
            #"{"timestamp":"\#(iso.string(from: beforeDay))","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":10},"total_token_usage":{"total_tokens":100}}}}"#,
            #"{"timestamp":"\#(iso.string(from: beforeDay.addingTimeInterval(10)))","payload":{"type":"response_item","text":"\#(largeText)"}}"#,
            #"{"timestamp":"\#(iso.string(from: afterDay))","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":50},"total_token_usage":{"total_tokens":150},"model_context_window":258400}}}"#,
            #"{"timestamp":"\#(iso.string(from: afterDay.addingTimeInterval(10)))","payload":{"type":"task_complete","last_agent_message":"\#(largeText)"}}"#,
        ]
        guard let data = (lines.joined(separator: "\n") + "\n").data(using: .utf8) else {
            return false
        }
        do {
            try data.write(to: log, options: .atomic)
        } catch {
            return false
        }

        let terminal = readLastTokenCount(from: log)
        let baseline = readSessionTotal(from: log, before: dayStart)

        testDefaults.set(NSNumber(value: 9_999), forKey: Self.todayCacheKey)
        testDefaults.set(
            Self.dayKey(referenceDate: dayStart.addingTimeInterval(-86_400), calendar: calendar),
            forKey: Self.todayCacheDayKey
        )
        let rolloverMonitor = CodexTokenMonitor(
            sessionsURL: sessions,
            archivedSessionsURL: archive,
            defaults: testDefaults
        )
        let todayKey = Self.dayKey(referenceDate: dayStart, calendar: calendar)
        let crossedDay = rolloverMonitor.cachedTodayTotal == 0
        rolloverMonitor.cachedHistoricalTotal = 500
        rolloverMonitor.cachedTodayTotal = 200
        rolloverMonitor.cachedTodayDayKey = todayKey
        let acceptedPartial = rolloverMonitor.acceptStatistics(
            AggregateStatistics(
                historical: 1,
                dayKey: todayKey,
                scanComplete: false,
                sessionTotals: [:],
                dailySessions: ["session-a": DailySessionUsage(tokens: 100, models: ["gpt-5": 100])]
            )
        )
        let acceptedLower = rolloverMonitor.acceptStatistics(
            AggregateStatistics(
                historical: 400,
                dayKey: todayKey,
                scanComplete: true,
                sessionTotals: [:],
                dailySessions: ["session-b": DailySessionUsage(tokens: 50, models: ["gpt-5-mini": 50])]
            )
        )
        let restarted = CodexTokenMonitor(sessionsURL: sessions, archivedSessionsURL: archive,
                                          defaults: testDefaults)
        let restored = restarted.acceptStatistics(
            AggregateStatistics(
                historical: 400,
                dayKey: todayKey,
                scanComplete: true,
                sessionTotals: [:],
                dailySessions: [
                    "session-a": DailySessionUsage(tokens: 100, models: [:]),
                    "session-b": DailySessionUsage(tokens: 60, models: ["gpt-5-mini": 60])
                ]
            )
        )

        return baseline == 100
            && terminal?.sessionTotalTokens == 150
            && terminal?.currentTaskTokens == 0
            && terminal?.isTaskTerminal == true
            && terminal?.latestEventType == "task_complete"
            && crossedDay
            && acceptedPartial?.historical == 500
            && acceptedPartial?.today == 200
            && acceptedLower?.historical == 500
            && acceptedLower?.today == 250
            && restored?.today == 260
            // An unattributed replay must keep session A's previously credited model.
            && restarted.cachedTodayModels == ["gpt-5": 100, "gpt-5-mini": 60]
    }

    func selfTestDurableDeletedHistoryLedger() -> Bool {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches",isDirectory:true)
            .appendingPathComponent("mac-control-token-ledger-\(UUID().uuidString)", isDirectory: true)
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        let archive = root.appendingPathComponent("archive", isDirectory: true)
        let suiteName = "mac-control-token-ledger-\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else { return false }
        defer {
            try? FileManager.default.removeItem(at: root)
            testDefaults.removePersistentDomain(forName: suiteName)
        }
        do {
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        } catch { return false }

        func write(_ name: String, total: Int64) -> URL? {
            let url = sessions.appendingPathComponent(name)
            let line = "{\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"total_tokens\":10},\"total_token_usage\":{\"total_tokens\":\(total)}}}}\n"
            guard let data = line.data(using: .utf8) else { return nil }
            do { try data.write(to: url, options: .atomic); return url } catch { return nil }
        }
        guard let first = write("rollout-a.jsonl", total: 100),
              let second = write("rollout-b.jsonl", total: 200) else { return false }
        let monitor = CodexTokenMonitor(sessionsURL: sessions, archivedSessionsURL: archive,
                                        defaults: testDefaults)
        let newlyOnboarded = CodexTokenMonitor(sessionsURL: sessions,
            archivedSessionsURL:root.appendingPathComponent("not-yet-created"), defaults:testDefaults)
        guard newlyOnboarded.availableEventRoots() == [sessions] else { return false }
        let initial = monitor.reconcileDeletedHistory(legacyTotal: 1_000)
        guard initial.contains("total=1300") else { return false }

        // 模拟活跃 JSONL 正在写入且暂时没有完整 token_count。账本必须拒绝
        // 本轮扫描，不能把仍存在的会话转入 preservedOffset 后再次累计。
        guard let partial = "{\"payload\":".data(using: .utf8) else { return false }
        do { try partial.write(to: first, options: .atomic) } catch { return false }
        guard write("rollout-b.jsonl", total: 450) != nil else { return false }
        let incomplete = monitor.computeAggregateStatistics()
        guard !incomplete.scanComplete,
              monitor.acceptStatistics(incomplete)?.historical == 1_550,
              monitor.cachedHistoricalTotal == 1_550 else { return false }

        // 模拟应用在残缺日志仍存在时重启。增量必须已写入持久账本，且重启
        // 后再次扫描不能重复累计或退回旧值。
        let restarted = CodexTokenMonitor(sessionsURL: sessions, archivedSessionsURL: archive,
                                          defaults: testDefaults)
        let restartedIncomplete = restarted.computeAggregateStatistics()
        guard !restartedIncomplete.scanComplete,
              restarted.acceptStatistics(restartedIncomplete)?.historical == 1_550,
              restarted.cachedHistoricalTotal == 1_550,
              write("rollout-a.jsonl", total: 100) != nil else { return false }

        guard write("rollout-a.jsonl", total: 1_500) != nil else { return false }
        let grown = restarted.computeAggregateStatistics()
        _ = restarted.acceptStatistics(grown)
        guard restarted.cachedHistoricalTotal == 2_950 else { return false }

        try? FileManager.default.removeItem(at: second)
        let afterDeletion = restarted.computeAggregateStatistics()
        _ = restarted.acceptStatistics(afterDeletion)
        guard restarted.cachedHistoricalTotal == 2_950 else { return false }

        guard write("rollout-c.jsonl", total: 300) != nil else { return false }
        let afterNewSession = restarted.computeAggregateStatistics()
        _ = restarted.acceptStatistics(afterNewSession)
        return restarted.cachedHistoricalTotal == 3_250
            && FileManager.default.fileExists(atPath: first.path)
    }

    func aggregateDiagnosticReport() -> String {
        let startedAt = Date()
        let totals = autoreleasepool { computeAggregateStatistics() }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard let today = TokenCountMath.sum(totals.dailySessions.values.lazy.map(\.tokens)),
              totals.historical >= 0 else { return "用量数值超出可核验范围，原记录保留" }
        return "historical=\(totals.historical) today=\(today) "
            + "complete=\(totals.scanComplete) elapsed=\(String(format: "%.2f", elapsed))s"
    }
}

// MARK: - 功能注释：已停用的按键 HUD
// 兼容和自检实现；正常启动显式关闭监听，侧键修复不能重新打开。
