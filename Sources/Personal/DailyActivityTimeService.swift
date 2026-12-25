// MARK: - 功能模块：工作时长与周期比较
// 职责：计算今日、本周、本月、年度累计及昨日/上周/上月对比和运行区间。
// 主要入口：DailyActivityTimeService.start / sampleNow；DailyActivityStatistics
// 数据与边界：按人工操作、Codex 与 Antigravity Token 活动的区间并集计时。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import AppKit
import CoreGraphics
import Foundation
import IOKit

extension Notification.Name {
    static let dailyActivityTimeDidChange = Notification.Name("AppDailyActivityTimeDidChange")
}

struct DailyActivitySnapshot: Equatable {
    let dateKey: String
    let activeSeconds: TimeInterval
    let idleSeconds: TimeInterval?
    let isActive: Bool

    var compactText: String {
        let totalMinutes = max(0, Int(activeSeconds / 60))
        return String(format: "%dh %02dm", totalMinutes / 60, totalMinutes % 60)
    }
}

struct DailyActivitySummary: Equatable {
    let todaySeconds: TimeInterval
    let yesterdaySeconds: TimeInterval?
    let weekSeconds: TimeInterval
    let previousWeekSeconds: TimeInterval?
    let monthSeconds: TimeInterval
    let previousMonthSeconds: TimeInterval?
    let yearSeconds: TimeInterval
    let weeklyAverageSeconds: TimeInterval
    let yearlyAverageSeconds: TimeInterval
    let activeDayCount: Int

    var dailyAverageSeconds: TimeInterval {
        guard activeDayCount > 0 else { return 0 }
        return yearSeconds / Double(activeDayCount)
    }

    var yesterdayComparisonText: String {
        guard let yesterdaySeconds else { return "--" }
        return Self.comparisonText(current: todaySeconds, previous: yesterdaySeconds)
    }

    var weekComparisonText: String {
        guard let previousWeekSeconds else { return "--" }
        return Self.comparisonText(current: weekSeconds, previous: previousWeekSeconds)
    }

    var monthComparisonText: String {
        guard let previousMonthSeconds else { return "--" }
        return Self.comparisonText(current: monthSeconds, previous: previousMonthSeconds)
    }

    static func comparisonText(current: TimeInterval, previous: TimeInterval) -> String {
        let deltaMinutes = Int((current - previous) / 60)
        if deltaMinutes == 0 { return "0m" }
        let sign = deltaMinutes > 0 ? "+" : "−"
        let magnitude = abs(deltaMinutes)
        let value = magnitude < 60
            ? "\(magnitude)m"
            : String(format: "%dh %02dm", magnitude / 60, magnitude % 60)
        return sign + value
    }

    var dailyAverageText: String { Self.compactDuration(seconds: dailyAverageSeconds) }
    var weekTotalText: String { Self.compactDuration(seconds: weekSeconds) }
    var monthTotalText: String { Self.compactDuration(seconds: monthSeconds) }
    var yearTotalText: String { Self.compactDuration(seconds: yearSeconds) }
    var weeklyAverageText: String { Self.compactDuration(seconds: weeklyAverageSeconds) }
    var yearlyAverageText: String { Self.compactDuration(seconds: yearlyAverageSeconds) }

    static func compactDuration(seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int(seconds / 60))
        return String(format: "%dh %02dm", totalMinutes / 60, totalMinutes % 60)
    }
}

enum DailyActivityStatistics {

    // Seven local calendar days, not seven non-empty days. Missing is not zero.
    static func recentDays(secondsByDay: [String: TimeInterval], now: Date,
                           calendar: Calendar = .autoupdatingCurrent) -> [[String: Any]] {
        let today = calendar.startOfDay(for: now)
        return (0..<7).reversed().compactMap { offset -> [String: Any]? in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = dayKey(for: date, calendar: calendar)
            var row: [String: Any] = ["date": key]
            if let seconds = secondsByDay[key], seconds.isFinite, seconds >= 0 {
                row["seconds"] = seconds
                row["duration"] = DailyActivitySummary.compactDuration(seconds: seconds)
            }
            return row
        }
    }

    static func summary(secondsByDay: [String: TimeInterval], now: Date,
                        calendar: Calendar = .autoupdatingCurrent) -> DailyActivitySummary {
        let todayKey = dayKey(for: now, calendar: calendar)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        let yesterdayKey = yesterday.map { dayKey(for: $0, calendar: calendar) }
        let monthComponents = calendar.dateComponents([.year, .month], from: now)
        let monthPrefix = String(format: "%04d-%02d-", monthComponents.year ?? 0, monthComponents.month ?? 0)
        let monthEntries = secondsByDay.filter { $0.key.hasPrefix(monthPrefix) && $0.key <= todayKey }
        let monthSeconds = monthEntries.values.reduce(0) { $0 + max(0, $1) }
        let previousMonth = calendar.date(byAdding: .month, value: -1, to: calendar.dateInterval(of: .month, for: now)?.start ?? now) ?? now
        let previousMonthParts = calendar.dateComponents([.year, .month], from: previousMonth)
        let previousMonthPrefix = String(format: "%04d-%02d-", previousMonthParts.year ?? 0, previousMonthParts.month ?? 0)
        let previousMonthEntries = secondsByDay.filter { $0.key.hasPrefix(previousMonthPrefix) }
        let previousMonthSeconds = previousMonthEntries.isEmpty ? nil : previousMonthEntries.values.reduce(0) { $0 + max(0, $1) }

        let statisticsYearStart = startOfStatisticsYear(containing: now, calendar: calendar)
        let statisticsYearStartKey = dayKey(for: statisticsYearStart, calendar: calendar)
        let yearEntries = secondsByDay.filter {
            $0.key >= statisticsYearStartKey && $0.key <= todayKey && $0.value > 0
        }
        let yearSeconds = yearEntries.values.reduce(0) { $0 + max(0, $1) }
        var weekCalendar = calendar
        weekCalendar.firstWeekday = 2
        weekCalendar.minimumDaysInFirstWeek = 4
        let activeWeeks = Set(yearEntries.keys.compactMap { key -> String? in
            guard let date = date(from: key, calendar: calendar) else { return nil }
            let parts = weekCalendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
            guard let year = parts.yearForWeekOfYear, let week = parts.weekOfYear else { return nil }
            return String(format: "%04d-W%02d", year, week)
        }).count
        let weekStart = weekCalendar.dateInterval(of: .weekOfYear, for: now)?.start
            ?? calendar.startOfDay(for: now)
        let previousWeekStart = calendar.date(byAdding: .day, value: -7, to: weekStart) ?? weekStart
        let weekStartKey = dayKey(for: weekStart, calendar: calendar)
        let previousWeekStartKey = dayKey(for: previousWeekStart, calendar: calendar)
        let weekSeconds = secondsByDay.filter {
            $0.key >= weekStartKey && $0.key <= todayKey
        }.values.reduce(0) { $0 + max(0, $1) }
        let previousWeekEntries = secondsByDay.filter {
            $0.key >= previousWeekStartKey && $0.key < weekStartKey
                && $0.value.isFinite && $0.value >= 0
        }
        let previousWeekSeconds = previousWeekEntries.isEmpty ? nil
            : previousWeekEntries.values.reduce(0) { $0 + max(0, $1) }
        let allYears = Dictionary(grouping: secondsByDay.filter {
            $0.key <= todayKey && $0.value > 0
        }) { entry in
            String(entry.key.prefix(4))
        }
        let yearlyTotals = allYears.values.map { entries in
            entries.reduce(0) { $0 + max(0, $1.value) }
        }
        // 日均与周均共用本年统计范围；换月不重置，零记录日不计入分母。
        let activeDayCount = yearEntries.count
        return DailyActivitySummary(
            todaySeconds: max(0, secondsByDay[todayKey] ?? 0),
            yesterdaySeconds: yesterdayKey.flatMap { secondsByDay[$0] }.map { max(0, $0) },
            weekSeconds: weekSeconds,
            previousWeekSeconds: previousWeekSeconds,
            monthSeconds: monthSeconds,
            previousMonthSeconds: previousMonthSeconds,
            yearSeconds: yearSeconds,
            weeklyAverageSeconds: activeWeeks > 0 ? yearSeconds / Double(activeWeeks) : 0,
            yearlyAverageSeconds: yearlyTotals.isEmpty
                ? 0 : yearlyTotals.reduce(0, +) / Double(yearlyTotals.count),
            activeDayCount: activeDayCount
        )
    }

    static func startOfStatisticsYear(containing date: Date,
                                      calendar: Calendar = .autoupdatingCurrent) -> Date {
        let year = calendar.component(.year, from: date)
        return calendar.date(from: DateComponents(year: year, month: 1, day: 1))
            ?? calendar.startOfDay(for: date)
    }

    static func statisticsStart(containing date: Date,
                                calendar: Calendar = .autoupdatingCurrent) -> Date {
        let naturalYearStart = startOfStatisticsYear(containing: date, calendar: calendar)
        return naturalYearStart
    }

    private static func date(from key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private static func dayKey(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}

enum DailyActivityTimelineKind: Equatable {
    case manual
    case codex
    case antigravity
}

struct DailyActivityTimelineSegment: Equatable {
    let start: Date
    let end: Date
    let kind: DailyActivityTimelineKind
}

struct DailyActivityBreakdown: Equatable {
    let totalSeconds: TimeInterval
    let manualOnlySeconds: TimeInterval
    let codexSeconds: TimeInterval
    let antigravitySeconds: TimeInterval
    let timeline: [DailyActivityTimelineSegment]

    var totalText: String { DailyActivitySummary.compactDuration(seconds: totalSeconds) }
    var manualOnlyText: String { DailyActivitySummary.compactDuration(seconds: manualOnlySeconds) }
    var codexText: String { DailyActivitySummary.compactDuration(seconds: codexSeconds) }
    var antigravityText: String { DailyActivitySummary.compactDuration(seconds: antigravitySeconds) }
}

enum DailyActivityIntervalClassifier {
    /// Token 区间优先；人工区间只保留未与 Token 重叠的部分，因此各类永不重复。
    static func segments(manual: [CodexTokenActivityInterval],
                         codex: [CodexTokenActivityInterval],
                         antigravity: [CodexTokenActivityInterval] = [],
                         from start: Date, to end: Date) -> [DailyActivityTimelineSegment] {
        guard end > start else { return [] }
        let manual = clipped(manual, from: start, to: end)
        let codex = clipped(codex, from: start, to: end)
        let antigravity = clipped(antigravity, from: start, to: end)
        let boundaries = Set(([start, end]
            + manual.flatMap { [$0.start, $0.end] }
            + codex.flatMap { [$0.start, $0.end] }
            + antigravity.flatMap { [$0.start, $0.end] }))
            .sorted()
        var result: [DailyActivityTimelineSegment] = []
        for (left, right) in zip(boundaries, boundaries.dropFirst()) where right > left {
            let midpoint = left.addingTimeInterval(right.timeIntervalSince(left) / 2)
            let kind: DailyActivityTimelineKind?
            if codex.contains(where: { $0.start <= midpoint && midpoint < $0.end }) {
                kind = .codex
            } else if antigravity.contains(where: { $0.start <= midpoint && midpoint < $0.end }) {
                kind = .antigravity
            } else if manual.contains(where: { $0.start <= midpoint && midpoint < $0.end }) {
                kind = .manual
            } else {
                kind = nil
            }
            guard let kind else { continue }
            if let last = result.last, last.kind == kind, last.end == left {
                result[result.count - 1] = .init(start: last.start, end: right, kind: kind)
            } else {
                result.append(.init(start: left, end: right, kind: kind))
            }
        }
        return result
    }

    /// 时间轴保留各类原始区间，允许重叠，用分轨表达同时工作。
    static func independentSegments(manual: [CodexTokenActivityInterval],
                                    codex: [CodexTokenActivityInterval],
                                    antigravity: [CodexTokenActivityInterval] = [],
                                    from start: Date, to end: Date) -> [DailyActivityTimelineSegment] {
        clipped(manual, from: start, to: end).map {
            .init(start: $0.start, end: $0.end, kind: .manual)
        } + clipped(codex, from: start, to: end).map {
            .init(start: $0.start, end: $0.end, kind: .codex)
        } + clipped(antigravity, from: start, to: end).map {
            .init(start: $0.start, end: $0.end, kind: .antigravity)
        }
    }

    private static func clipped(_ intervals: [CodexTokenActivityInterval],
                                from start: Date, to end: Date) -> [CodexTokenActivityInterval] {
        intervals.compactMap {
            let clipped = CodexTokenActivityInterval(start: max(start, $0.start), end: min(end, $0.end))
            return clipped.end > clipped.start ? clipped : nil
        }
    }
}

/// 纯计算层：根据连续采样到的系统空闲时长累计人工操作时间。
/// Codex 工作时间由 token_count 增量日志独立回算，不再使用任务开始/结束信号。
/// 不读取按键内容，也不记录正在使用的 App。
struct DailyActivityAccumulator {
    private(set) var totalSeconds: TimeInterval
    private(set) var lastSampleAt: Date?
    private(set) var lastIdleSeconds: TimeInterval?
    private(set) var lastAddedIntervals: [CodexTokenActivityInterval] = []

    init(totalSeconds: TimeInterval = 0) {
        self.totalSeconds = max(0, totalSeconds)
    }

    mutating func resetBaseline(at now: Date, idleSeconds: TimeInterval?) {
        guard lastSampleAt.map({ now >= $0 }) ?? true else { return }
        lastSampleAt = now
        lastIdleSeconds = idleSeconds
    }

    @discardableResult
    mutating func sample(at now: Date, idleSeconds: TimeInterval?, suspended: Bool,
                         idleThreshold: TimeInterval = 5 * 60,
                         maximumSampleGap: TimeInterval = 2 * 60) -> TimeInterval {
        lastAddedIntervals = []
        // Duplicate/late samples must not move a valid baseline backwards.
        if let previousAt = lastSampleAt, now < previousAt { return 0 }
        let validIdle = idleSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        defer {
            lastSampleAt = now
            lastIdleSeconds = validIdle
        }
        guard let previousAt = lastSampleAt, !suspended, let validIdle else { return 0 }
        let elapsed = now.timeIntervalSince(previousAt)
        guard elapsed > 0, elapsed <= maximumSampleGap else { return 0 }

        // Only two portions are supported by the samples: the remaining idle
        // grace from the previous input, and the time since a new confirmed input.
        // Between them may be real idle time; never bridge it just because both
        // endpoint readings look active.
        if let previousIdle = lastIdleSeconds, previousIdle.isFinite, previousIdle >= 0 {
            let head = min(elapsed, max(0, idleThreshold - previousIdle))
            if head > 0 {
                lastAddedIntervals.append(.init(start: previousAt, end: previousAt.addingTimeInterval(head)))
            }
        }
        if validIdle <= elapsed, validIdle < idleThreshold, validIdle > 0 {
            let tail = now.addingTimeInterval(-validIdle)
            if let head = lastAddedIntervals.last, tail <= head.end {
                lastAddedIntervals[0] = .init(start: head.start, end: now)
            } else {
                lastAddedIntervals.append(.init(start: tail, end: now))
            }
        }
        let added = lastAddedIntervals.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
        totalSeconds += added
        return added
    }
}

// Sleep and screen lock overlap independently; waking does not unlock.
struct DailyActivitySuspension {
    enum Reason { case sleep, lock }
    private var sleeping = false
    private var locked = false
    var isSuspended: Bool { sleeping || locked }
    mutating func set(_ reason: Reason, active: Bool) {
        switch reason { case .sleep: sleeping = active; case .lock: locked = active }
    }
}

/// A manual duration cannot be assigned twice after a backward wall-clock or
/// local-day jump. When the clock becomes valid again, establish a new baseline
/// instead of counting the uncertain period in between.
struct DailyActivityClockGuard {
    enum Decision: Equatable { case sample, hold, rebase }
    private var needsFreshBaseline = false

    static func accepts(now: Date, previous: Date?, currentDay: String, observedDay: String) -> Bool {
        (previous.map { now >= $0 } ?? true) && observedDay >= currentDay
    }

    mutating func evaluate(now: Date, previous: Date?, currentDay: String, observedDay: String, zoneChanged: Bool = false) -> Decision {
        guard Self.accepts(now: now, previous: previous, currentDay: currentDay, observedDay: observedDay) else {
            needsFreshBaseline = true
            return .hold
        }
        if needsFreshBaseline || zoneChanged {
            needsFreshBaseline = false
            return .rebase
        }
        return .sample
    }
}

enum DailyActivityDaySplit {
    static func secondsOnNewDay(interval: CodexTokenActivityInterval?, now: Date,
                                calendar: Calendar = .autoupdatingCurrent) -> TimeInterval {
        guard let interval else { return 0 }
        let start = max(interval.start, calendar.startOfDay(for: now))
        return max(0, min(interval.end, now).timeIntervalSince(start))
    }
}

private struct DailyActivityLedger: Codable {
    var version = 4
    var legacySecondsByDay: [String: TimeInterval] = [:]
    var manualSecondsByDay: [String: TimeInterval] = [:]
    var tokenSecondsByDay: [String: TimeInterval] = [:]
    var antigravitySecondsByDay: [String: TimeInterval] = [:]
    var manualIntervals: [CodexTokenActivityInterval] = []

    var workSecondsByDay: [String: TimeInterval] = [:]

    private enum CodingKeys: String, CodingKey {
        case version, legacySecondsByDay, manualSecondsByDay, tokenSecondsByDay, antigravitySecondsByDay, manualIntervals
        case workSecondsByDay, secondsByDay
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        guard (1...4).contains(version) else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values,
                                                   debugDescription: "Unsupported activity ledger version")
        }
        legacySecondsByDay = try values.decodeIfPresent([String: TimeInterval].self,
                                                         forKey: .legacySecondsByDay)
            ?? values.decodeIfPresent([String: TimeInterval].self, forKey: .secondsByDay)
            ?? [:]
        manualSecondsByDay = try values.decodeIfPresent([String: TimeInterval].self,
                                                         forKey: .manualSecondsByDay) ?? [:]
        tokenSecondsByDay = try values.decodeIfPresent([String: TimeInterval].self,
                                                        forKey: .tokenSecondsByDay) ?? [:]
        antigravitySecondsByDay = try values.decodeIfPresent([String: TimeInterval].self,
                                                              forKey: .antigravitySecondsByDay) ?? [:]
        manualIntervals = try values.decodeIfPresent([CodexTokenActivityInterval].self,
                                                      forKey: .manualIntervals) ?? []
        workSecondsByDay = try values.decodeIfPresent([String: TimeInterval].self, forKey: .workSecondsByDay) ?? [:]
        version = 4
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(workSecondsByDay, forKey: .workSecondsByDay)
        try values.encode(version, forKey: .version)
        try values.encode(legacySecondsByDay, forKey: .legacySecondsByDay)
        try values.encode(manualSecondsByDay, forKey: .manualSecondsByDay)
        try values.encode(tokenSecondsByDay, forKey: .tokenSecondsByDay)
        try values.encode(antigravitySecondsByDay, forKey: .antigravitySecondsByDay)
        try values.encode(manualIntervals, forKey: .manualIntervals)
    }
}

/// 使用 IOHIDSystem 的 HIDIdleTime 和已有 Codex Token 监控链路，
/// 保留人工记录；按连续 Token 增长估算 Codex 工作时间。
/// 可在启动、唤醒或日志刷新后回算，不把打开的任务或锁屏本身当执行时长。
/// 只保存每天秒数与 Token 日志游标；不保存按键、鼠标位置或对话内容。
final class DailyActivityTimeService {
    static let shared = DailyActivityTimeService()

    static let idleThreshold: TimeInterval = 5 * 60
    static let sampleInterval: TimeInterval = 30
    static let tokenRefreshInterval: TimeInterval = 60

    private let ledgerStorage: ActivityLedgerStorage
    private var tokenStorageIssue: String?
    private var antigravityStorageIssue: String?
    var storageIssue: String? { ledgerStorage.issue ?? tokenStorageIssue ?? antigravityStorageIssue }
    private let tokenScanner: CodexTokenActivityScanner
    private let antigravityScanner: AntigravityTokenActivityScanner
    private let tokenQueue = DispatchQueue(label: "com.codex.x100.token-activity", qos: .utility)
    private var ledger = DailyActivityLedger()
    private var currentDayKey = ""
    private var accumulator = DailyActivityAccumulator()
    private var clockGuard = DailyActivityClockGuard()
    private var observedTimeZone = TimeZone.autoupdatingCurrent.identifier
    private var timer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var suspension = DailyActivitySuspension()
    private var isSuspended: Bool { suspension.isSuspended }
    private var isRunning = false
    private var tokenRefreshInProgress = false
    private var lastTokenRefreshUptime = -Double.infinity
    private var isTokenConsuming = false
    private var isAntigravityConsuming = false
    private var codexConsumingAuthorization: (() -> Bool)?
    private var antigravityConsumingAuthorization: (() -> Bool)?
    private var tokenIntervals: [CodexTokenActivityInterval] = []
    private var antigravityIntervals: [CodexTokenActivityInterval] = []
    struct CollectionAccess {
        let allowed: () -> Bool
        let allowsFile: (URL) -> Bool
        let allowsEvent: (Date) -> Bool
    }
    // Host supplies the shared policy; synthetic unit tests may use a local
    // fixture scanner with unrestricted fake roots.
    var collectionAccess: (String) -> CollectionAccess? = { _ in
        .init(allowed:{ true },allowsFile:{ _ in true },allowsEvent:{ _ in true })
    }
    private var manualScopeEnabled = false
    private var tokenScanReady = false
    private var lastPersistUptime = -Double.infinity

    private(set) var snapshot = DailyActivitySnapshot(
        dateKey: "", activeSeconds: 0, idleSeconds: nil, isActive: false
    )

    var summary: DailyActivitySummary {
        DailyActivityStatistics.summary(secondsByDay: combinedSecondsByDay(), now: Date())
    }

    // Token and device updates can flush the dock repeatedly between work samples.
    // Invalidate on each new ledger snapshot and at a calendar/clock boundary.
    private var dockStats: (minute: Int, zone: String, values: [String: Any])?

    func dockStatistics(now: Date) -> [String: Any] {
        let minute = Int(now.timeIntervalSince1970 / 60)
        let zone = TimeZone.autoupdatingCurrent.identifier
        if let cached = dockStats, cached.minute == minute, cached.zone == zone { return cached.values }
        let days = combinedSecondsByDay()
        let summary = DailyActivityStatistics.summary(secondsByDay: days, now: now)
        let values: [String: Any] = [
            "week": summary.weekTotalText, "month": summary.monthTotalText, "year": summary.yearTotalText,
            "averageDay": summary.dailyAverageText, "averageWeek": summary.weeklyAverageText,
            "averageYear": summary.yearlyAverageText,
            "recentDays": DailyActivityStatistics.recentDays(secondsByDay: days, now: now),
            "comparison": DailyActivitySameTimeComparison.values(secondsByDay: days,
                intervals: ledger.manualIntervals + tokenIntervals + antigravityIntervals, now: now)
        ]
        dockStats = (minute, zone, values)
        return values
    }

    var todayBreakdown: DailyActivityBreakdown {
        let now = Date()
        let calendar = Calendar.autoupdatingCurrent
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? now
        let timeline = DailyActivityIntervalClassifier.independentSegments(
            manual: ledger.manualIntervals,
            codex: tokenIntervals,
            antigravity: antigravityIntervals,
            from: start,
            to: min(now, end)
        )
        let total = combinedSeconds(for: Self.dayKey(for: now))
        let codex = max(0, ledger.tokenSecondsByDay[currentDayKey] ?? 0)
        let antigravity = max(0, ledger.antigravitySecondsByDay[currentDayKey] ?? 0)
        let agentUnion = CodexTokenActivityStatistics.snapshot(
            intervals: tokenIntervals + antigravityIntervals,
            now: min(now, end),
            earliest: start,
            calendar: calendar
        ).secondsByDay[currentDayKey] ?? max(codex, antigravity)
        return .init(totalSeconds: total,
                     manualOnlySeconds: max(0, total - agentUnion),
                     codexSeconds: codex,
                     antigravitySeconds: antigravity,
                     timeline: timeline)
    }

    init(fileURL: URL = AppDataDirectory.fileURL(named: "DailyActivityTime.json"),
         tokenScanner: CodexTokenActivityScanner = CodexTokenActivityScanner(),
         antigravityScanner: AntigravityTokenActivityScanner = AntigravityTokenActivityScanner()) {
        ledgerStorage = ActivityLedgerStorage(url: fileURL)
        self.tokenScanner = tokenScanner
        self.antigravityScanner = antigravityScanner
        loadLedger()
        let now = Date()
        currentDayKey = Self.dayKey(for: now)
        accumulator = DailyActivityAccumulator(totalSeconds: ledger.manualSecondsByDay[currentDayKey] ?? 0)
        // A restart while the wall clock is behind recorded activity must not
        // count the same detailed timeline again.
        if let latest = ledger.manualIntervals.lazy.filter({ $0.end > $0.start }).map(\.end).max(), latest > now {
            accumulator.resetBaseline(at: latest, idleSeconds: nil)
        }
        updateSnapshot(idleSeconds: nil)
    }

    func start() {
        guard !isRunning, ledgerStorage.issue == nil else { return }
        isRunning = true
        suspension = DailyActivitySuspension()
        // Same WindowServer session state used by the host's refresh scheduler.
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        suspension.set(.lock, active: session?["CGSSessionScreenIsLocked"] as? Bool == true)
        let now = Date()
        rolloverIfNeeded(at: now)
        manualScopeEnabled = UserDefaults.standard.bool(forKey:"manualWorkConsent")
        let idle = readSystemIdleSeconds()
        accumulator.resetBaseline(at: now, idleSeconds: idle)
        updateSnapshot(idleSeconds: idle)
        refreshTokenActivity(force: true)

        let timer = Timer(timeInterval: Self.sampleInterval, repeats: true) { [weak self] _ in
            self?.sampleNow()
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification,
                                                        object: nil, queue: .main) { [weak self] _ in
            self?.setSuspension(.sleep, active: true)
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification,
                                                        object: nil, queue: .main) { [weak self] _ in
            self?.setSuspension(.sleep, active: false)
        })

        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                                             object: nil, queue: .main) { [weak self] _ in
            self?.setSuspension(.lock, active: true)
        })
        distributedObservers.append(distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                                             object: nil, queue: .main) { [weak self] _ in
            self?.setSuspension(.lock, active: false)
        })
    }

    func stop() {
        guard isRunning else { return }
        sampleNow()
        timer?.invalidate()
        timer = nil
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        workspaceObservers.forEach { workspace.removeObserver($0) }
        distributedObservers.forEach { distributed.removeObserver($0) }
        workspaceObservers.removeAll()
        distributedObservers.removeAll()
        isRunning = false
        updateSnapshot(idleSeconds: nil)
        persistLedger(force: true)
        NotificationCenter.default.post(name: .dailyActivityTimeDidChange, object: self)
    }

    func sampleNow() {
        guard isRunning, ledgerStorage.issue == nil else { return }
        let now = Date()
        let observedDay = Self.dayKey(for: now)
        let zone = TimeZone.autoupdatingCurrent.identifier
        let decision = clockGuard.evaluate(now: now, previous: accumulator.lastSampleAt,
                                          currentDay: currentDayKey, observedDay: observedDay, zoneChanged: zone != observedTimeZone)
        observedTimeZone = zone
        if decision == .hold {
            // Show the already-confirmed total for the wall date, without
            // rotating, persisting or accumulating into a past day.
            updateSnapshot(idleSeconds: nil, observedDay: observedDay, clockValid: false)
            NotificationCenter.default.post(name: .dailyActivityTimeDidChange, object: self)
            return
        }
        let requestedManual = UserDefaults.standard.bool(forKey:"manualWorkConsent")
        let scopeChanged = manualScopeEnabled != requestedManual
        manualScopeEnabled = requestedManual
        let idle = readSystemIdleSeconds()
        if decision == .rebase || scopeChanged {
            rolloverIfNeeded(at: now)
            accumulator.resetBaseline(at: now, idleSeconds: idle)
            updateSnapshot(idleSeconds: idle)
            refreshTokenActivity(force: true)
            NotificationCenter.default.post(name: .dailyActivityTimeDidChange, object: self)
            return
        }
        // Sample the old baseline first, splitting only confirmed activity at midnight.
        let added = accumulator.sample(at: now, idleSeconds: idle, suspended: isSuspended,
                                       idleThreshold: Self.idleThreshold)
        let intervals = accumulator.lastAddedIntervals
        for interval in intervals { appendManualInterval(interval) }
        let crossedDay = Self.dayKey(for: now) != currentDayKey
        if crossedDay {
            let moved = min(added, intervals.reduce(0) {
                $0 + DailyActivityDaySplit.secondsOnNewDay(interval: $1, now: now)
            })
            rolloverIfNeeded(at: now, movedSeconds: moved, idleSeconds: idle, persistImmediately: false)
        }
        if added > 0 { ledger.manualSecondsByDay[currentDayKey] = accumulator.totalSeconds }
        if added > 0, tokenScanReady {
            let calendar = Calendar.autoupdatingCurrent
            let start = calendar.startOfDay(for: intervals.first?.start ?? now)
            updateWorkTotals(since: min(start, calendar.startOfDay(for: now)), now: now)
        }
        updateSnapshot(idleSeconds: idle)
        refreshTokenActivity(force: false)
        if crossedDay || added > 0 || ProcessInfo.processInfo.systemUptime - lastPersistUptime >= 60 {
            persistLedger(force: crossedDay)
        }
        NotificationCenter.default.post(name: .dailyActivityTimeDidChange, object: self)
    }

    private func setSuspension(_ reason: DailyActivitySuspension.Reason, active: Bool) {
        let wasSuspended = isSuspended
        var next = suspension
        next.set(reason, active: active)
        if !wasSuspended && next.isSuspended {
            sampleNow()
            suspension = next
            accumulator.resetBaseline(at: Date(), idleSeconds: nil)
            updateSnapshot(idleSeconds: nil)
            persistLedger(force: true)
            NotificationCenter.default.post(name: .dailyActivityTimeDidChange, object: self)
        } else if wasSuspended && !next.isSuspended {
            suspension = next
            let now = Date()
            rolloverIfNeeded(at: now)
            let idle = readSystemIdleSeconds()
            accumulator.resetBaseline(at: now, idleSeconds: idle)
            updateSnapshot(idleSeconds: idle)
            NotificationCenter.default.post(name: .dailyActivityTimeDidChange, object: self)
        } else {
            suspension = next
        }
    }

    private func rolloverIfNeeded(at now: Date, movedSeconds: TimeInterval = 0, idleSeconds: TimeInterval? = nil, persistImmediately: Bool = true) {
        let key = Self.dayKey(for: now)
        guard key != currentDayKey,
              DailyActivityClockGuard.accepts(now: now, previous: accumulator.lastSampleAt,
                                             currentDay: currentDayKey, observedDay: key) else { return }
        let previous = max(0, accumulator.totalSeconds - movedSeconds)
        if previous > 0 || ledger.manualSecondsByDay[currentDayKey] != nil { ledger.manualSecondsByDay[currentDayKey] = previous }
        currentDayKey = key
        accumulator = DailyActivityAccumulator(totalSeconds: (ledger.manualSecondsByDay[key] ?? 0) + movedSeconds)
        accumulator.resetBaseline(at: now, idleSeconds: idleSeconds)
        if accumulator.totalSeconds > 0 || ledger.manualSecondsByDay[key] != nil { ledger.manualSecondsByDay[key] = accumulator.totalSeconds }
        // 日汇总长期保留用于跨年平均；分段仅保留近期悬停所需范围。
        pruneLedger(keepingSummaryDays: 2_000, keepingDetailedDays: 400, relativeTo: now)
        if persistImmediately { persistLedger(force: true) }
    }

    private func updateSnapshot(idleSeconds: TimeInterval?, observedDay: String? = nil, clockValid: Bool = true) {
        dockStats = nil
        let now = Date()
        let actualDay = observedDay ?? Self.dayKey(for: now)
        let valid = clockValid && DailyActivityClockGuard.accepts(now: now, previous: accumulator.lastSampleAt,
            currentDay: currentDayKey, observedDay: actualDay)
        let key = actualDay
        let combined = combinedSeconds(for: key)
        snapshot = DailyActivitySnapshot(
            dateKey: key,
            activeSeconds: combined,
            idleSeconds: idleSeconds,
            isActive: valid && isRunning && ((codexConsumingAuthorization?() == true && isTokenConsuming) ||
                (antigravityConsumingAuthorization?() == true && isAntigravityConsuming) || (!isSuspended && (idleSeconds ?? .infinity) < Self.idleThreshold))
        )
    }

    func collectionDidChange() {
        guard isRunning else { return }
        updateSnapshot(idleSeconds:readSystemIdleSeconds())
        NotificationCenter.default.post(name:.dailyActivityTimeDidChange,object:self)
    }

    private func refreshTokenActivity(force: Bool) {
        let uptime = ProcessInfo.processInfo.systemUptime
        let now = Date()
        guard !tokenRefreshInProgress,
              DailyActivityClockGuard.accepts(now: now, previous: accumulator.lastSampleAt,
                currentDay: currentDayKey, observedDay: Self.dayKey(for: now)),
              force || uptime - lastTokenRefreshUptime >= Self.tokenRefreshInterval else { return }
        tokenRefreshInProgress = true
        lastTokenRefreshUptime = uptime
        let codex = collectionAccess("Codex"), antigravity = collectionAccess("Antigravity")
        tokenQueue.async { [weak self] in
            guard let self else { return }
            let codexResult = Result {
                if let codex, codex.allowed() {
                    return try self.tokenScanner.refresh(allowed:codex.allowed,allowsFile:codex.allowsFile,allowsEvent:codex.allowsEvent)
                }
                return self.tokenScanner.recordedSnapshot()
            }
            let antigravityResult = Result {
                if let antigravity, antigravity.allowed() {
                    return try self.antigravityScanner.refresh(allowed:antigravity.allowed,allowsFile:antigravity.allowsFile,allowsEvent:antigravity.allowsEvent)
                }
                return self.antigravityScanner.recordedSnapshot()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.tokenRefreshInProgress = false
                let now = Date()
                guard self.isRunning,
                      DailyActivityClockGuard.accepts(now: now, previous: self.accumulator.lastSampleAt,
                        currentDay: self.currentDayKey, observedDay: Self.dayKey(for: now)) else { return }
                switch codexResult {
                case .success(let value):
                    self.tokenStorageIssue = nil
                    self.ledger.tokenSecondsByDay = Self.preserveConfirmedTotals(self.ledger.tokenSecondsByDay, new: value.secondsByDay)
                    self.tokenIntervals = value.intervals
                    self.isTokenConsuming = codex?.allowed() == true && value.isConsuming()
                    self.codexConsumingAuthorization = self.isTokenConsuming ? codex?.allowed : nil
                case .failure(let error):
                    self.tokenStorageIssue = error.localizedDescription
                    self.isTokenConsuming = false
                }
                switch antigravityResult {
                case .success(let value):
                    self.antigravityStorageIssue = nil
                    self.ledger.antigravitySecondsByDay = Self.preserveConfirmedTotals(self.ledger.antigravitySecondsByDay, new: value.secondsByDay)
                    self.antigravityIntervals = value.intervals
                    self.isAntigravityConsuming = antigravity?.allowed() == true && value.isConsuming()
                    self.antigravityConsumingAuthorization = self.isAntigravityConsuming ? antigravity?.allowed : nil
                case .failure(let error):
                    self.antigravityStorageIssue = error.localizedDescription
                    self.isAntigravityConsuming = false
                }
                self.tokenScanReady = true
                self.updateWorkTotals(since: DailyActivityStatistics.statisticsStart(containing: now), now: now)
                self.updateSnapshot(idleSeconds: self.readSystemIdleSeconds())
                self.persistLedger(force: true)
                NotificationCenter.default.post(name: .dailyActivityTimeDidChange, object: self)
            }
        }
    }

    private func updateWorkTotals(since start: Date, now: Date) {
        let work = CodexTokenActivityStatistics.snapshot(
            intervals: ledger.manualIntervals + tokenIntervals + antigravityIntervals,
            now: now, earliest: start
        )
        ledger.workSecondsByDay = Self.preserveConfirmedTotals(ledger.workSecondsByDay, new: work.secondsByDay)
    }

    // A partial retry or missing historical log is not evidence that previously
    // confirmed work should be erased. Recovered intervals may increase it;
    // only an explicit correction of the stored ledger can lower the bound.
    static func preserveConfirmedTotals(_ saved: [String: TimeInterval], new: [String: TimeInterval]) -> [String: TimeInterval] {
        saved.merging(new.filter { $0.value.isFinite && $0.value >= 0 }, uniquingKeysWith: max)
    }

    // Old summary-only days give a lower bound when the overlap cannot be recovered.
    private func combinedSeconds(for key: String) -> TimeInterval {
        max(ledger.workSecondsByDay[key] ?? 0,
            ledger.manualSecondsByDay[key] ?? 0,
            ledger.tokenSecondsByDay[key] ?? 0,
            ledger.antigravitySecondsByDay[key] ?? 0)
    }

    private func combinedSecondsByDay() -> [String: TimeInterval] {
        ledger.workSecondsByDay.merging(ledger.manualSecondsByDay, uniquingKeysWith: max)
            .merging(ledger.tokenSecondsByDay, uniquingKeysWith: max)
            .merging(ledger.antigravitySecondsByDay, uniquingKeysWith: max)
    }

    private func appendManualInterval(_ interval: CodexTokenActivityInterval) {
        if let last = ledger.manualIntervals.last, interval.start <= last.end {
            ledger.manualIntervals[ledger.manualIntervals.count - 1] = .init(
                start: last.start, end: max(last.end, interval.end)
            )
        } else {
            ledger.manualIntervals.append(interval)
        }
    }

    private func readSystemIdleSeconds() -> TimeInterval? {
        guard UserDefaults.standard.bool(forKey:"manualWorkConsent") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(
            service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber else { return nil }
        return max(0, value.doubleValue / 1_000_000_000)
    }

    private func loadLedger() {
        if let decoded = ledgerStorage.load(DailyActivityLedger.self) { ledger = decoded }
    }

    private func persistLedger(force: Bool) {
        guard ledgerStorage.issue == nil else { return }
        if !force, ProcessInfo.processInfo.systemUptime - lastPersistUptime < 30 { return }
        do {
            try ledgerStorage.save(ledger)
            lastPersistUptime = ProcessInfo.processInfo.systemUptime
        } catch {
            NSLog("工作时间保存失败：%@", error.localizedDescription)
        }
    }

    private func pruneLedger(keepingSummaryDays: Int, keepingDetailedDays: Int, relativeTo now: Date) {
        let calendar = Calendar.autoupdatingCurrent
        guard let summaryCutoff = calendar.date(byAdding: .day, value: -keepingSummaryDays, to: now),
              let detailedCutoff = calendar.date(byAdding: .day, value: -keepingDetailedDays, to: now) else { return }
        let cutoffKey = Self.dayKey(for: summaryCutoff)
        ledger.workSecondsByDay = ledger.workSecondsByDay.filter { $0.key >= cutoffKey }
        ledger.legacySecondsByDay = ledger.legacySecondsByDay.filter { $0.key >= cutoffKey }
        ledger.manualSecondsByDay = ledger.manualSecondsByDay.filter { $0.key >= cutoffKey }
        ledger.tokenSecondsByDay = ledger.tokenSecondsByDay.filter { $0.key >= cutoffKey }
        ledger.antigravitySecondsByDay = ledger.antigravitySecondsByDay.filter { $0.key >= cutoffKey }
        ledger.manualIntervals.removeAll { $0.end < detailedCutoff }
    }

    private static func dayKey(for date: Date) -> String {
        let components = Calendar.autoupdatingCurrent.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}

/// Today's confirmed duration versus the same wall-clock cutoff on comparable dates.
/// A daily total alone cannot reconstruct time-of-day history: missing detail stays missing.
enum DailyActivitySameTimeComparison {
    static func values(secondsByDay: [String: TimeInterval], intervals: [CodexTokenActivityInterval],
                       now: Date, calendar: Calendar = .autoupdatingCurrent) -> [String] {
        let dateParts = calendar.dateComponents([.hour, .minute, .second], from: now)
        func key(_ date: Date) -> String {
            let c = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
        }
        let today = max(0, secondsByDay[key(now)] ?? 0)
        let dates = [calendar.date(byAdding: .day, value: -1, to: now),
                     calendar.date(byAdding: .day, value: -7, to: now),
                     calendar.date(byAdding: .month, value: -1, to: now)]
        return dates.enumerated().map { index, date in
            guard let date,
                  index != 2 || calendar.component(.day, from: date) == calendar.component(.day, from: now),
                  let expected = secondsByDay[key(date)], expected.isFinite, expected >= 0,
                  let cutoff = calendar.date(bySettingHour: dateParts.hour!, minute: dateParts.minute!,
                                             second: dateParts.second!, of: date, matchingPolicy: .strict),
                  calendar.isDate(cutoff, inSameDayAs: date),
                  let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) else { return "--" }
            let start = calendar.startOfDay(for: date)
            let complete = CodexTokenActivityStatistics.snapshot(intervals: intervals, now: end,
                                                                 earliest: start, calendar: calendar)
            let measured = complete.secondsByDay[key(date)] ?? 0
            guard abs(measured - expected) < 1.5 else { return "--" }
            // The intervals are already merged and limited to this day.
            let partialSeconds = complete.intervals.reduce(0.0) { seconds, interval in
                seconds + max(0, min(cutoff, interval.end).timeIntervalSince(interval.start))
            }
            return DailyActivitySummary.comparisonText(current: today, previous: partialSeconds)
        }
    }
}
