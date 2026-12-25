// MARK: - 功能模块：Antigravity（反重力）本地用量统计
// 职责：只读扫描 Antigravity 桌面端和 CLI 会话日志，按步骤去重并持久累计 Token 与活跃任务。
// 主要入口：AntigravityTokenUsageService.shared / refreshIfNeeded / scanNow；AntigravityTokenUsageStore
// 数据与边界：不读取或保存对话正文与凭据；按 conversationID:stepIndex 去重，主账本损坏时停止写入并保留原文件。
// 维护索引：../docs/功能索引.md

import Foundation
#if canImport(IslandKit)
import IslandKit
#endif

private func checkedAGTotal(_ counts: Int64...) -> Int64? {
    var total: Int64 = 0
    for count in counts {
        guard count >= 0 else { return nil }
        let (next, overflow) = total.addingReportingOverflow(count)
        guard !overflow else { return nil }
        total = next
    }
    return total
}

extension Notification.Name {
    static let antigravityTokenUsageDidChange = Notification.Name("app.usage.antigravity.changed")
}

struct AntigravityDailyUsage: Codable, Equatable {
    var uncachedInputTokens: Int64
    var cacheReadTokens: Int64
    var outputTokens: Int64
    var stepCount: Int
    var models: [String: Int64]? = nil

    var inputTokens: Int64 { uncachedInputTokens + cacheReadTokens }
    var totalTokens: Int64 { uncachedInputTokens + cacheReadTokens + outputTokens }
}

struct AntigravityTokenUsageSnapshot: Equatable {
    let cumulativeTokens: Int64
    let uncachedInputTokens: Int64
    let cacheReadTokens: Int64
    let outputTokens: Int64
    let todayTokens: Int64
    let currentTaskTokens: Int64
    let activeTaskCount: Int
    let conversationCount: Int
    let latestModelDisplayName: String?
    let dailyTotals: [String: AntigravityDailyUsage]
    let hasLocalData: Bool
    let storageIssue: String?
    let updatedAt: Date
    var todayModels: [String: Int64] = [:]
    var recentRateSamples: [[Double]] = []
    var recentOutputRateSamples: [[Double]] = []
}

enum AntigravityModelNameFormatter {
    static func displayName(for rawModel: String?) -> String? {
        guard let raw = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        let effortSuffixes: [(String, String)] = [
            ("-high", " (High)"),
            ("-medium", " (Medium)"),
            ("-low", " (Low)"),
            ("-minimal", " (Minimal)")
        ]
        var base = lower
        var effort = ""
        for (suffix, label) in effortSuffixes where base.hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
            effort = label
            break
        }
        guard let canonical=PublicModelIdentity.normalize(base) else { return nil }
        let parts = canonical.split(separator: "-").map(String.init)
        if parts.first == "claude", parts.count >= 4,
           parts[parts.count - 2].allSatisfy(\.isNumber),
           parts[parts.count - 1].allSatisfy(\.isNumber) {
            let head = parts.dropLast(2).map { $0.capitalized }.joined(separator: " ")
            return "\(head) \(parts[parts.count - 2]).\(parts[parts.count - 1])\(effort)"
        }
        let formatted = parts.map { token -> String in
            if token == "gpt" { return "GPT" }
            if token.allSatisfy(\.isNumber) { return token }
            return token.prefix(1).uppercased() + token.dropFirst()
        }.joined(separator: " ")
        return formatted + effort
    }
}

final class AntigravityTokenUsageStore {
    static let shared = AntigravityTokenUsageStore()
    static let filename = "antigravity-token-usage-public-v2.json"

    struct StepRecord: Equatable {
        let stepKey: String
        let conversationID: String
        let dayKey: String
        let uncachedInput: Int64
        let cacheRead: Int64
        let output: Int64
        let model: String?
        let timestamp: Date
    }

    private struct RecentStep: Codable {
        let timestamp: TimeInterval
        let tokens: Int64
        var outputTokens: Int64? = nil
    }

    private struct PersistedState: Codable {
        var version: Int = 1
        var uncachedInputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var dailyTotals: [String: AntigravityDailyUsage] = [:]
        var seenSteps: Set<String> = []
        var knownConversations: Set<String> = []
        var latestModelRaw: String? = nil
        var latestStepTimestamp: TimeInterval = 0
        var recentSteps: [RecentStep]? = nil
        var updatedAt: Date = .distantPast
    }

    private let storage: ActivityLedgerStorage
    private let lock = NSLock()
    private var state: PersistedState
    init(fileURL: URL = AppDataDirectory.fileURL(named: AntigravityTokenUsageStore.filename)) {
        let storage = ActivityLedgerStorage(url: fileURL)
        self.storage = storage
        self.state = storage.load(PersistedState.self, validate: Self.validate) ?? PersistedState()
    }

    var storageIssue: String? {
        lock.lock()
        defer { lock.unlock() }
        return storage.issue
    }

    private static func validate(_ decoded: PersistedState) throws {
            guard decoded.version == 1, decoded.latestModelRaw.map({PublicModelIdentity.normalize($0) == $0}) ?? true,
                  checkedAGTotal(decoded.uncachedInputTokens, decoded.cacheReadTokens, decoded.outputTokens) != nil,
                  decoded.dailyTotals.values.allSatisfy({ day in
                      guard let total = checkedAGTotal(day.uncachedInputTokens, day.cacheReadTokens, day.outputTokens),
                            day.stepCount >= 0, day.stepCount < Int.max else { return false }
                      var attributed: Int64 = 0
                      guard day.models?.keys.allSatisfy({PublicModelIdentity.normalize($0)==$0}) ?? true else { return false }
                      for amount in day.models?.values.map({ $0 }) ?? [] {
                          guard let next = checkedAGTotal(attributed, amount), next <= total else { return false }
                          attributed = next
                      }
                      return true
                  }) else {
                throw ActivityLedgerStorage.Failure.blocked("Antigravity 账本字段异常，保留原文件。")
            }
    }

    @discardableResult
    func record(steps: [StepRecord], now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard storage.issue == nil else { return false }
        // Do not acknowledge a batch until the shared durable storage verifies
        // the primary, retains its backup, and commits atomically.
        let previous = state
        var changed = false
        for step in steps {
            guard let stepTotal = checkedAGTotal(step.uncachedInput, step.cacheRead, step.output),
                  !state.seenSteps.contains(PublicSourceSafety.fileKey(step.stepKey)),
                  let inSum = checkedAGTotal(state.uncachedInputTokens, step.uncachedInput),
                  let cacheSum = checkedAGTotal(state.cacheReadTokens, step.cacheRead),
                  let outSum = checkedAGTotal(state.outputTokens, step.output),
                  checkedAGTotal(inSum, cacheSum, outSum) != nil else { continue }
            var daily = state.dailyTotals[step.dayKey] ?? AntigravityDailyUsage(
                uncachedInputTokens: 0, cacheReadTokens: 0, outputTokens: 0, stepCount: 0
            )
            guard let dailyInput = checkedAGTotal(daily.uncachedInputTokens, step.uncachedInput),
                  let dailyCache = checkedAGTotal(daily.cacheReadTokens, step.cacheRead),
                  let dailyOutput = checkedAGTotal(daily.outputTokens, step.output),
                  checkedAGTotal(dailyInput, dailyCache, dailyOutput) != nil,
                  daily.stepCount < Int.max else { continue }
            daily.uncachedInputTokens = dailyInput
            daily.cacheReadTokens = dailyCache
            daily.outputTokens = dailyOutput
            daily.stepCount += 1
            if let modelName = PublicModelIdentity.normalize(step.model), stepTotal > 0 {
                var models = daily.models ?? [:]
                guard let count = checkedAGTotal(models[modelName, default: 0], stepTotal) else { continue }
                models[modelName] = count
                daily.models = models
            }
            state.seenSteps.insert(PublicSourceSafety.fileKey(step.stepKey))
            state.knownConversations.insert(PublicSourceSafety.fileKey(step.conversationID))
            state.uncachedInputTokens = inSum
            state.cacheReadTokens = cacheSum
            state.outputTokens = outSum
            state.dailyTotals[step.dayKey] = daily
            // Legacy snapshots may omit recent steps. Mutate the array in place
            // so a batch of new records does not copy the accumulated history per step.
            if state.recentSteps == nil { state.recentSteps = [] }
            state.recentSteps?.append(RecentStep(timestamp: step.timestamp.timeIntervalSince1970,
                                                 tokens: stepTotal,
                                                 outputTokens: step.output))
            if step.timestamp.timeIntervalSince1970 >= state.latestStepTimestamp {
                state.latestStepTimestamp = step.timestamp.timeIntervalSince1970
                if let model = PublicModelIdentity.normalize(step.model) {
                    state.latestModelRaw = model
                }
            }
            changed = true
        }
        if changed {
            let cutoff = now.timeIntervalSince1970 - 8 * 86_400
            if let recent = state.recentSteps {
                state.recentSteps = recent.filter { $0.timestamp >= cutoff }
            }
            state.updatedAt = now
            do { try storage.save(state) }
            catch {
                state = previous
                return false
            }
        }
        return changed
    }

    func snapshot(
        currentTaskTokens: Int64,
        activeTaskCount: Int,
        liveConversationCount: Int,
        liveLatestModel: String?,
        hasLiveFiles: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> AntigravityTokenUsageSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let todayKey = Self.dayKey(for: now, calendar: calendar)
        let todayUsage = state.dailyTotals[todayKey]
        let todayTokens = todayUsage?.totalTokens ?? 0
        let storedTodayModels = todayUsage?.models ?? [:]
        let cumulative = state.uncachedInputTokens + state.cacheReadTokens + state.outputTokens
        let conversations = max(state.knownConversations.count, liveConversationCount)
        let modelName = AntigravityModelNameFormatter.displayName(for: liveLatestModel ?? state.latestModelRaw)
        let rateEnd = now.timeIntervalSince1970
        var recentBySecond: [Int: Double] = [:]
        var recentOutputBySecond: [Int: Double] = [:]
        for step in state.recentSteps ?? [] where step.timestamp > rateEnd - 60 && step.timestamp <= rateEnd {
            let bucket = Int(step.timestamp)
            recentBySecond[bucket, default: 0] += Double(step.tokens)
            recentOutputBySecond[bucket, default: 0] += Double(step.outputTokens ?? 0)
        }
        return AntigravityTokenUsageSnapshot(
            cumulativeTokens: cumulative,
            uncachedInputTokens: state.uncachedInputTokens,
            cacheReadTokens: state.cacheReadTokens,
            outputTokens: state.outputTokens,
            todayTokens: todayTokens,
            currentTaskTokens: max(0, currentTaskTokens),
            activeTaskCount: max(0, activeTaskCount),
            conversationCount: conversations,
            latestModelDisplayName: modelName,
            dailyTotals: state.dailyTotals,
            hasLocalData: !state.seenSteps.isEmpty,
            storageIssue: storage.issue,
            updatedAt: state.updatedAt == .distantPast ? now : state.updatedAt,
            todayModels: storedTodayModels,
            recentRateSamples: recentBySecond.sorted { $0.key < $1.key }.map { [Double($0.key), $0.value] },
            recentOutputRateSamples: recentOutputBySecond.sorted { $0.key < $1.key }.map { [Double($0.key), $0.value] }
        )
    }

    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

final class AntigravityTokenUsageService {
    static let shared = AntigravityTokenUsageService(
        store: .shared,
        brainRoots: [
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/antigravity/brain", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
        ]
    )

    private struct ParsedTranscript {
        var steps: [AntigravityTokenUsageStore.StepRecord]
        let isActive: Bool
        let currentTaskTokens: Int64
        let latestModel: String?
        let latestTimestamp: Date
        // Reconstructible live projection only. Its durable settlements remain in the ledger.
        private(set) var earliestCachedStep: Date? = nil

        mutating func expireSteps(before cutoff: Date, initial: Bool = false) {
            guard initial || earliestCachedStep.map({ $0 < cutoff }) == true else { return }
            steps = steps.filter { $0.timestamp >= cutoff }
            earliestCachedStep = steps.lazy.map(\.timestamp).min()
        }
    }

    // Isolated regression fixtures inspect the retained projection, not private logs.
    var cachedStepCount: Int { cachedParsed.values.reduce(0) { $0 + $1.steps.count } }

    private let store: AntigravityTokenUsageStore
    private let brainRoots: [URL]
    private let calendar: Calendar
    private let activeRecencySeconds: TimeInterval
    private let queue = DispatchQueue(label: "app.usage.antigravity", qos: .utility)
    private let lock = NSLock()
    private var inFlight = false
    private var lastScan = Date.distantPast
    private var stamps: [String: String] = [:]
    private var cachedParsed: [String: ParsedTranscript] = [:]
    private var lastCollectionScope: Date?
    private var latestSnapshot: AntigravityTokenUsageSnapshot

    init(
        store: AntigravityTokenUsageStore,
        brainRoots: [URL],
        calendar: Calendar = .current,
        activeRecencySeconds: TimeInterval = 15 * 60
    ) {
        self.store = store
        self.brainRoots = brainRoots
        self.calendar = calendar
        self.activeRecencySeconds = activeRecencySeconds
        self.latestSnapshot = store.snapshot(
            currentTaskTokens: 0,
            activeTaskCount: 0,
            liveConversationCount: 0,
            liveLatestModel: nil,
            hasLiveFiles: false,
            calendar: calendar
        )
    }

    var snapshot: AntigravityTokenUsageSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return latestSnapshot
    }

    func refreshIfNeeded(force: Bool = false, allowed: @escaping () -> Bool = { true },
                         allowsFile: @escaping (URL) -> Bool = { _ in true },
                         allowsEvent: @escaping (Date) -> Bool = { _ in true }, strictEventScope:Bool = false,scopeStart:Date? = nil) {
        guard allowed() else { return }
        lock.lock()
        let shouldStart = !inFlight && (force || Date().timeIntervalSince(lastScan) >= 3)
        if shouldStart {
            inFlight = true
            lastScan = Date()
        }
        lock.unlock()
        guard shouldStart else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let changed = allowed() && self.scanNow(allowed: allowed, allowsFile: allowsFile, allowsEvent: allowsEvent,strictEventScope:strictEventScope,scopeStart:scopeStart)
            self.lock.lock()
            self.inFlight = false
            self.lock.unlock()
            if changed, allowed() {
                DispatchQueue.main.async {
                    guard allowed() else { return }
                    NotificationCenter.default.post(name: .antigravityTokenUsageDidChange, object: self)
                }
            }
        }
    }

    @discardableResult
    func scanNow(now: Date = Date(), allowed: () -> Bool = { true },
                 allowsFile: (URL) -> Bool = { _ in true },
                 allowsEvent: (Date) -> Bool = { _ in true }, strictEventScope:Bool = false,scopeStart:Date? = nil) -> Bool {
        guard allowed() else { return false }
        if lastCollectionScope != scopeStart {
            lastCollectionScope=scopeStart;stamps.removeAll();cachedParsed.removeAll()
        }
        // On cancellation restore scan checkpoints, not the durable ledger.
        let previousStamps = stamps
        let previousParsed = cachedParsed
        func cancelScan() -> Bool { stamps = previousStamps; cachedParsed = previousParsed; return false }
        let transcriptFiles = discoverTranscriptFiles(allowed:allowed)
        var currentPaths = Set<String>()
        var eligibleFiles = 0
        var allNewSteps: [AntigravityTokenUsageStore.StepRecord] = []
        var liveByConversation: [String: (modifiedAt: Date, active: Bool, tokens: Int64)] = [:]
        var latestModel: String?
        var latestTimestamp = Date.distantPast
        let cacheCutoff = now.addingTimeInterval(-16 * 86_400)
        let today = AntigravityTokenUsageStore.dayKey(for: now, calendar: calendar)
        var todaySeen = Set<String>()
        var todayModels: [String: Int64] = [:]

        for (conversationID, fileURL, size, modifiedAt) in transcriptFiles {
            guard allowed() else { return cancelScan() }
            guard allowsFile(fileURL) else { continue }
            eligibleFiles += 1
            let path = fileURL.path
            currentPaths.insert(path)
            let stamp = "\(size):\(modifiedAt.timeIntervalSince1970)"
            let parsed: ParsedTranscript
            if stamps[path] == stamp, var cached = cachedParsed[path] {
                // A file need not change for its cached steps to age out. No re-read
                // and no extra allocation on polls before the first expiry.
                if cached.earliestCachedStep.map({ $0 < cacheCutoff }) == true {
                    cached.expireSteps(before: cacheCutoff)
                    cachedParsed[path] = cached
                }
                parsed = cached
            } else if let fresh = Self.parseTranscript(
                at: fileURL,
                conversationID: conversationID,
                modifiedAt: modifiedAt,
                calendar: calendar, allowed:allowed, allowsEvent:allowsEvent, strictEventScope:strictEventScope
            ) {
                stamps[path] = stamp
                allNewSteps.append(contentsOf: fresh.steps.filter { allowsEvent($0.timestamp) })
                var recent = fresh
                recent.expireSteps(before: cacheCutoff, initial: true)
                cachedParsed[path] = recent
                parsed = recent
            } else {
                continue
            }

            for step in parsed.steps where allowsEvent(step.timestamp) && step.dayKey == today && todaySeen.insert(step.stepKey).inserted {
                if let name = PublicModelIdentity.normalize(step.model) {
                    if let total = checkedAGTotal(todayModels[name, default: 0], step.uncachedInput, step.cacheRead, step.output) {
                        todayModels[name] = total
                    }
                }
            }

            if strictEventScope && parsed.latestTimestamp == .distantPast { continue }
            let isRecentlyModified = now.timeIntervalSince(modifiedAt) <= activeRecencySeconds
                && now.timeIntervalSince(modifiedAt) >= -300
            if liveByConversation[conversationID]?.modifiedAt ?? .distantPast <= modifiedAt {
                liveByConversation[conversationID] = (modifiedAt, parsed.isActive && isRecentlyModified, parsed.currentTaskTokens)
            }
            if parsed.latestTimestamp >= latestTimestamp, let model = parsed.latestModel {
                latestTimestamp = parsed.latestTimestamp
                latestModel = model
            }
        }

        guard allowed() else { return cancelScan() }
        // Remove cache entries for deleted files (ledger still keeps their historical tokens).
        for stalePath in cachedParsed.keys where !currentPaths.contains(stalePath) {
            cachedParsed.removeValue(forKey: stalePath)
            stamps.removeValue(forKey: stalePath)
        }

        guard allowed() else { return cancelScan() }
        _ = store.record(steps: allNewSteps, now: now)
        let active = liveByConversation.values.filter(\.active)
        var activeTokens: Int64 = 0
        for entry in active {
            guard let next = checkedAGTotal(activeTokens, entry.tokens) else { activeTokens = 0; break }
            activeTokens = next
        }
        var next = store.snapshot(
            currentTaskTokens: activeTokens,
            activeTaskCount: active.count,
            liveConversationCount: liveByConversation.count,
            liveLatestModel: latestModel,
            hasLiveFiles: strictEventScope ? !liveByConversation.isEmpty : eligibleFiles > 0,
            now: now,
            calendar: calendar
        )
        var mergedModels = next.todayModels
        var attributed: Int64 = 0
        for count in mergedModels.values {
            guard let total = checkedAGTotal(attributed, count) else { attributed = next.todayTokens; break }
            attributed = total
        }
        if attributed < next.todayTokens {
            let available = next.todayTokens - attributed
            let deltas = todayModels.compactMap { name, tokens -> (String, Int64)? in
                let delta = tokens - (mergedModels[name] ?? 0)
                return delta > 0 ? (name, delta) : nil
            }
            var totalDelta: Int64 = 0
            var canAttribute = true
            for (_, delta) in deltas {
                guard let total = checkedAGTotal(totalDelta, delta), total <= available else { canAttribute = false; break }
                totalDelta = total
            }
            if canAttribute {
                for (name, delta) in deltas { mergedModels[name, default: 0] += delta }
                attributed += totalDelta
            }
            if next.todayTokens > attributed {
                mergedModels["未知模型", default: 0] += next.todayTokens - attributed
            }
        }
        next.todayModels = mergedModels
        guard allowed() else { return false }

        lock.lock()
        let previous = latestSnapshot
        latestSnapshot = next
        lock.unlock()

        return previous.cumulativeTokens != next.cumulativeTokens
            || previous.todayTokens != next.todayTokens
            || previous.currentTaskTokens != next.currentTaskTokens
            || previous.activeTaskCount != next.activeTaskCount
            || previous.conversationCount != next.conversationCount
            || previous.latestModelDisplayName != next.latestModelDisplayName
            || previous.todayModels != next.todayModels
            || previous.hasLocalData != next.hasLocalData
            || previous.storageIssue != next.storageIssue
            || previous.dailyTotals != next.dailyTotals
    }

    private func discoverTranscriptFiles(allowed:()->Bool) -> [(conversationID: String, url: URL, size: UInt64, modifiedAt: Date)] {
        let fm = FileManager.default
        var results: [(String, URL, UInt64, Date)] = []
        var seenRoots = Set<String>(), seenPaths = Set<String>()
        for rawRoot in brainRoots {
            guard allowed() else { return [] }
            let root = rawRoot.resolvingSymlinksInPath()
            guard seenRoots.insert(root.path).inserted else { continue }
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for dir in entries {
                guard allowed() else { return [] }
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                guard isDir else { continue }
                let conversationID = dir.lastPathComponent
                let transcript = dir
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl", isDirectory: false)
                guard seenPaths.insert(transcript.resolvingSymlinksInPath().path).inserted,
                      let attr = try? fm.attributesOfItem(atPath: transcript.path),
                      let size = (attr[.size] as? NSNumber)?.uint64Value,
                      let modifiedAt = attr[.modificationDate] as? Date else { continue }
                results.append((conversationID, transcript, size, modifiedAt))
            }
        }
        return results
    }

    private static func parseTranscript(
        at url: URL,
        conversationID: String,
        modifiedAt: Date,
        calendar: Calendar, allowed:()->Bool, allowsEvent:(Date)->Bool, strictEventScope:Bool
    ) -> ParsedTranscript? {
        guard allowed(), let handle=try? PublicSourceSafety.openRegular(url) else { return nil }
        defer { try? handle.close() }
        var data=Data()
        while allowed() {
            do {
                let chunk=try handle.read(upToCount:256*1024) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
            } catch { return nil }
        }
        guard allowed(), let content=String(data:data,encoding:.utf8) else { return nil }
        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]

        var steps: [AntigravityTokenUsageStore.StepRecord] = []
        var turnTokens: Int64 = 0
        var lastStepTokens: Int64 = 0
        var lastType: String?
        var lastHasToolCalls = false
        var latestModel: String?
        var currentModel: String?
        var latestTimestamp = Date.distantPast

        for rawLine in content.split(whereSeparator: \.isNewline) {
            guard allowed() else { return nil }
            guard !rawLine.isEmpty,
                  let lineData = rawLine.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                continue
            }
            let observedDate = (obj["created_at"] as? String).flatMap {
                isoWithFractional.date(from:$0) ?? isoBasic.date(from:$0)
            }
            if strictEventScope {
                guard let observedDate, allowsEvent(observedDate), observedDate <= Date() else { continue }
            }
            let type = obj["type"] as? String
            lastType = type
            if let toolCalls = obj["tool_calls"] as? [Any] {
                lastHasToolCalls = !toolCalls.isEmpty
            } else {
                lastHasToolCalls = false
            }

            if type == "USER_INPUT" {
                turnTokens = 0
                currentModel = nil
            }

            let ts = observedDate ?? modifiedAt
            let lineModel = PublicModelIdentity.normalize(obj["model"] as? String)
            if obj["model"] != nil { currentModel = lineModel }
            if ts >= latestTimestamp {
                latestTimestamp = ts
                if let lineModel {
                    latestModel = lineModel
                }
            }

            let rawInput = nonNegativeInt64(obj["input_tokens"])
            let rawCache = nonNegativeInt64(obj["cache_read_tokens"])
            let rawOutput = nonNegativeInt64(obj["output_tokens"])
            guard observedDate != nil,
                  obj["input_tokens"] == nil || rawInput != nil,
                  obj["cache_read_tokens"] == nil || rawCache != nil,
                  obj["output_tokens"] == nil || rawOutput != nil,
                  rawInput != nil || rawCache != nil || rawOutput != nil else { continue }
            let input = rawInput ?? 0
            let cache = rawCache ?? 0
            let output = rawOutput ?? 0
            guard input > 0 || cache > 0 || output > 0 else { continue }
            guard let stepIndex = nonNegativeInt64(obj["step_index"]) else { continue }

            guard let stepTotal = checkedAGTotal(input, cache, output),
                  let nextTurn = checkedAGTotal(turnTokens, stepTotal) else { continue }
            turnTokens = nextTurn
            lastStepTokens = stepTotal
            let dayKey = AntigravityTokenUsageStore.dayKey(for: ts, calendar: calendar)
            steps.append(AntigravityTokenUsageStore.StepRecord(
                stepKey: "\(conversationID):\(stepIndex)",
                conversationID: conversationID,
                dayKey: dayKey,
                uncachedInput: input,
                cacheRead: cache,
                output: output,
                model: obj["model"] != nil ? lineModel : currentModel,
                timestamp: ts
            ))
        }
        let isTerminal = (lastType == "PLANNER_RESPONSE" && !lastHasToolCalls) || lastType == "ERROR_MESSAGE"
        let isActive = lastType != nil && !isTerminal
        let activeTokens = turnTokens > 0 ? turnTokens : lastStepTokens
        return ParsedTranscript(
            steps: steps,
            isActive: isActive,
            currentTaskTokens: isActive ? activeTokens : 0,
            latestModel: latestModel,
            latestTimestamp: latestTimestamp
        )
    }

    private static func nonNegativeInt64(_ raw: Any?) -> Int64? {
        guard let n = raw as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite,
              n.doubleValue >= 0,
              n.doubleValue < Double(Int64.max),
              n.doubleValue.rounded(.towardZero) == n.doubleValue else { return nil }
        return n.int64Value
    }
}
