import Darwin
import Foundation
import Security

struct AntigravityOfficialQuota {
    struct Limit {
        let percent: Double
        let reset: String?
        let resetSeconds: TimeInterval?
        let explicitResetAt: Date?

        init(percent: Double, reset: String?, resetSeconds: TimeInterval?, explicitResetAt: Date? = nil) {
            self.percent = percent; self.reset = reset; self.resetSeconds = resetSeconds; self.explicitResetAt = explicitResetAt
        }

        var displayPercent: String {
            percent.formatted(.number.precision(.fractionLength(0...2))) + "%"
        }
    }

    /// 一个模型组的两个额度窗口。每周额度耗尽时官方把 5 小时额度标为 Disabled（不适用），此时 fiveHour 为 nil。
    struct Group {
        let fiveHour: Limit?
        let weekly: Limit
    }

    let gemini: Group?
    let claude: Group?

    struct WindowReading: Codable {
        enum Period: String {
            case fiveHour = "x100.antigravityOfficialFiveHourQuota"
            case weekly = "x100.antigravityOfficialWeeklyQuota"
            case claudeFiveHour = "x100.antigravityOfficialClaudeFiveHourQuota"
            case claudeWeekly = "x100.antigravityOfficialClaudeWeeklyQuota"
        }
        let percent: Double
        let readAt: Date
        let resetsAt: Date?
        // Optional for backward-compatible cached reads. Only the successfully
        // parsed weekly group can attest that the official 5h bucket is disabled.
        let sessionDisabled: Bool?

        init(limit: Limit, readAt: Date, sessionDisabled: Bool? = nil) {
            percent = limit.percent
            self.readAt = readAt
            resetsAt = limit.explicitResetAt ?? limit.resetSeconds.map { readAt.addingTimeInterval($0) }
            self.sessionDisabled = limit.percent == 0 && sessionDisabled == true ? true : nil
        }

        func isUsable(at now: Date) -> Bool {
            guard (0...100).contains(percent), readAt <= now else { return false }
            return resetsAt.map { $0 > now } ?? (now.timeIntervalSince(readAt) <= 600)
        }

        static func load(_ period: Period, defaults: UserDefaults = .standard) -> Self? {
            guard let data = defaults.data(forKey: period.rawValue) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }

        func save(_ period: Period, defaults: UserDefaults = .standard) {
            if let data = try? JSONEncoder().encode(self) {
                defaults.set(data, forKey: period.rawValue)
            }
        }
    }

    private static let ansi = try! NSRegularExpression(pattern: #"\x1B\[[0-?]*[ -/]*[@-~]|\x1B\][^\x07]*\x07"#)

    private static func displayText(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        return ansi.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }

    private static let geminiHeading = "GEMINI MODELS"
    private static let claudeHeading = "CLAUDE AND GPT MODELS"

    /// 取某个模型组的文本：从其标题起，到另一个组的标题（或结尾）止。
    private static func groupText(_ heading: String, other: String, in text: String) -> Substring? {
        guard let start = text.range(of: heading, options: [.caseInsensitive, .backwards]) else { return nil }
        let rest = text[start.upperBound...]
        let end = rest.range(of: other, options: .caseInsensitive)?.lowerBound ?? rest.endIndex
        return rest[..<end]
    }

    private static func parseGroup(_ group: Substring) -> Group? {
        let lines = group.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }

        func limit(_ title: String) -> Limit? {
            guard let index = lines.firstIndex(of: title), lines.indices.contains(index + 1) else { return nil }
            let bar = lines[index + 1]
            guard let number = bar.range(of: #"(?:100|[0-9]{1,2})(?:\.[0-9]+)?(?=%\s*$)"#, options: .regularExpression),
                  let percent = Double(bar[number]),
                  (0...100).contains(percent),
                  number.lowerBound == bar.startIndex || bar[bar.index(before: number.lowerBound)].isWhitespace
            else { return nil }
            let resetPrefix = "Refreshes in "
            let duration = lines.indices.contains(index + 2) && lines[index + 2].hasPrefix(resetPrefix)
                ? String(lines[index + 2].dropFirst(resetPrefix.count)) : nil
            let reset = duration.map {
                $0.replacingOccurrences(of: "d", with: "天")
                    .replacingOccurrences(of: "h", with: "小时")
                    .replacingOccurrences(of: "m", with: "分钟")
                    .replacingOccurrences(of: "s", with: "秒")
                    .replacingOccurrences(of: " ", with: "")
            }
            let resetSeconds = duration.flatMap { value -> TimeInterval? in
                let units: [Character: Double] = ["d": 86_400, "h": 3_600, "m": 60, "s": 1]
                let parts = value.split(whereSeparator: \.isWhitespace)
                guard !parts.isEmpty else { return nil }
                var total: TimeInterval = 0
                for part in parts {
                    guard let unit = part.last, let scale = units[unit],
                          let count = UInt(part.dropLast()) else { return nil }
                    total += Double(count) * scale
                }
                return total <= 366 * 86_400 ? total : nil
            }
            return Limit(percent: percent, reset: reset, resetSeconds: resetSeconds)
        }
        guard let weekly = limit("Weekly Limit Remaining") else { return nil }
        if let fiveHour = limit("Five Hour Limit Remaining") {
            return Group(fiveHour: fiveHour, weekly: weekly)
        }
        // 仅当每周额度确已用尽、且官方明确标注 Disabled 时，才接受没有 5 小时读数；
        // 其他缺失仍按读取失败处理，不猜测。
        guard weekly.percent == 0,
              let index = lines.firstIndex(of: "Five Hour Limit Remaining"),
              lines.indices.contains(index + 1),
              lines[index + 1].hasPrefix("Disabled")
        else { return nil }
        return Group(fiveHour: nil, weekly: weekly)
    }

    static func parse(_ text: String) -> Self? {
        let gemini = groupText(geminiHeading, other: "CLAUDE", in: text).flatMap(parseGroup)
        let claude = groupText(claudeHeading, other: geminiHeading, in: text).flatMap(parseGroup)
        guard gemini != nil || claude != nil else { return nil }
        return Self(gemini: gemini, claude: claude)
    }

    struct SetupTarget {
        let executable: URL
        let directory: URL
        var command: String {
            func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
            return "cd -- " + quote(directory.path) + " && env -u GEMINI_API_KEY " + quote(executable.path)
        }
    }

    static func setupTarget(createWorkspace: Bool = false) -> Result<SetupTarget, ReadError> {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fm = FileManager.default
        let candidates = [
            home.appendingPathComponent(".local/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
        ]
        let executableCandidates = candidates.filter { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard !executableCandidates.isEmpty else { return .failure(.missingCLI) }
        guard let executable = executableCandidates.first(where: isOfficialCLI)?.resolvingSymlinksInPath()
        else { return .failure(.untrustedCLI) }

        // Preserve the established workspace when it exists, including refusing
        // any unsafe replacement. New customers may not have a development tree;
        // only their explicit first-match gesture can create a stable private one.

        guard let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String,
              Bundle.main.bundleIdentifier == "local.fangxu.publicbeta",
              !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return .failure(.workspaceMissing) }
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return privateWorkspace(supportBase: support, productName: name, create: createWorkspace)
            .map { SetupTarget(executable: executable, directory: $0) }
    }

    /// Google's signed official CLI; fail closed for unrelated, unsigned or
    /// tampered candidates. Verification performs no network or process launch.
    private static let signatureLock = NSLock()
    private static var signatureCache: (AntigravityQuotaJSONTransport.FileStamp, Bool)?

    static func isOfficialCLI(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        guard let stamp = AntigravityQuotaJSONTransport.FileStamp.read(resolved),
              stamp.owner == getuid() || stamp.owner == 0,
              stamp.mode & 0o022 == 0,
              FileManager.default.isExecutableFile(atPath: resolved.path) else { return false }
        signatureLock.lock(); defer { signatureLock.unlock() }
        if let cached = signatureCache, cached.0 == stamp { return cached.1 }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let expected = #"anchor apple generic and identifier "cli" and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        let valid: Bool
        if SecStaticCodeCreateWithPath(resolved as CFURL, [], &code) == errSecSuccess,
           SecRequirementCreateWithString(expected as CFString, [], &requirement) == errSecSuccess,
           let code, let requirement {
            valid = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
        } else { valid = false }
        guard AntigravityQuotaJSONTransport.FileStamp.read(resolved) == stamp else { return false }
        signatureCache = (stamp, valid)
        return valid
    }

    private static func pathExists(_ url: URL, fileManager: FileManager) -> Bool {
        fileManager.fileExists(atPath: url.path)
            || (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func isSafeOwnedDirectory(_ directory: URL, fileManager: FileManager) -> Bool {
        guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path,
              let attributes = try? fileManager.attributesOfItem(atPath: directory.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let owner = attributes[.ownerAccountID] as? NSNumber, owner.uint32Value == getuid(),
              let mode = attributes[.posixPermissions] as? NSNumber, mode.uint16Value & 0o022 == 0
        else { return false }
        return true
    }

    /// Explicit first-match only. Never move, empty, chmod or trust any existing
    /// directory. Create only the product's private quota workspace with mode 0700.
    static func privateWorkspace(supportBase: URL, productName: String, create: Bool,
                                 fileManager: FileManager = .default) -> Result<URL, ReadError> {
        guard !productName.isEmpty, productName.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              isSafeOwnedDirectory(supportBase, fileManager: fileManager)
        else { return .failure(.unsafeWorkspace) }
        let product = supportBase.appendingPathComponent(productName, isDirectory: true)
        let workspace = product.appendingPathComponent("quota-workspace", isDirectory: true)
        if !pathExists(product, fileManager: fileManager) {
            guard create else { return .failure(.workspaceMissing) }
            do { try fileManager.createDirectory(at: product, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700]) }
            catch { return .failure(.unsafeWorkspace) }
        }
        guard isSafeOwnedDirectory(product, fileManager: fileManager) else { return .failure(.unsafeWorkspace) }
        if !pathExists(workspace, fileManager: fileManager) {
            guard create else { return .failure(.workspaceMissing) }
            do { try fileManager.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700]) }
            catch { return .failure(.unsafeWorkspace) }
        }
        guard isSafeDedicatedWorkspace(workspace, fileManager: fileManager),
              let attributes = try? fileManager.attributesOfItem(atPath: workspace.path),
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.uint16Value & 0o077 == 0
        else { return .failure(.unsafeWorkspace) }
        return .success(workspace)
    }

    static func isSafeDedicatedWorkspace(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        guard directory.lastPathComponent == "quota-workspace",
              isSafeOwnedDirectory(directory, fileManager: fileManager),
              let entries = try? fileManager.contentsOfDirectory(atPath: directory.path)
        else { return false }
        return entries.isEmpty
    }

    static func read(createWorkspace: Bool = false, allowed: () -> Bool = { true }) -> Result<Self, ReadError> {
        guard allowed() else { return .failure(.unavailable) }
        return setupTarget(createWorkspace: createWorkspace).flatMap { target in
            guard allowed(), let route = AntigravityQuotaJSONTransport.route(for: target,allowed:allowed),
                  allowed() else { return .failure(.unavailable) }
            if route == .legacy { return .failure(.unavailable) }
            return AntigravityQuotaJSONTransport.query(target, route: route,allowed:allowed)
        }
    }

    enum ReadError: Error, Equatable {
        case missingCLI, untrustedCLI, workspaceMissing, trustRequired, initialSetup, signInRequired, unsafeWorkspace, unavailable

        var message: String {
            switch self {
            case .missingCLI: return "未找到 Antigravity CLI"
            case .untrustedCLI: return "Antigravity CLI 未通过官方签名验证"
            case .workspaceMissing: return "专用额度工作区不存在，请先点击首次匹配"
            case .trustRequired: return "专用额度查询目录尚未获得官方 CLI 信任"
            case .initialSetup: return "请先完成 Antigravity CLI 的首次设置"
            case .signInRequired: return "请在官方 Antigravity CLI 中确认登录后重试"
            case .unsafeWorkspace: return "专用额度工作区非空或路径不安全；已停止，未修改信任"
            case .unavailable: return "Gemini 官方额度查询暂不可用"
            }
        }
    }
}

/// Official-only refresh budget: accelerate only the visible quota page.
/// A failed attempt always gets the existing one-minute backoff.
enum AntigravityQuotaRefreshPolicy {
    static func cooldown(failed: Bool, visibleQuotaPage: Bool) -> TimeInterval {
        failed ? 60 : visibleQuotaPage ? 120 : 300
    }
}

/// 负责限频查询 Gemini 官方 5 小时与每周额度，并缓存最近一次成功读数供贴边栏展示。
final class AntigravityQuotaCoordinator {
    private(set) var weeklyReading: AntigravityOfficialQuota.WindowReading?
    private(set) var fiveHourReading: AntigravityOfficialQuota.WindowReading?
    private(set) var claudeWeeklyReading: AntigravityOfficialQuota.WindowReading?
    private(set) var claudeFiveHourReading: AntigravityOfficialQuota.WindowReading?
    private let defaults: UserDefaults
    private let reader: (Bool, () -> Bool) -> Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError>
    private(set) var refreshFailed = false
    // Never treat a disk-cached reading as a new official observation.
    // The CLI output does not expose account identity.
    private(set) var lastCompactOfficialRead: Date?
    private(set) var readInProgress = false
    private var lastAttempt = Date.distantPast
    private var completions: [(Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError>) -> Void] = []
    private var creatingWorkspace = false
    private let collectionAuthorization: () -> (() -> Bool)?
    private var activeAuthorization: (() -> Bool)?
    private typealias Callback = (Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError>) -> Void
    private var pendingChecks: [(allowed: () -> Bool, create: Bool, callback: Callback)] = []

    init(defaults: UserDefaults = .standard,
         collectionAuthorization: @escaping () -> (() -> Bool)? = { { true } },
         reader: @escaping (Bool, () -> Bool) -> Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError> = {
             AntigravityOfficialQuota.read(createWorkspace:$0,allowed:$1)
         }) {
        self.defaults = defaults; self.collectionAuthorization = collectionAuthorization; self.reader = reader
        weeklyReading = AntigravityOfficialQuota.WindowReading.load(.weekly, defaults:defaults)
        fiveHourReading = AntigravityOfficialQuota.WindowReading.load(.fiveHour, defaults:defaults)
        claudeWeeklyReading = AntigravityOfficialQuota.WindowReading.load(.claudeWeekly, defaults:defaults)
        claudeFiveHourReading = AntigravityOfficialQuota.WindowReading.load(.claudeFiveHour, defaults:defaults)
    }
    func collectionInterrupted() {
        lastCompactOfficialRead = nil
        lastAttempt = .distantPast
        refreshFailed = false
    }
    var onUpdated: (() -> Void)?
    var onReadResult: ((Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError>) -> Void)?

    func refresh(force: Bool = false, createWorkspace: Bool = false, visibleQuotaPage: Bool = false, completion: ((Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError>) -> Void)? = nil) {
        guard let allowed = collectionAuthorization(), allowed() else { completion?(.failure(.unavailable)); return }
        let now = Date()
        let cooldown = AntigravityQuotaRefreshPolicy.cooldown(failed: refreshFailed, visibleQuotaPage: visibleQuotaPage)
        if readInProgress {
            if let completion {
                if activeAuthorization?() != true || (createWorkspace && !creatingWorkspace) {
                    pendingChecks.append((allowed, createWorkspace, completion))
                } else { completions.append(completion) }
            }
            return
        }
        guard force || now.timeIntervalSince(lastAttempt) >= cooldown else {
            completion?(.failure(.unavailable)); return
        }
        guard !CommandLine.arguments.contains(where: { $0.hasPrefix("--self-test-") }) else {
            completion?(.failure(.unavailable)); return
        }
        if let completion { completions.append(completion) }
        lastAttempt = now
        readInProgress = true
        creatingWorkspace = createWorkspace
        activeAuthorization = allowed
        DispatchQueue.global(qos: .utility).async { [weak self, reader] in
            let result = allowed() ? reader(createWorkspace, allowed) : .failure(.unavailable)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readInProgress = false
                self.creatingWorkspace = false
                self.activeAuthorization = nil
                let accepted = allowed()
                let quota = accepted ? try? result.get() : nil
                self.refreshFailed = quota == nil
                self.lastCompactOfficialRead = nil
                if let quota {
                    let readAt = Date()
                    self.lastCompactOfficialRead = readAt
                    typealias Reading = AntigravityOfficialQuota.WindowReading
                    typealias Period = Reading.Period
                    func store(_ limit: AntigravityOfficialQuota.Limit?, _ period: Period, sessionDisabled: Bool? = nil) -> Reading? {
                        guard let limit else {
                            self.defaults.removeObject(forKey: period.rawValue)
                            return nil
                        }
                        let reading = Reading(limit: limit, readAt: readAt, sessionDisabled: sessionDisabled)
                        reading.save(period,defaults:self.defaults)
                        return reading
                    }
                    // 某个模型组本次没有读到时，保留其上一次读数，由 isUsable 判断是否仍然有效。
                    if let gemini = quota.gemini {
                        self.weeklyReading = store(gemini.weekly, .weekly, sessionDisabled: gemini.fiveHour == nil)
                        self.fiveHourReading = store(gemini.fiveHour, .fiveHour)
                    }
                    if let claude = quota.claude {
                        self.claudeWeeklyReading = store(claude.weekly, .claudeWeekly, sessionDisabled: claude.fiveHour == nil)
                        self.claudeFiveHourReading = store(claude.fiveHour, .claudeFiveHour)
                    }
                }
                let callbacks = self.completions
                self.completions.removeAll()
                self.onUpdated?()
                if accepted { self.onReadResult?(result) }
                callbacks.forEach { $0(accepted ? result : .failure(.unavailable)) }
                let queued = self.pendingChecks
                self.pendingChecks.removeAll()
                let current = queued.filter { $0.allowed() }
                queued.filter { !$0.allowed() }.forEach { $0.callback(.failure(.unavailable)) }
                if !current.isEmpty {
                    self.refresh(force: true, createWorkspace: current.contains { $0.create }) { response in
                        current.forEach { $0.callback($0.allowed() ? response : .failure(.unavailable)) }
                    }
                }
            }
        }
    }
}
