// MARK: - 功能模块：DeepSeek 余额与本地用量
// 职责：管理 API Key、官方余额读取、历史消费衔接与本地输入/输出用量。
// 主要入口：DeepSeekBalanceService.fetchBalance；DeepSeekTokenUsageStore
// 数据与边界：API Key 不写日志；余额读取与实际模型请求分离，历史基数不作为本次新增重复入账。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation
import CoreFoundation
import CryptoKit
import Darwin
import Security
import LocalAuthentication

extension Notification.Name {
    static let deepSeekTokenUsageDidChange = Notification.Name("app.usage.deepSeek.changed")
}

struct DeepSeekTokenUsageSnapshot: Equatable {
    let inputTokens: Int64
    let outputTokens: Int64
    let cumulativeTokens: Int64
    let todayTokens: Int64
    let currentTaskTokens: Int64
    let activeHarnessTask: Bool
    let dailyTrend: [String: DailyTokenUsage]
    let updatedAt: Date
}

/// DeepSeek 官方只提供余额查询，不提供账号历史 Token 汇总。
/// 本地累计使用实际记录的 API `usage`。
final class DeepSeekTokenUsageStore {
    static let shared = DeepSeekTokenUsageStore()
    static let currentTaskStaleAfter: TimeInterval = 30 * 60

    private struct State: Codable {
        var cumulativeInputTokens: Int64 = 0
        var cumulativeOutputTokens: Int64 = 0
        var dailyTokens: [String: DailyTokenUsage] = [:]
        var currentTaskID: String?
        var currentTaskInputTokens: Int64 = 0
        var currentTaskOutputTokens: Int64 = 0
        var recentRecords: [TokenRecord] = []
        var recentRequestIDs: [String] = []
        // Stable billing slots survive rescans, restarts and removal of Harness logs.
        var harnessUsageByID: [String: TokenRecord]?
        var updatedAt: Date = .distantPast
    }

    private struct LegacyState: Codable {
        var cumulativeTokens: Int64 = 0
        var dailyTokens: [String: Int64] = [:]
        var currentTaskID: String?
        var currentTaskTokens: Int64 = 0
        var recentRequestIDs: [String] = []
        var updatedAt: Date = .distantPast
    }

    private let defaults: UserDefaults
    private let storageKey = "nexus.deepseekTokenUsage.v2"
    private let legacyStorageKey = "x100.deepseekTokenUsage.v1"
    private let lock = NSLock()
    private var loadIssue: String?
    // Compare the stored bytes on each read so corruption or external updates
    // invalidate the cached decode before callers can use it.
    private var decodedRecord: (data: Data, state: State)?
    var storageIssue: String? {
        lock.lock(); defer { lock.unlock() }
        _ = loadState()
        return loadIssue
    }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var snapshot: DeepSeekTokenUsageSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadState() else { return nil }
        return usageSnapshot(in: &state, now: Date())
    }

    private func usageSnapshot(in state: inout State, now: Date) -> DeepSeekTokenUsageSnapshot? {
        // 超时结束当前任务状态，累计及明细继续保留。
        if state.currentTaskID != nil,
           now.timeIntervalSince(state.updatedAt) >= Self.currentTaskStaleAfter {
            clearCurrentTask(in: &state)
            persist(state)
        }
        let cumulative = state.cumulativeInputTokens + state.cumulativeOutputTokens
        let currentTask = state.currentTaskInputTokens + state.currentTaskOutputTokens
        guard cumulative > 0 || currentTask > 0 else { return nil }
        return DeepSeekTokenUsageSnapshot(
            inputTokens: state.cumulativeInputTokens,
            outputTokens: state.cumulativeOutputTokens,
            cumulativeTokens: cumulative,
            todayTokens: state.dailyTokens[dayKey(now)]?.totalTokens ?? 0,
            currentTaskTokens: currentTask,
            activeHarnessTask: state.currentTaskID?.hasPrefix("harness:") == true,
            dailyTrend: state.dailyTokens,
            updatedAt: state.updatedAt
        )
    }

    // MARK: - 功能注释：recordUsage
    // 按请求和任务身份登记真实输入/输出，避免重复响应再次累加。
    /// 由未来的 DeepSeek 请求管道在获得真实 usage 字段后调用。
    /// requestID 用于防止网络重试或 UI 重放造成重复累计。
    func recordUsage(inputTokens: Int64, outputTokens: Int64, requestID: String,
                     taskID: String?, taskCompleted: Bool, now: Date = Date()) {
        guard let delta = TokenCountMath.sum([inputTokens, outputTokens]),
              delta > 0, !requestID.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadState() else { return }
        guard !state.recentRequestIDs.contains(requestID) else { return }
        state.recentRequestIDs.append(requestID)
        if state.recentRequestIDs.count > 256 {
            state.recentRequestIDs.removeFirst(state.recentRequestIDs.count - 256)
        }
        let normalizedInput = max(0, inputTokens)
        let normalizedOutput = max(0, outputTokens)
        guard let inputTotal = TokenCountMath.adjusted(state.cumulativeInputTokens, by: normalizedInput),
              let outputTotal = TokenCountMath.adjusted(state.cumulativeOutputTokens, by: normalizedOutput),
              TokenCountMath.sum([inputTotal, outputTotal]) != nil else { return }
        state.cumulativeInputTokens = inputTotal
        state.cumulativeOutputTokens = outputTotal
        var daily = state.dailyTokens[dayKey(now), default: DailyTokenUsage()]
        guard let dailyInput = TokenCountMath.adjusted(daily.inputTokens, by: normalizedInput),
              let dailyOutput = TokenCountMath.adjusted(daily.outputTokens, by: normalizedOutput),
              TokenCountMath.sum([dailyInput, dailyOutput]) != nil else { return }
        daily.inputTokens = dailyInput
        daily.outputTokens = dailyOutput
        state.dailyTokens[dayKey(now)] = daily
        let validDays = Set((0..<31).compactMap {
            Calendar.current.date(byAdding: .day, value: -$0, to: now).map(dayKey)
        })
        state.dailyTokens = state.dailyTokens.filter { validDays.contains($0.key) }
        if state.currentTaskID != taskID {
            state.currentTaskID = taskID
            state.currentTaskInputTokens = 0
            state.currentTaskOutputTokens = 0
        }
        guard let taskInput = TokenCountMath.adjusted(state.currentTaskInputTokens, by: normalizedInput),
              let taskOutput = TokenCountMath.adjusted(state.currentTaskOutputTokens, by: normalizedOutput),
              TokenCountMath.sum([taskInput, taskOutput]) != nil else { return }
        state.currentTaskInputTokens = taskInput
        state.currentTaskOutputTokens = taskOutput
        state.recentRecords.append(TokenRecord(id: requestID, provider: .deepSeek,
                                               inputTokens: normalizedInput,
                                               outputTokens: normalizedOutput,
                                               taskID: taskID, recordedAt: now))
        if state.recentRecords.count > 512 {
            state.recentRecords.removeFirst(state.recentRecords.count - 512)
        }
        if taskCompleted {
            state.currentTaskID = nil
            state.currentTaskInputTokens = 0
            state.currentTaskOutputTokens = 0
        }
        state.updatedAt = now
        persist(state)
    }

    /// Harness may replace a settlement for the same attempt. Persist only numeric
    /// usage and identity, and apply its difference instead of billing it twice.
    @discardableResult
    func recordHarnessUsage(inputTokens: Int64, outputTokens: Int64, requestID: String,
                            taskID: String, now: Date) -> Bool {
        guard requestID.hasPrefix("harness:") else { return false }
        return recordImportedUsage(inputTokens: inputTokens, outputTokens: outputTokens,
                                   requestID: requestID, taskID: taskID, now: now)
    }

    /// Shared persistent deduplication for external clients. Keep the v2 dictionary
    /// field name so existing Harness settlements migrate without being re-counted.
    @discardableResult
    func recordImportedUsage(inputTokens: Int64, outputTokens: Int64, requestID: String,
                             taskID: String, now: Date) -> Bool {
        guard requestID.hasPrefix("harness:") else { return false }
        guard inputTokens >= 0, outputTokens >= 0,
              inputTokens <= Int64.max - outputTokens else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadState() else { return false }
        let previous = state.harnessUsageByID?[requestID]
        // Legacy direct-ingestion IDs are already credited even when their
        // per-settlement dictionary was not yet introduced.
        guard previous != nil || !state.recentRequestIDs.contains(requestID) else { return false }
        guard previous?.inputTokens != inputTokens || previous?.outputTokens != outputTokens else { return false }
        if previous == nil && inputTokens + outputTokens == 0 { return false }
        let inputDelta = inputTokens - (previous?.inputTokens ?? 0)
        let outputDelta = outputTokens - (previous?.outputTokens ?? 0)
        let recordedAt = previous?.recordedAt ?? now
        let record = TokenRecord(id: requestID, provider: .deepSeek, inputTokens: inputTokens,
                                 outputTokens: outputTokens, taskID: taskID, recordedAt: recordedAt)
        if state.harnessUsageByID == nil { state.harnessUsageByID = [:] }
        state.harnessUsageByID?[requestID] = record
        guard let inputTotal = TokenCountMath.adjusted(state.cumulativeInputTokens, by: inputDelta),
              let outputTotal = TokenCountMath.adjusted(state.cumulativeOutputTokens, by: outputDelta),
              TokenCountMath.sum([inputTotal, outputTotal]) != nil else { return false }
        state.cumulativeInputTokens = inputTotal
        state.cumulativeOutputTokens = outputTotal
        let validDays = Set((0..<31).compactMap {
            Calendar.current.date(byAdding: .day, value: -$0, to: Date()).map(dayKey)
        })
        let key = dayKey(recordedAt)
        if validDays.contains(key) {
            var daily = state.dailyTokens[key, default: DailyTokenUsage()]
            guard let dailyInput = TokenCountMath.adjusted(daily.inputTokens, by: inputDelta),
                  let dailyOutput = TokenCountMath.adjusted(daily.outputTokens, by: outputDelta),
                  TokenCountMath.sum([dailyInput, dailyOutput]) != nil else { return false }
            daily.inputTokens = dailyInput; daily.outputTokens = dailyOutput
            state.dailyTokens[key] = daily
        }
        state.dailyTokens = state.dailyTokens.filter { validDays.contains($0.key) }
        if state.currentTaskID == taskID {
            guard let taskInput = TokenCountMath.adjusted(state.currentTaskInputTokens, by: inputDelta),
                  let taskOutput = TokenCountMath.adjusted(state.currentTaskOutputTokens, by: outputDelta),
                  TokenCountMath.sum([taskInput, taskOutput]) != nil else { return false }
            state.currentTaskInputTokens = taskInput
            state.currentTaskOutputTokens = taskOutput
        } else if previous == nil && now >= state.updatedAt {
            state.currentTaskID = taskID
            state.currentTaskInputTokens = inputTokens
            state.currentTaskOutputTokens = outputTokens
        }
        if let index = state.recentRecords.firstIndex(where: { $0.id == requestID }) {
            state.recentRecords[index] = record
        } else if previous == nil {
            state.recentRecords.append(record)
            if state.recentRecords.count > 512 { state.recentRecords.removeFirst(state.recentRecords.count - 512) }
        }
        state.updatedAt = max(state.updatedAt, now)
        return persist(state)
    }

    /// A read-only identity snapshot for Harness cross-ledger dedup. Inspect the
    /// existing bytes without invoking loadState's legacy migration or writing a
    /// backup. A damaged primary makes the identity set unavailable.
    func existingHarnessRequestIDs() -> Set<String>? {
        lock.lock(); defer { lock.unlock() }
        if let raw = defaults.object(forKey: storageKey) {
            guard let data = raw as? Data else { return nil }
            let state: State
            if let cached = decodedRecord, cached.data == data {
                state = cached.state
            } else {
                guard let decoded = try? JSONDecoder().decode(State.self, from: data), Self.valid(decoded) else { return nil }
                state = decoded
            }
            return Set((state.harnessUsageByID?.keys.map { $0 } ?? [])
                .filter { $0.hasPrefix("harness:") } + state.recentRequestIDs.filter { $0.hasPrefix("harness:") })
        }
        guard defaults.object(forKey: storageKey + ".backup") == nil else { return nil }
        guard let raw = defaults.object(forKey: legacyStorageKey) else { return [] }
        guard let data = raw as? Data,
              let legacy = try? JSONDecoder().decode(LegacyState.self, from: data) else { return nil }
        return Set(legacy.recentRequestIDs.filter { $0.hasPrefix("harness:") })
    }

    typealias ImportedTotals = (total: Int64, today: Int64, count: Int)

    /// Totals by confirmed local source, independent of the imported historical baseline.
    func importedTotals(prefix: String) -> ImportedTotals {
        lock.lock(); defer { lock.unlock() }
        guard let state = loadState() else { return (0, 0, 0) }
        return importedTotals(in: state, prefix: prefix, now: Date())
    }

    func usageSnapshot() -> (snapshot: DeepSeekTokenUsageSnapshot?, harness: ImportedTotals,
                             harnessRecent: [[Double]], harnessOutputRecent: [[Double]], harnessActivity: [Date],
                             harnessTodayRecorded: Bool, harnessDayKey: String?) {
        lock.lock(); defer { lock.unlock() }
        guard var state = loadState() else { return (nil, (0, 0, 0), [], [], [], false, nil) }
        let now = Date()
        var harnessRecent: [Int: Double] = [:]
        var harnessOutputRecent: [Int: Double] = [:]
        func addRecent(_ record: TokenRecord, _ tokens: Int64, to recent: inout [Int: Double]) {
            let age = now.timeIntervalSince(record.recordedAt)
            if age >= 0 && age < 60 {
                recent[Int(record.recordedAt.timeIntervalSince1970), default: 0] += Double(tokens)
            }
        }
        func samples(_ recent: [Int: Double]) -> [[Double]] {
            recent.sorted { $0.key < $1.key }.map { [Double($0.key), $0.value] }
        }
        let startOfToday = Calendar.current.startOfDay(for: now)
        var activity: [Int: Date] = [:]
        var harnessTodayRecorded = false
        let harness = importedTotals(in: state, prefix: "harness:", now: now) { record, tokens in
            if record.recordedAt >= startOfToday, record.recordedAt <= now {
                harnessTodayRecorded = true
            }
            if tokens > 0, record.recordedAt >= startOfToday, record.recordedAt <= now {
                let minute = Int(record.recordedAt.timeIntervalSince1970 / 60)
                activity[minute] = min(activity[minute] ?? record.recordedAt, record.recordedAt)
            }
            addRecent(record, tokens, to: &harnessRecent)
            addRecent(record, record.outputTokens, to: &harnessOutputRecent)
        }
        return (usageSnapshot(in: &state, now: now), harness,
                samples(harnessRecent), samples(harnessOutputRecent), activity.values.sorted(),harnessTodayRecorded,dayKey(now))
    }

    private func importedTotals(in state: State, prefix: String, now: Date,
                                visit: ((TokenRecord, Int64) -> Void)? = nil) -> ImportedTotals {
        guard let records = state.harnessUsageByID else { return (0, 0, 0) }
        let today = Calendar.current.dateInterval(of: .day, for: now)
        var result: ImportedTotals = (0, 0, 0)
        for record in records.values where record.id.hasPrefix(prefix) {
            let tokens = record.inputTokens + record.outputTokens
            result.total += tokens
            result.count += 1
            if let today, record.recordedAt >= today.start, record.recordedAt < today.end, record.recordedAt <= now {
                result.today += tokens
            }
            visit?(record, tokens)
        }
        return result
    }

    /// The separate file cursor must not reach disk before its settlements do.
    /// On a failed flush, leave the disk cursor behind and replay safely next launch.
    func flushImportedUsage() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard loadState() != nil else { return false }
        return defaults.synchronize()
    }

    /// 处理不带 usage 的显式任务完成事件。只会关闭同一任务，
    /// 避免迟到的旧会话事件误清新任务。
    @discardableResult
    func finishTask(taskID: String?, now: Date = Date()) -> Bool {
        guard let taskID, !taskID.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard var state = loadState() else { return false }
        guard state.currentTaskID == taskID else { return false }
        clearCurrentTask(in: &state)
        state.updatedAt = now
        return persist(state)
    }

    private func clearCurrentTask(in state: inout State) {
        state.currentTaskID = nil
        state.currentTaskInputTokens = 0
        state.currentTaskOutputTokens = 0
    }

    private static func valid(_ state: State) -> Bool {
        guard TokenCountMath.sum([state.cumulativeInputTokens, state.cumulativeOutputTokens]) != nil,
              TokenCountMath.sum([state.currentTaskInputTokens, state.currentTaskOutputTokens]) != nil,
              state.dailyTokens.values.allSatisfy({ TokenCountMath.sum([$0.inputTokens, $0.outputTokens]) != nil }),
              state.recentRecords.allSatisfy({ TokenCountMath.sum([$0.inputTokens, $0.outputTokens]) != nil }) else { return false }
        if let records = state.harnessUsageByID {
            guard records.values.allSatisfy({ TokenCountMath.sum([$0.inputTokens, $0.outputTokens]) != nil }),
                  let importedTotal = TokenCountMath.sum(records.values.lazy.map(\.totalTokens)),
                  let cumulativeTotal = TokenCountMath.sum([state.cumulativeInputTokens, state.cumulativeOutputTokens]),
                  importedTotal <= cumulativeTotal else { return false }
        }
        return true
    }

    private func loadState() -> State? {
        loadIssue = nil
        if let stored = defaults.object(forKey: storageKey) {
            if let data = stored as? Data {
                if let cached = decodedRecord, cached.data == data { return cached.state }
                if let decoded = try? JSONDecoder().decode(State.self, from: data), Self.valid(decoded) {
                    decodedRecord = (data, decoded)
                    return decoded
                }
            }
            decodedRecord = nil
            loadIssue = "DeepSeek 用量记录无法读取，已暂停入账并保留原记录及备份。"
            return nil
        }
        decodedRecord = nil
        // An existing backup is evidence of history, not a first launch.
        guard defaults.object(forKey: storageKey + ".backup") == nil else {
            loadIssue = "DeepSeek 用量主记录缺失，已暂停入账并保留备份。"
            return nil
        }
        guard defaults.object(forKey: legacyStorageKey) != nil else { return State() }
        guard let legacyData = defaults.data(forKey: legacyStorageKey),
              let legacy = try? JSONDecoder().decode(LegacyState.self, from: legacyData) else {
            loadIssue = "DeepSeek 历史用量无法读取，已暂停迁移并保留原记录。"
            return nil
        }
        var migrated = State()
        migrated.cumulativeInputTokens = legacy.cumulativeTokens
        migrated.currentTaskInputTokens = legacy.currentTaskTokens
        migrated.currentTaskID = legacy.currentTaskID
        migrated.dailyTokens = legacy.dailyTokens.mapValues {
            DailyTokenUsage(inputTokens: $0, outputTokens: 0)
        }
        migrated.recentRequestIDs = legacy.recentRequestIDs
        migrated.updatedAt = legacy.updatedAt
        guard Self.valid(migrated) else {
            loadIssue = "DeepSeek 历史用量数值异常，已暂停迁移并保留原记录。"
            return nil
        }
        persist(migrated)
        return migrated
    }

    @discardableResult
    private func persist(_ state: State) -> Bool {
        guard loadIssue == nil, let data = try? JSONEncoder().encode(state) else { return false }
        if let previous = defaults.data(forKey: storageKey) {
            guard decodedRecord?.data == previous || (try? JSONDecoder().decode(State.self, from: previous)) != nil else {
                loadIssue = "DeepSeek 用量记录已变化，已暂停入账并保留原记录。"
                return false
            }
            defaults.set(previous, forKey: storageKey + ".backup")
        }
        defaults.set(data, forKey: storageKey)
        decodedRecord = (data, state)
        return true
    }

    private func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

struct DeepSeekBalanceSnapshot: Codable, Equatable {
    let isAvailable: Bool
    let currency: String
    let totalBalance: String
    let grantedBalance: String
    let toppedUpBalance: String
    let fetchedAt: Date

    var currencySymbol: String {
        switch currency.uppercased() {
        case "CNY": return "¥"
        case "USD": return "$"
        case "EUR": return "€"
        default: return currency
        }
    }

    var totalDisplay: String { "\(currencySymbol)\(totalBalance)" }
    var breakdownDisplay: String {
        "赠送 \(currencySymbol)\(grantedBalance)  ·  充值 \(currencySymbol)\(toppedUpBalance)"
    }
}

enum DeepSeekBalanceError: LocalizedError, Equatable {
    case apiKeyMissing
    case invalidAPIKey
    case invalidResponse
    case rateLimited
    case serverError(Int)
    case httpError(Int)
    case network(String)
    case decoding(String)
    case secureStorage

    var errorDescription: String? {
        switch self {
        case .apiKeyMissing: return "尚未设置 DeepSeek 访问密钥"
        case .invalidAPIKey: return "官方服务未接受此 API Key"
        case .invalidResponse: return "DeepSeek 返回了无效响应"
        case .rateLimited: return "余额查询触发频率限制，稍后再试"
        case .serverError(let code): return "DeepSeek 服务暂时异常（\(code)）"
        case .httpError(let code): return "查询失败（HTTP \(code)）"
        case .network(let message): return "网络错误：\(message)"
        case .decoding: return "余额数据格式无法识别"
        case .secureStorage: return "无法访问应用专用凭据文件"
        }
    }
}

/// Official balance endpoint. Credentials are confined to the public app Keychain service.
/// 余额缓存不含凭据，可安全用于离线展示上一次成功结果。
private final class BalanceTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class DeepSeekBalanceService {
    static let shared = DeepSeekBalanceService()

    // Wire schema is the documented public balance API. Parse the fields
    // directly; no imported account/web scraping or external schema code.
    // https://api-docs.deepseek.com/api/get-user-balance/
    private let endpoint = URL(string: "https://api.deepseek.com/user/balance")!
    private let cacheKey = "x100.deepseekBalanceCache.v1"
    private struct IdentityCache: Codable {
        let fingerprint: String
        let snapshot: DeepSeekBalanceSnapshot
    }
    private static func fingerprint(_ apiKey: String) -> String {
        SHA256.hash(data: Data(apiKey.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private let session: URLSession
    private let defaults: UserDefaults

    init(session: URLSession? = nil, defaults: UserDefaults = .standard) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 25
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: configuration, delegate: BalanceTransport(), delegateQueue: nil)
        }
        self.defaults = defaults
    }

    var hasAPIKey: Bool { (try? loadAPIKey()) != nil }

    var cachedSnapshot: DeepSeekBalanceSnapshot? {
        guard let key = try? loadAPIKey(), let data = defaults.data(forKey: cacheKey),
              let cached = try? JSONDecoder().decode(IdentityCache.self, from: data),
              cached.fingerprint == Self.fingerprint(key) else { return nil }
        return cached.snapshot
    }

    // MARK: - 功能注释：saveAPIKey
    // 校验并保存用户输入的 Key；不把 Key 拼入日志或错误详情。
    func saveAPIKey(_ rawValue: String) throws {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw DeepSeekBalanceError.apiKeyMissing }
        guard value.utf8.count <= 512, value.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw DeepSeekBalanceError.invalidAPIKey }
        let data = Data(value.utf8)
        let attributes = [kSecValueData as String:data]
        let result = SecItemUpdate(publicKeyQuery as CFDictionary,attributes as CFDictionary)
        if result == errSecItemNotFound {
            var item = publicKeyQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(item as CFDictionary,nil) == errSecSuccess else { throw DeepSeekBalanceError.secureStorage }
        } else if result != errSecSuccess { throw DeepSeekBalanceError.secureStorage }
        defaults.removeObject(forKey:cacheKey)
    }

    func clearAPIKey() throws {
        let result = SecItemDelete(publicKeyQuery as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw DeepSeekBalanceError.secureStorage }
        defaults.removeObject(forKey: cacheKey)
    }

    // MARK: - 功能注释：fetchBalance
    // 读取官方余额；该入口不生成聊天内容，也不把余额差额直接当成一条 Token 用量。
    @discardableResult
    func fetchBalance(allowed: @escaping () -> Bool = { true },
                      completion: @escaping (Result<DeepSeekBalanceSnapshot, DeepSeekBalanceError>) -> Void) -> URLSessionDataTask? {
        guard allowed() else { completion(.failure(.apiKeyMissing)); return nil }
        let apiKey: String
        do {
            apiKey = try loadAPIKey()
        } catch let error as DeepSeekBalanceError {
            completion(.failure(error))
            return nil
        } catch {
            completion(.failure(.apiKeyMissing))
            return nil
        }

        guard allowed() else { completion(.failure(.apiKeyMissing)); return nil }
        return query(apiKey) { [weak self] result in
            DispatchQueue.main.async {
                guard allowed(), let self, (try? self.loadAPIKey()) == apiKey else {
                    completion(.failure(.apiKeyMissing)); return
                }
                if case .success(let snapshot) = result { self.persist(snapshot, apiKey: apiKey) }
                completion(result)
            }
        }
    }

    // Validate an unsaved candidate without changing the active key or balance.
    @discardableResult
    func validateAndSave(_ raw: String, allowed: @escaping () -> Bool = { true },
                         completion: @escaping (Result<DeepSeekBalanceSnapshot, DeepSeekBalanceError>) -> Void) -> URLSessionDataTask? {
        guard allowed() else { completion(.failure(.apiKeyMissing)); return nil }
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, candidate.utf8.count <= 512,
              candidate.utf8.allSatisfy({ (33...126).contains($0) }) else {
            completion(.failure(.invalidAPIKey)); return nil
        }
        guard allowed() else { completion(.failure(.apiKeyMissing)); return nil }
        return query(candidate) { result in
            DispatchQueue.main.async {
                guard allowed() else { completion(.failure(.apiKeyMissing)); return }
                if case .success(let snapshot) = result {
                    do { try self.saveAPIKey(candidate) }
                    catch { completion(.failure(.secureStorage)); return }
                    self.persist(snapshot, apiKey: candidate)
                }
                completion(result)
            }
        }
    }

    private func query(_ apiKey: String, completion: @escaping (Result<DeepSeekBalanceSnapshot, DeepSeekBalanceError>) -> Void) -> URLSessionDataTask {
        // The official endpoint accepts a read-only HTTP GET with bearer auth.
        // The ephemeral session rejects redirects (BalanceTransport above).
        var outgoing = URLRequest(url: endpoint,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:15)
        outgoing.httpMethod = "GET"
        outgoing.allHTTPHeaderFields = [
            "Accept":"application/json",
            "Authorization":"Bearer " + apiKey,
            "User-Agent":"FangxuPublic/0.1"
        ]
        let task = session.dataTask(with:outgoing) { data,response,failure in
            guard failure == nil else {
                completion(.failure(.network("无法连接到官方余额服务")))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode
            completion(Self.interpretBalanceReply(status:status,bytes:data))
        }
        task.resume()
        return task
    }

    /// Only an HTTP response from the documented API may establish a balance.
    /// Errors are fixed categories; never expose response prose or credentials.
    static func interpretBalanceReply(status: Int?, bytes: Data?, now: Date = Date()) -> Result<DeepSeekBalanceSnapshot,DeepSeekBalanceError> {
        guard let status else { return .failure(.invalidResponse) }
        if status == 401 || status == 403 { return .failure(.invalidAPIKey) }
        if status == 429 { return .failure(.rateLimited) }
        if (500..<600).contains(status) { return .failure(.serverError(status)) }
        guard (200..<300).contains(status) else { return .failure(.httpError(status)) }
        guard let bytes, let balance = try? decodeBalanceResponse(bytes,fetchedAt:now) else {
            return .failure(.invalidResponse)
        }
        return .success(balance)
    }

    static func decodeBalanceResponse(_ data: Data, fetchedAt: Date = Date()) throws -> DeepSeekBalanceSnapshot {
        // Official GET /user/balance schema: boolean availability and an array
        // of currency rows (CNY/USD); monetary amounts are strings, not floats.
        // Refuse invalid or excessively large data rather than showing a guess.
        guard data.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let available = object["is_available"] as? NSNumber,
              CFGetTypeID(available) == CFBooleanGetTypeID(),
              let rows = object["balance_infos"] as? [[String:Any]], !rows.isEmpty else {
            throw DeepSeekBalanceError.invalidResponse
        }
        struct Row {
            let code: String
            let total: String
            let grant: String
            let paid: String
        }
        // Match the prior currency preference: CNY, or otherwise the first
        // returned row. The API documents all rows with exactly these fields,
        // so malformed rows are rejected rather than silently substituting.
        func validatedRow(_ raw: [String:Any]) throws -> Row {
            guard let code = raw["currency"] as? String,
                  let total = raw["total_balance"] as? String,
                  let grant = raw["granted_balance"] as? String,
                  let paid = raw["topped_up_balance"] as? String else {
                throw DeepSeekBalanceError.invalidResponse
            }
            return Row(code:code,total:total,grant:grant,paid:paid)
        }
        let candidates = try rows.map(validatedRow)
        let chosen = candidates.first { $0.code.uppercased() == "CNY" } ?? candidates[0]
        let currency = chosen.code.uppercased()
        func validAmount(_ value: String) -> Bool {
            guard value.utf8.count <= 64,
                  value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 || $0 == 45 }),
                  let number = Double(value), number.isFinite else { return false }
            return true
        }
        guard currency == "CNY" || currency == "USD",
              validAmount(chosen.total), validAmount(chosen.grant), validAmount(chosen.paid) else {
            throw DeepSeekBalanceError.invalidResponse
        }
        return DeepSeekBalanceSnapshot(isAvailable:available.boolValue,currency:currency,
                                       totalBalance:chosen.total,grantedBalance:chosen.grant,
                                       toppedUpBalance:chosen.paid,fetchedAt:fetchedAt)
    }

    private var publicKeyQuery: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:"local.fangxu.publicbeta.deepseek.balance",
         kSecAttrAccount as String:"api-key", kSecUseDataProtectionKeychain as String:true]
    }
    private func loadAPIKey() throws -> String {
        var query = publicKeyQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context=LAContext(); context.interactionNotAllowed=true
        query[kSecUseAuthenticationContext as String] = context
        var result:CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary,&result)
        if status == errSecItemNotFound { throw DeepSeekBalanceError.apiKeyMissing }
        guard status == errSecSuccess, let data = result as? Data, data.count <= 512,
              let key = String(data:data,encoding:.utf8), !key.isEmpty,
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw DeepSeekBalanceError.secureStorage }
        return key
    }
    private func persist(_ snapshot: DeepSeekBalanceSnapshot, apiKey: String) {
        guard (try? loadAPIKey()) == apiKey,
              let data = try? JSONEncoder().encode(IdentityCache(fingerprint: Self.fingerprint(apiKey), snapshot: snapshot)) else { return }
        defaults.set(data, forKey: cacheKey)
    }
}
