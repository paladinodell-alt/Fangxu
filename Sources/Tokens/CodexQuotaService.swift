// MARK: - 功能模块：Codex 账号身份与官方额度
// 职责：只读解析当前 Codex 登录态，异步查询官方 5 小时与每周额度，并按登录态指纹、邮箱和重置周期隔离缓存。
// 主要入口：CodexProfileMenuController.refreshUsage / menuUsage；CodexUsageReader；CodexAuthLocator
// 数据与边界：独立 CLI 配置；应用不读任何身份认证文件。
// 维护索引：../../docs/功能索引.md

import CryptoKit
import Darwin
import Security
import Foundation

struct CodexAvailableReset: Codable, Equatable {
    let resetType: String
    let expiresAt: Date?
}

struct CodexUsageSnapshot: Codable, Equatable {
    /// 保留原字段作为周窗口，兼容已有缓存与调用点。
    let usedPercent: Double
    let windowDurationMins: Int
    let resetsAt: Date
    /// 5 小时窗口是新增可选字段，旧版缓存仍可直接解码。
    let fiveHourUsedPercent: Double?
    let fiveHourWindowDurationMins: Int?
    let fiveHourResetsAt: Date?
    let planType: String?
    let updatedAt: Date

    var resetAvailableCount: Int? = nil
    var availableResets: [CodexAvailableReset]? = nil
    var creditsBalance: String? = nil
    var creditsUnlimited: Bool? = nil

    var remainingPercent: Double {
        max(0, min(100, 100 - usedPercent))
    }

    var fiveHourRemainingPercent: Double? {
        guard fiveHourWindowDurationMins == 300, let used = fiveHourUsedPercent,
              used.isFinite, used >= 0, let reset = fiveHourResetsAt,
              reset.timeIntervalSince1970.isFinite else { return nil }
        return max(0, min(100, 100 - used))
    }

    func isCurrent(at now: Date = Date(), refreshFailed: Bool = false) -> Bool {
        !refreshFailed && windowDurationMins == 10_080 && usedPercent.isFinite && usedPercent >= 0
            && now.timeIntervalSince(updatedAt) >= -60
            && now.timeIntervalSince(updatedAt) <= 120 && resetsAt > now
    }

    func isFiveHourCurrent(at now: Date = Date(), refreshFailed: Bool = false) -> Bool {
        !refreshFailed && fiveHourRemainingPercent != nil
            && now.timeIntervalSince(updatedAt) >= -60
            && now.timeIntervalSince(updatedAt) <= 120
            && (fiveHourResetsAt.map { $0 > now } ?? false)
    }
}

/// stdio 是字节流，一条 JSON 可以分多次到达；必须保留未完成的行。
struct CodexRPCLineBuffer {
    private var pending = Data()

    mutating func append(_ data: Data, responseID: Int) throws -> [String: Any]? {
        pending.append(data)
        guard pending.count <= 4 * 1024 * 1024 else {
            throw CodexUsageReadError.invalidResponse
        }
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[..<newline]
            let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
            pending.removeSubrange(...newline)
            if let object, (object["id"] as? NSNumber)?.intValue == responseID { return object }
        }
        return nil
    }
}

enum CodexUsageReader {
    /// Only the official CLI owns credentials. The public app never opens or
    /// copies an authentication file. Use its own opt-in CODEX_HOME only.
    static func read(allowed: () -> Bool) throws -> (usage:CodexUsageSnapshot, identity:SHA256.Digest) {
        guard allowed() else { throw CodexUsageReadError.connectionClosed }
        let directory = AppDataDirectory.directoryURL.appendingPathComponent("CodexQuota", isDirectory:true)
        let fm = FileManager.default
        guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().path,
              let attrs = try? fm.attributesOfItem(atPath: directory.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 511) & 0o077 == 0
        else { throw CodexProfileError.authNotFound }
        let executable = try codexExecutable()
        guard allowed(), let authorizedStamp = AntigravityQuotaJSONTransport.FileStamp.read(executable) else { throw CodexUsageReadError.connectionClosed }
        let arguments = ["-c","cli_auth_credentials_store=\"file\"","app-server","--stdio"]
        let initializeTimeout: TimeInterval = 8, requestTimeout: TimeInterval = 35
        let environment = ["HOME":fm.homeDirectoryForCurrentUser.path, "PATH":"/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "CODEX_HOME":directory.path, "LANG":"en_US.UTF-8"]
        guard allowed(), authorizedStamp == AntigravityQuotaJSONTransport.FileStamp.read(executable) else { throw CodexUsageReadError.connectionClosed }
        let transport = try CodexQuotaRPCTransport(executable: executable, arguments: arguments, environment: environment)
        defer { transport.shutdown() }
        let initializeDeadline = ProcessInfo.processInfo.systemUptime + initializeTimeout
        try transport.send(
            [
                "method": "initialize",
                "id": 0,
                "params": [
                    "clientInfo": [
                        "name": "fangxu_public",
                        "title": "Fangxu Public",
                        "version": Bundle.main.object(
                            forInfoDictionaryKey: "CFBundleShortVersionString"
                        ) as? String ?? "unknown",
                    ],
                ],
            ],
            deadline: initializeDeadline, allowed:allowed
        )
        do {
            let initialized = try transport.response(id: 0, deadline: initializeDeadline, allowed:allowed)
            guard initialized["error"] == nil else { throw CodexUsageReadError.initializationFailed }
        } catch CodexUsageReadError.responseTimedOut {
            throw CodexUsageReadError.initializationTimedOut
        }
        let requestDeadline = ProcessInfo.processInfo.systemUptime + requestTimeout
        try transport.send(
            ["method": "initialized", "params": [:] as [String: Any]],
            deadline: requestDeadline, allowed:allowed
        )
        func account() throws -> Data {
            try transport.send(["method":"account/read","id":6,"params":["refreshToken":false]],deadline:requestDeadline,allowed:allowed)
            let response = try transport.response(id:6,deadline:requestDeadline,allowed:allowed)
            guard let result = response["result"] as? [String:Any],
                  let account = result["account"] as? [String:Any],
                  account["type"] as? String == "chatgpt" else { throw CodexProfileError.authNotFound }
            return try JSONSerialization.data(withJSONObject:account,options:.sortedKeys)
        }
        let identity = try account()
        try transport.send(
            ["method": "account/rateLimits/read", "id": 7],
            deadline: requestDeadline, allowed:allowed
        )
        let response = try transport.response(id: 7, deadline: requestDeadline, allowed:allowed)
        if let error = response["error"] as? [String: Any],
           let message = error["message"] as? String,
           message.localizedCaseInsensitiveContains("token_expired")
            || message.localizedCaseInsensitiveContains("refresh token")
            || message.localizedCaseInsensitiveContains("401 Unauthorized") {
            throw CodexProfileError.authenticationExpired
        }
        if let error = response["error"] as? [String: Any] {
            let message = (error["message"] as? String ?? "").lowercased()
            // 只暴露固定分类，不把服务端响应、凭据或账号标识带到日志和界面。
            if message.contains("403") { throw CodexUsageReadError.accessDenied }
            if message.contains("429") { throw CodexUsageReadError.rateLimited }
            if message.contains("timed out") || message.contains("timeout") {
                throw CodexUsageReadError.responseTimedOut
            }
            if message.contains("request") || message.contains("connect") {
                throw CodexUsageReadError.networkFailure
            }
            throw CodexUsageReadError.serviceFailure
        }
        guard identity == (try account()), allowed() else { throw CodexUsageReadError.connectionClosed }
        return (try parse(response), SHA256.hash(data:identity))
    }

    static func parse(_ response: [String: Any]) throws -> CodexUsageSnapshot {
        guard let result = response["result"] as? [String: Any] else {
            throw CodexUsageReadError.invalidResponse
        }
        // 多桶响应优先取 Codex；绝不能把其他模型的额度当作 Codex 周额度。
        let buckets = result["rateLimitsByLimitId"] as? [String: Any]
        let rateLimits: [String: Any]
        if let buckets, !buckets.isEmpty {
            guard let codex = buckets["codex"] as? [String: Any] else {
                throw CodexUsageReadError.invalidResponse
            }
            rateLimits = codex
        } else if let legacy = result["rateLimits"] as? [String: Any] {
            rateLimits = legacy
        } else { throw CodexUsageReadError.invalidResponse }
        let primary = rateLimits["primary"] as? [String: Any]
        let secondary = rateLimits["secondary"] as? [String: Any]
        let candidates = [secondary, primary].compactMap { $0 }
        let weekly = candidates.first {
            integer($0["windowDurationMins"]) == 7 * 24 * 60
        }
        guard let weekly,
              let usedPercent = number(weekly["usedPercent"])?.doubleValue,
              let windowMinutes = integer(weekly["windowDurationMins"]),
              let resetTimestamp = number(weekly["resetsAt"])?.doubleValue,
              usedPercent.isFinite, usedPercent >= 0,
              resetTimestamp.isFinite, resetTimestamp > 0, resetTimestamp < 253_402_300_800 else {
            throw CodexUsageReadError.invalidResponse
        }
        let shortWindow = candidates.first {
            integer($0["windowDurationMins"]) == 300
        }
        let shortUsedPercent = (number(shortWindow?["usedPercent"])?.doubleValue)
            .flatMap { $0.isFinite && $0 >= 0 ? max(0, min(100, $0)) : nil }
        let shortResetTimestamp = (number(shortWindow?["resetsAt"])?.doubleValue)
            .flatMap { $0.isFinite && $0 > 0 && $0 < 253_402_300_800 ? $0 : nil }
        let resetSummary = result["rateLimitResetCredits"] as? [String: Any]
        let resetCount = integer(resetSummary?["availableCount"])
        let availableResets = (resetSummary?["credits"] as? [[String: Any]])?.compactMap { row -> CodexAvailableReset? in
            guard row["status"] as? String == "available", let type = row["resetType"] as? String else { return nil }
            let expiration = number(row["expiresAt"])?.doubleValue
            let date = expiration.flatMap { $0.isFinite && $0 > 0 && $0 < 253_402_300_800 ? Date(timeIntervalSince1970: $0) : nil }
            return CodexAvailableReset(resetType: type, expiresAt: date)
        }
        let credits = rateLimits["credits"] as? [String: Any]
        let creditBalance = (credits?["balance"] as? String).flatMap { value -> String? in
            guard let balance = Double(value), balance.isFinite, balance >= 0 else { return nil }
            return value
        }
        return CodexUsageSnapshot(
            // 官方值偶尔会超过 100%，保留原值供菜单栏显示超限状态。
            usedPercent: max(0, usedPercent),
            windowDurationMins: windowMinutes,
            resetsAt: Date(timeIntervalSince1970: resetTimestamp),
            fiveHourUsedPercent: shortUsedPercent,
            fiveHourWindowDurationMins: shortUsedPercent == nil || shortResetTimestamp == nil ? nil : 300,
            fiveHourResetsAt: shortResetTimestamp.map {
                Date(timeIntervalSince1970: $0)
            },
            planType: rateLimits["planType"] as? String,
            updatedAt: Date(),
            resetAvailableCount: resetCount.flatMap { $0 >= 0 ? $0 : nil },
            availableResets: availableResets,
            creditsBalance: creditBalance,
            creditsUnlimited: credits?["unlimited"] as? Bool
        )
    }

    static func codexExecutable() throws -> URL {
        let paths = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex"
        ]
        for path in paths {
            let url = URL(fileURLWithPath:path)
            guard FileManager.default.isExecutableFile(atPath:path),
                  url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else { continue }
            var code:SecStaticCode?, requirement:SecRequirement?
            let rule = "anchor apple generic and certificate leaf[subject.OU] = \"2DC432GLL2\""
            guard SecStaticCodeCreateWithPath(url as CFURL,[],&code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(rule as CFString,[],&requirement) == errSecSuccess, let requirement,
                  SecStaticCodeCheckValidity(code,SecCSFlags(rawValue:kSecCSStrictValidate),requirement) == errSecSuccess
            else { continue }
            return url
        }
        throw CodexProfileError.storageFailure
    }

    static func independentLoginCommand() throws -> String {
        let executable = try codexExecutable()
        guard AppDataDirectory.migrationBlockReason == nil else { throw CodexProfileError.storageFailure }
        let directory = AppDataDirectory.directoryURL.appendingPathComponent("CodexQuota",isDirectory:true)
        let fm = FileManager.default
        if !fm.fileExists(atPath:directory.path) {
            try fm.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        }
        guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().path,
              let attrs = try? fm.attributesOfItem(atPath:directory.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 511) & 0o077 == 0 else { throw CodexProfileError.storageFailure }
        func quote(_ v:String) -> String { "'" + v.replacingOccurrences(of:"'",with:"'\"'\"'") + "'" }
        return "cd -- " + quote(directory.path) + " && env -i HOME=" + quote(fm.homeDirectoryForCurrentUser.path) + " PATH=/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin LANG=en_US.UTF-8 CODEX_HOME=" + quote(directory.path) + " " + quote(executable.path) + " -c " + quote("cli_auth_credentials_store=\"file\"") + " login"
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let n = number(value), n.doubleValue.isFinite,
              n.doubleValue >= 0, n.doubleValue < Double(Int.max),
              n.doubleValue.rounded(.towardZero) == n.doubleValue else { return nil }
        return n.intValue
    }

    private static func number(_ value: Any?) -> NSNumber? {
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? nil : number
        }
        if let value = value as? String, let double = Double(value) {
            return NSNumber(value: double)
        }
        return nil
    }
}

enum CodexUsageReadError: Error {
    case initializationFailed, responseTimedOut, accessDenied, rateLimited, networkFailure, serviceFailure, invalidResponse
    case initializationTimedOut, connectionClosed

    var displayText: String {
        switch self {
        case .initializationFailed: return "额度服务启动失败"
        case .initializationTimedOut: return "额度服务启动超时"
        case .connectionClosed: return "额度连接已中断"
        case .responseTimedOut: return "额度查询超时"
        case .accessDenied: return "额度服务拒绝访问"
        case .rateLimited: return "额度查询频率受限"
        case .networkFailure: return "额度网络不可用"
        case .serviceFailure: return "额度服务暂不可用"
        case .invalidResponse: return "未取得有效周额度"
        }
    }
}

enum CodexProfileError: Error { case authNotFound, authenticationExpired, storageFailure }

// No credentials, email, account identifier or cross-launch cache is recorded.
// Refreshes are coalesced, revoked permissions discard all old completions.
final class CodexProfileMenuController {
    private let collectionAuthorization: () -> (() -> Bool)?
    var onUsageUpdated: (() -> Void)?
    private(set) var credentialGeneration: UInt64 = 0
    private var accountIdentity: SHA256.Digest?
    private(set) var usageErrorText: String?
    private(set) var lastUsageNeedsSignIn = false
    private(set) var lastVerifiedQuotaRefreshAt: Date?
    private var reading: CodexUsageSnapshot?
    private var lastAttempt = Date.distantPast
    private var inFlight = false
    private var callbacks: [() -> Void] = []
    init(collectionAuthorization: @escaping () -> (() -> Bool)?) {
        self.collectionAuthorization = collectionAuthorization
    }
    var currentUsage: CodexUsageSnapshot? {
        guard collectionAuthorization()?() == true,
              let reading, reading.isCurrent(refreshFailed:usageErrorText != nil) else { return nil }
        return reading
    }
    var verifiedCurrentUsage: CodexUsageSnapshot? { currentUsage }
    func collectionInterrupted() {
        credentialGeneration &+= 1
        accountIdentity = nil
        reading = nil; lastVerifiedQuotaRefreshAt = nil; lastAttempt = .distantPast
        usageErrorText = "接入已暂停，待重新验证"; lastUsageNeedsSignIn = false
    }
    func refreshUsage(force: Bool, completion: @escaping () -> Void) {
        guard let allowed = collectionAuthorization(), allowed() else { completion(); return }
        if inFlight { callbacks.append(completion); return }
        if !force && Date().timeIntervalSince(lastAttempt) < 60 { completion(); return }
        lastAttempt = Date(); inFlight = true; callbacks.append(completion)
        let generation = credentialGeneration
        DispatchQueue.global(qos:.utility).async { [weak self] in
            let result = Result { try CodexUsageReader.read(allowed:allowed) }
            DispatchQueue.main.async {
                guard let self else { return }
                defer {
                    self.inFlight = false
                    let completions = self.callbacks; self.callbacks.removeAll()
                    self.onUsageUpdated?(); completions.forEach { $0() }
                }
                guard allowed(), self.credentialGeneration == generation else { return }
                switch result {
                case .success(let verified):
                    if self.accountIdentity != verified.identity { self.credentialGeneration &+= 1 }
                    self.accountIdentity = verified.identity
                    self.reading = verified.usage; self.usageErrorText = nil
                    self.lastUsageNeedsSignIn = false; self.lastVerifiedQuotaRefreshAt = Date()
                case .failure(let error):
                    if self.accountIdentity != nil { self.credentialGeneration &+= 1 }; self.accountIdentity = nil
                    self.reading = nil; self.lastVerifiedQuotaRefreshAt = nil
                    self.lastUsageNeedsSignIn = error is CodexProfileError
                    self.usageErrorText = (error as? CodexUsageReadError)?.displayText ?? "公开版独立 Codex 账号未连接"
                }
            }
        }
    }
}
