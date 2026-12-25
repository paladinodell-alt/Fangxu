// MARK: - 功能模块：Codex Token 活动扫描
// 职责：以累计 Token 增长计算工作时长，跨会话重叠只计一次。
// 主要入口：CodexTokenActivityScanner.refresh；CodexTokenActivityStatistics.snapshot
// 数据与边界：区分历史基线与新增消耗；只读会话来源，持久化独立扫描进度，不用持续开机时间代替工作。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation
import Darwin
import CoreFoundation
#if canImport(IslandKit)
import IslandKit
#endif

struct CodexTokenActivityInterval: Codable, Equatable {
    let start: Date
    let end: Date
}

struct CodexTokenActivitySnapshot: Equatable {
    let secondsByDay: [String: TimeInterval]
    let latestConsumptionAt: Date?
    let intervals: [CodexTokenActivityInterval]

    func isConsuming(at now: Date = Date(), timeout: TimeInterval = 5 * 60) -> Bool {
        guard let latestConsumptionAt else { return false }
        let age = now.timeIntervalSince(latestConsumptionAt)
        return age >= 0 && age <= timeout
    }
}

/// 只根据 token_count 中已确认的累计 Token 增长建立活跃区间。
/// 重复通知、计数器回退、超长无消耗间隔都不会自动计时。
struct CodexTokenActivityTimeline {
    private(set) var previousTimestamp: Date?
    private(set) var previousTotal: Int64?
    private(set) var intervals: [CodexTokenActivityInterval] = []

    init(previousTimestamp: Date? = nil, previousTotal: Int64? = nil,
         intervals: [CodexTokenActivityInterval] = []) {
        self.previousTimestamp = previousTimestamp
        self.previousTotal = previousTotal
        self.intervals = intervals
    }

    mutating func observe(timestamp: Date, totalTokens: Int64,
                          maximumGap: TimeInterval = 5 * 60) {
        guard totalTokens >= 0 else { return }
        if let previousTimestamp {
            guard timestamp >= previousTimestamp else { return }
            if timestamp == previousTimestamp {
                previousTotal = max(previousTotal ?? 0, totalTokens)
                return
            }
        }
        defer {
            previousTimestamp = timestamp
            previousTotal = totalTokens
        }
        guard let previousTimestamp,
              let previousTotal,
              totalTokens > previousTotal else { return }
        intervals.record(from: previousTimestamp, to: timestamp, maximumGap: maximumGap)
    }
}

private extension Array where Element == CodexTokenActivityInterval {
    mutating func record(from start: Date, to end: Date, maximumGap: TimeInterval) {
        let gap = end.timeIntervalSince(start)
        guard gap > 0, gap <= maximumGap else { return }
        if let last, start <= last.end {
            self[count - 1] = .init(start: last.start, end: Swift.max(last.end, end))
        } else {
            append(.init(start: start, end: end))
        }
    }
}

enum CodexTokenActivityStatistics {
    static func snapshot(intervals: [CodexTokenActivityInterval], now: Date,
                         earliest: Date, calendar: Calendar = .autoupdatingCurrent)
        -> CodexTokenActivitySnapshot {
        // Ignore intervals outside the requested window before sorting.
        let valid = intervals.filter { $0.start < now && $0.end > earliest && $0.end > $0.start }
            .sorted { lhs, rhs in
                lhs.start == rhs.start ? lhs.end < rhs.end : lhs.start < rhs.start
            }
        var merged: [CodexTokenActivityInterval] = []
        for interval in valid {
            let clipped = CodexTokenActivityInterval(start: max(interval.start, earliest),
                                                     end: min(interval.end, now))
            guard clipped.end > clipped.start else { continue }
            if let last = merged.last, clipped.start <= last.end {
                merged[merged.count - 1] = .init(start: last.start, end: max(last.end, clipped.end))
            } else {
                merged.append(clipped)
            }
        }

        var secondsByDay: [String: TimeInterval] = [:]
        for interval in merged {
            var cursor = interval.start
            while cursor < interval.end {
                let dayStart = calendar.startOfDay(for: cursor)
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) else { break }
                let end = min(interval.end, nextDay)
                secondsByDay[dayKey(for: cursor, calendar: calendar), default: 0] += end.timeIntervalSince(cursor)
                cursor = end
            }
        }
        return .init(secondsByDay: secondsByDay,
                     latestConsumptionAt: merged.last?.end,
                     intervals: merged)
    }

    private static func dayKey(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}

// 只缓存已合并的统计结果；不缓存跨越当前时刻的区间，防止未来时间被截断后固化。
private struct ActivitySnapshotCache {
    let value: CodexTokenActivitySnapshot
    let asOf: Date
    let earliest: Date
    let calendar: Calendar
    let zone: String

    func matches(_ current: Date, _ cutoff: Date, _ requested: Calendar) -> Bool {
        current >= asOf && earliest == cutoff && calendar == requested && zone == requested.timeZone.identifier
    }
}

private struct CodexTokenActivityLedger: Codable, Equatable {
    struct Cursor: Codable, Equatable {
        var offset: UInt64 = 0
        var modifiedAt: TimeInterval = 0
        var prefix = ""
        var tail = ""
        var previousTimestamp: Date?
        var previousTotal: Int64?
        var intervals: [CodexTokenActivityInterval] = []
    }

    var version = 4
    var files: [String: Cursor] = [:]
}

// MARK: - 功能模块：Antigravity（反重力）Token 活动扫描
// 职责：只读扫描 ~/.gemini/antigravity/brain 下的 transcript.jsonl，以会话步进活动计算工作时长，跨会话重叠只计一次。
// 主要入口：AntigravityTokenActivityScanner.refresh

/// 从 Antigravity transcript.jsonl 的对话步骤提取活跃区间。
/// 用户输入（USER_INPUT）建立新一轮基线，不把等待用户阅读/输入的间隔算作 Antigravity 工作时间；
/// 随后的 PLANNER_RESPONSE 与 GENERIC 步骤若距上一步不超过 5 分钟，则计入活跃区间。
struct AntigravityTokenActivityTimeline {
    private(set) var previousTimestamp: Date?
    private(set) var intervals: [CodexTokenActivityInterval] = []

    init(previousTimestamp: Date? = nil,
         intervals: [CodexTokenActivityInterval] = []) {
        self.previousTimestamp = previousTimestamp
        self.intervals = intervals
    }

    mutating func observe(timestamp: Date,
                          type: String?,
                          hasTokenUsage: Bool,
                          maximumGap: TimeInterval = 5 * 60) {
        if let previousTimestamp, timestamp < previousTimestamp { return }
        switch type {
        case "USER_INPUT":
            previousTimestamp = timestamp
        case "ERROR_MESSAGE":
            previousTimestamp = nil
        case "PLANNER_RESPONSE", "GENERIC":
            defer { previousTimestamp = timestamp }
            guard type == "GENERIC" || hasTokenUsage,
                  let previousTimestamp else { return }
            intervals.record(from: previousTimestamp, to: timestamp, maximumGap: maximumGap)
        default:
            break
        }
    }
}

typealias CodexTokenActivityScanner = ActivityScanner<CodexTokenActivityTimeline>
typealias AntigravityTokenActivityScanner = ActivityScanner<AntigravityTokenActivityTimeline>

/// Only file discovery and activity interpretation differ. Each scanner owns its ledger and cache.
protocol ActivityLogTimeline {
    static var filename: String { get }
    static var defaultRoots: [String] { get }
    static var usesCumulativeTokens: Bool { get }
    static func candidates(roots: [URL], cutoff: Date, tracked: (String) -> Bool, allowed:()->Bool) -> [URL]
    init(previousTimestamp: Date?, previousTotal: Int64?, intervals: [CodexTokenActivityInterval])
    var previousTimestamp: Date? { get }
    var previousTotal: Int64? { get }
    var intervals: [CodexTokenActivityInterval] { get }
    mutating func ingest(_ line: Data, parseDate: (String) -> Date?, maximumGap: TimeInterval)
}

final class ActivityScanner<Timeline: ActivityLogTimeline> {
    static var filename: String { Timeline.filename }
    static var maximumGap: TimeInterval { 5 * 60 }

    private let roots: [URL]
    private let ledgerURL: URL
    private let ledgerStorage: ActivityLedgerStorage
    private var didLoad = false
    private var cached: ActivitySnapshotCache?
    private let now: () -> Date
    private var ledger = CodexTokenActivityLedger()
    private let fractionalISO = ISO8601DateFormatter()
    private let basicISO = ISO8601DateFormatter()

    init(roots: [URL]? = nil,
         ledgerURL: URL = AppDataDirectory.fileURL(named: filename, migrateLegacy: false),
         now: @escaping () -> Date = Date.init) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.ledgerURL = ledgerURL
        self.roots = roots ?? Timeline.defaultRoots.map { home.appendingPathComponent($0, isDirectory: true) }
        ledgerStorage = ActivityLedgerStorage(url: ledgerURL)
        self.now = now
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        basicISO.formatOptions = [.withInternetDateTime]
    }

    /// Own persisted work ledger only. Does not discover or open source logs,
    /// replay old data, trim/persist old history, or create a new checkpoint.
    func recordedSnapshot(calendar: Calendar = .autoupdatingCurrent) -> CodexTokenActivitySnapshot {
        if !didLoad { autoreleasepool { load() }; didLoad = true }
        let current = now()
        let yearStart = DailyActivityStatistics.statisticsStart(containing: current, calendar: calendar)
        let yesterday = calendar.date(byAdding:.day,value:-1,to:calendar.startOfDay(for:current)) ?? yearStart
        let earliest=min(yearStart,yesterday)
        if let cached, cached.matches(current,earliest,calendar) { return cached.value }
        let intervals=ledger.files.values.flatMap(\.intervals)
        let result=CodexTokenActivityStatistics.snapshot(intervals:intervals,
           now:current, earliest:earliest, calendar:calendar)
        cached=intervals.contains(where:{ $0.end > current }) ? nil :
            ActivitySnapshotCache(value:result,asOf:current,earliest:earliest,calendar:calendar,zone:calendar.timeZone.identifier)
        return result
    }

    func refresh(calendar: Calendar = .autoupdatingCurrent,
                 allowed: () -> Bool = { true }, allowsFile: (URL) -> Bool = { _ in true },
                 allowsEvent: (Date) -> Bool = { _ in true }) throws -> CodexTokenActivitySnapshot {
        guard allowed() else { return recordedSnapshot(calendar:calendar) }
        if !didLoad {
            autoreleasepool { load() }
            didLoad = true
        }
        try ledgerStorage.checkWritable()
        let current = now()
        let yearStart = DailyActivityStatistics.statisticsStart(containing: current, calendar: calendar)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: current))
            ?? yearStart
        let earliest = min(yearStart, yesterday)
        let candidateCutoff = earliest.addingTimeInterval(-Self.maximumGap)

        let checkpoint = ledger
        do {
            let files = Timeline.candidates(roots: roots, cutoff: candidateCutoff, tracked: { ledger.files[PublicSourceSafety.fileKey($0)] != nil },allowed:allowed)
            for file in files {
                guard allowed() else { ledger = checkpoint; return recordedSnapshot(calendar:calendar) }
                guard allowsFile(file) else { continue }
                try autoreleasepool { try scan(file, allowed:allowed, allowsEvent:allowsEvent) }
            }
            guard allowed() else { ledger = checkpoint; return recordedSnapshot(calendar:calendar) }

            // 首次升级重放本年全部 Token 记录；游标和区间持久化后，
            // 后续刷新只读取新增日志尾部，不重复扫描全年大文件。
            let present = FileManager.default.fileExists(atPath: ledgerURL.path)
            if present, let cached, cached.matches(current, earliest, calendar), ledger == checkpoint {
                return cached.value
            }
            for key in ledger.files.keys where ledger.files[key]?.intervals.contains(where: { $0.end <= earliest }) == true {
                ledger.files[key]?.intervals.removeAll { $0.end <= earliest }
            }
            let intervals = ledger.files.values.flatMap(\.intervals)
            let result = CodexTokenActivityStatistics.snapshot(
                intervals: intervals, now: current, earliest: earliest, calendar: calendar
            )
            // 无新增游标、活跃区间或裁剪变化时不重复写整份缓存；首次空缓存仍建立文件。
            if ledger != checkpoint || !present { try persist() }
            cached = intervals.contains(where: { $0.end > current }) ? nil :
                ActivitySnapshotCache(value: result, asOf: current, earliest: earliest,
                                      calendar: calendar, zone: calendar.timeZone.identifier)
            return result
        } catch {
            ledger = checkpoint // 保存失败不能把未落盘状态误当成下次的已保存基线。
            throw error
        }
    }

    private func scan(_ url: URL, allowed: () -> Bool, allowsEvent: (Date) -> Bool) throws {
        guard allowed() else { return }
        let handle = try PublicSourceSafety.openRegular(url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        let modified = try url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate?.timeIntervalSince1970 ?? 0
        let key = PublicSourceSafety.fileKey(url.path)
        var cursor = ledger.files[key] ?? .init()
        let savedIntervals = cursor.intervals
        if cursor.offset > length {
            cursor = .init(); cursor.intervals = savedIntervals
        } else if cursor.offset > 0 {
            let prefixMatches = try anchor(
                handle, start: 0, count: Int(min(4096, cursor.offset))
            ) == cursor.prefix
            let tailMatches = try anchor(
                handle,
                start: cursor.offset - min(256, cursor.offset),
                count: Int(min(256, cursor.offset))
            ) == cursor.tail
            let valid = length >= cursor.offset
                && (length != cursor.offset || modified == cursor.modifiedAt)
                && prefixMatches
                && tailMatches
            if !valid { cursor = .init(); cursor.intervals = savedIntervals }
        }
        if length == cursor.offset {
            if ledger.files[key] != cursor { ledger.files[key] = cursor }
            return
        }

        let replay = cursor.offset == 0
        try handle.seek(toOffset: cursor.offset)
        var position = cursor.offset
        var line = Data()
        var oversized = false
        let previousAllowed = cursor.previousTimestamp.map(allowsEvent) ?? false
        var timeline = Timeline(
            previousTimestamp: previousAllowed ? cursor.previousTimestamp : nil,
            previousTotal: previousAllowed ? cursor.previousTotal : nil,
            intervals: cursor.offset == 0 ? [] : cursor.intervals
        )
        while position < length {
            guard allowed() else { return }
            let chunk = try autoreleasepool {
                try handle.read(upToCount: Int(min(256 * 1024, length - position))) ?? Data()
            }
            if chunk.isEmpty { break }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let end = chunk.withUnsafeBytes { bytes -> Int in
                    guard let base = bytes.baseAddress,
                          let newline = memchr(base.advanced(by: start), 10,
                                               chunk.endIndex - start) else {
                        return chunk.endIndex
                    }
                    return base.distance(to: newline)
                }
                if !oversized {
                    if line.count + end - start <= 1024 * 1024 { line.append(chunk[start..<end]) }
                    else {
                        oversized = true
                        line.removeAll(keepingCapacity: false)
                    }
                }
                let consumed = end - start + (end < chunk.endIndex ? 1 : 0)
                position += UInt64(consumed)
                if end < chunk.endIndex {
                    if !oversized {
                        timeline.ingest(line, parseDate: { raw in
                            guard let date = self.parseDate(raw), date <= self.now(), allowsEvent(date) else { return nil }
                            return date
                        }, maximumGap: Self.maximumGap)
                    }
                    cursor.offset = position
                    line.removeAll(keepingCapacity: true)
                    oversized = false
                }
                start = end < chunk.endIndex ? end + 1 : end
            }
        }
        guard allowed() else { return }
        cursor.modifiedAt = modified
        cursor.previousTimestamp = timeline.previousTimestamp
        if Timeline.usesCumulativeTokens { cursor.previousTotal = timeline.previousTotal }
        cursor.intervals = mergeIntervals(replay ? savedIntervals + timeline.intervals : timeline.intervals)
        cursor.prefix = try anchor(handle, start: 0, count: Int(min(4096, cursor.offset)))
        cursor.tail = try anchor(handle, start: cursor.offset - min(256, cursor.offset),
                                 count: Int(min(256, cursor.offset)))
        ledger.files[key] = cursor
    }

    private func mergeIntervals(_ intervals: [CodexTokenActivityInterval]) -> [CodexTokenActivityInterval] {
        var result: [CodexTokenActivityInterval] = []
        for value in intervals.sorted(by: { $0.start < $1.start }) where value.end > value.start {
            if let last=result.last, value.start <= last.end {
                result[result.count-1] = .init(start:last.start,end:max(last.end,value.end))
            } else { result.append(value) }
        }
        return result
    }

    private func parseDate(_ raw: String) -> Date? {
        fractionalISO.date(from: raw) ?? basicISO.date(from: raw)
    }

    private func anchor(_ handle: FileHandle, start: UInt64, count: Int) throws -> String {
        guard count > 0 else { return "" }
        try handle.seek(toOffset: start)
        return PublicSourceSafety.digest(try handle.read(upToCount: count) ?? Data())
    }

    private func load() {
        guard let decoded = ledgerStorage.load(CodexTokenActivityLedger.self, validate: { value in
            guard value.version == 4, value.files.keys.allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }),
                  value.files.values.allSatisfy({ c in [c.prefix,c.tail].allSatisfy { $0.isEmpty || ($0.count == 64 && $0.allSatisfy(\.isHexDigit)) } }) else {
                throw ActivityLedgerStorage.Failure.blocked("不支持的计时缓存版本")
            }
        }) else { return }
        ledger = decoded
    }

    private func persist() throws {
        try ledgerStorage.save(ledger)
    }
}

extension CodexTokenActivityTimeline: ActivityLogTimeline {
    static let filename = "codex-token-activity-public-v4.json"
    static let defaultRoots = [".codex/sessions", ".codex/archived_sessions"]
    static let usesCumulativeTokens = true

    static func candidates(roots: [URL], cutoff: Date, tracked: (String) -> Bool, allowed:()->Bool) -> [URL] {
        var files: Set<URL> = []
        for root in roots {
            guard allowed() else { return [] }
            guard root.path == root.resolvingSymlinksInPath().path, FileManager.default.fileExists(atPath: root.path),
                  let enumerator = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                  ) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard allowed() else { return [] }
                guard let values = try? url.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]
                ), values.isRegularFile == true else { continue }
                if values.contentModificationDate.map({ $0 >= cutoff }) == true
                    || tracked(url.path) {
                    files.insert(url)
                }
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    mutating func ingest(_ line: Data, parseDate: (String) -> Date?, maximumGap: TimeInterval) {
        guard line.range(of: Data(#""token_count""#.utf8)) != nil,
              let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              row["type"] as? String == "event_msg",
              let payload = row["payload"] as? [String: Any],
              payload["type"] as? String == "token_count",
              let info = payload["info"] as? [String: Any],
              let usage = info["total_token_usage"] as? [String: Any],
              let total = usage["total_tokens"] as? NSNumber, CFGetTypeID(total) != CFBooleanGetTypeID(),
              total.doubleValue >= 0, total.doubleValue < Double(Int64.max), total.doubleValue.rounded() == total.doubleValue,
              let raw = row["timestamp"] as? String,
              let date = parseDate(raw) else { return }
        observe(timestamp: date, totalTokens: total.int64Value, maximumGap: maximumGap)
    }
}

extension AntigravityTokenActivityTimeline: ActivityLogTimeline {
    static let filename = "antigravity-token-activity-public-v4.json"
    static let defaultRoots = [".gemini/antigravity/brain"]
    static let usesCumulativeTokens = false

    var previousTotal: Int64? { nil }

    init(previousTimestamp: Date?, previousTotal: Int64?, intervals: [CodexTokenActivityInterval]) {
        self.init(previousTimestamp: previousTimestamp, intervals: intervals)
    }

    static func candidates(roots: [URL], cutoff: Date, tracked: (String) -> Bool, allowed:()->Bool) -> [URL] {
        var files: Set<URL> = []
        let fm = FileManager.default
        for rawRoot in roots {
            guard allowed() else { return [] }
            let root = rawRoot
            guard root.path == root.resolvingSymlinksInPath().path else { continue }
            guard fm.fileExists(atPath: root.path),
                  let entries = try? fm.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }
            for dir in entries {
                guard allowed() else { return [] }
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                guard isDir else { continue }
                let transcript = dir
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl", isDirectory: false)

                guard let values = try? transcript.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]
                ), values.isRegularFile == true else { continue }
                if values.contentModificationDate.map({ $0 >= cutoff }) == true
                    || tracked(transcript.path) {
                    files.insert(transcript)
                }
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    mutating func ingest(_ line: Data, parseDate: (String) -> Date?, maximumGap: TimeInterval) {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let raw = row["created_at"] as? String,
              let date = parseDate(raw) else { return }
        let type = row["type"] as? String
        func count(_ key: String) -> Int64? {
            guard let raw = row[key] else { return 0 }
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue >= 0, n.doubleValue < Double(Int64.max), n.doubleValue.rounded() == n.doubleValue else { return nil }
            return n.int64Value
        }
        guard let input=count("input_tokens"), let cache=count("cache_read_tokens"), let output=count("output_tokens") else { return }
        let hasTokenUsage = input > 0 || cache > 0 || output > 0
        observe(timestamp: date, type: type, hasTokenUsage: hasTokenUsage, maximumGap: maximumGap)
    }
}
