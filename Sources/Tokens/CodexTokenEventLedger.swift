// MARK: - 功能模块：累计 Token 事件账本
// 职责：按会话身份与事件证据去重登记可确认新增，维持持久累计。
// 主要入口：CodexTokenEventLedger.refresh / load
// 数据与边界：原子持久化、单写者与损坏保护；缓存/推理不额外重复累加，无法确认的增量保留待核对。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation
#if canImport(IslandKit)
import IslandKit
#endif
import CryptoKit
import Darwin

/// Forward-only accounting. The v2 total is a frozen opening balance, not re-summed.
/// Historic differences and ambiguous events remain reviewable, never auto-migrated.
enum CodexTokenLedgerError: Error { case invalidState, locked, overflow, invalidScope }

struct CodexTokenVector: Codable, Equatable {
    let values: [Int64?]
    var total: Int64 { values[4]! }
    static func parse(_ object: Any?) -> Self? {
        guard let object = object as? [String: Any] else { return nil }
        var values: [Int64?] = []
        for key in ["input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"] {
            guard let raw = object[key] else { values.append(nil); continue }
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue >= 0, n.doubleValue < Double(Int64.max),
                  n.doubleValue.rounded(.towardZero) == n.doubleValue else { return nil }
            values.append(n.int64Value)
        }
        if values[4] == nil, let input = values[0], let output = values[2] {
            let (sum, overflow) = input.addingReportingOverflow(output)
            guard !overflow else { return nil }
            values[4] = sum
        }
        guard values[4] != nil else { return nil }
        return Self(values: values)
    }
    func isIncrement(from old: Self, equalTo last: Self) -> Bool {
        for i in values.indices {
            if let a = values[i], let b = old.values[i], let c = last.values[i], a - b != c { return false }
        }
        return total >= old.total && total - old.total == last.total
    }
}

struct CodexTokenEventLedgerState: Codable, Equatable {
    struct Cursor: Codable, Equatable {
        var offset: UInt64 = 0
        var prefix = ""
        var tail = ""
        var modified: TimeInterval = 0
        var owner: String?
        var parent: String?
        var forkActive = false
        var embeddedMetadata = false
        var previous: CodexTokenVector?
        var epoch = 0
        var previousEpoch = -1
        var fileIdentity: TokenFileIdentity?
    }
    struct Review: Codable, Equatable {
        let file: String
        let reason: String
        let tokens: Int64
        let timestamp: Date?
        let historical: Bool
    }
    var version = 3
    var openingBalance: Int64
    var cutover: Date
    var added: Int64 = 0
    var acceptedEvents = 0
    // Optional v3 extension. Only verified event deltas collected in a new
    // explicit consent interval; never reconstruct old daily totals.
    var scopedDailyTokens: [String: [String: Int64]]?
    var historicalByFile: [String: Int64] = [:]
    var files: [String: Cursor] = [:]
    var seen: Set<String> = []
    var ownersBySignature: [String: Set<String>] = [:]
    var parents: [String: String] = [:]
    var knownOwners: Set<String> = []
    var reviews: [String: Review] = [:]
    var lastRefreshAt: Date?
    var lastScanBytes: UInt64?
    var lastScanSeconds: Double?
    var total: Int64 { openingBalance + added }
    var statusText: String {
        let pending = reviews.values.filter { !$0.historical }.count
        return "历史余额保留，历史补算待确认；新增逐次核对" + (pending > 0 ? "；新增 \(pending) 条待核对" : "")
    }
}

struct TokenFileIdentity: Codable, Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    init?(_ url: URL) {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid(), metadata.st_nlink == 1, metadata.st_mode & 0o022 == 0 else { return nil }
        device = metadata.st_dev
        inode = metadata.st_ino
        size = metadata.st_size
        modifiedSeconds = metadata.st_mtimespec.tv_sec
        modifiedNanos = metadata.st_mtimespec.tv_nsec
        changedSeconds = metadata.st_ctimespec.tv_sec
        changedNanos = metadata.st_ctimespec.tv_nsec
    }
}

// 只保留本轮仍活跃的会话。读取前后文件身份必须稳定，否则下轮重新读尾部。
struct ActiveTokenTailCache<Value> {
    private var entries: [URL: (TokenFileIdentity, Value)] = [:]

    mutating func read(_ url: URL, load: (URL) -> Value?) -> Value? {
        let before = TokenFileIdentity(url)
        if let before, let hit = entries[url], hit.0 == before { return hit.1 }
        entries[url] = nil
        guard let value = load(url) else { return nil }
        if let before, before == TokenFileIdentity(url) { entries[url] = (before, value) }
        return value
    }

    mutating func retain(_ active: Set<URL>) {
        for url in entries.keys where !active.contains(url) { entries[url] = nil }
    }
}

final class CodexTokenEventLedger {
    static let filename = "codex-token-event-ledger-public-v4.json"
    private let file: URL
    private let openingBalance: Int64
    private let now: () -> Date
    private let iso = ISO8601DateFormatter()
    private let basic = ISO8601DateFormatter()
    private struct FileStamp: Equatable {
        let offset: UInt64
        let modified: TimeInterval
        let identity: TokenFileIdentity?
    }

    private(set) var state: CodexTokenEventLedgerState
    private(set) var bytesRead: UInt64 = 0
    private var indexing = false
    private var stateMutated = false
    private var isEvicted = false
    private var cachedFileStamps: [String: FileStamp] = [:]
    private(set) var checkpointReads = 0
    private var loadedCheckpoint: TokenFileIdentity?

    init(file: URL, openingBalance: Int64, now: @escaping () -> Date = Date.init) throws {
        guard openingBalance >= 0 else { throw CodexTokenLedgerError.invalidState }
        self.file = file
        self.openingBalance = openingBalance
        self.now = now
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        state = Self.fresh(balance: openingBalance, now: now())
        if FileManager.default.fileExists(atPath: file.path) { try loadCheckpoint() }
    }

    private static func fresh(balance: Int64, now: Date) -> CodexTokenEventLedgerState {
        CodexTokenEventLedgerState(openingBalance: balance, cutover: now)
    }
    static func load(_ url: URL) throws -> CodexTokenEventLedgerState {
        let s = try JSONDecoder().decode(CodexTokenEventLedgerState.self, from: PublicSourceSafety.readRegular(url))
        var scopedTotal: Int64 = 0
        for days in s.scopedDailyTokens?.values ?? Dictionary<String,[String:Int64]>().values {
            for value in days.values {
                let sum = scopedTotal.addingReportingOverflow(value)
                guard value >= 0, !sum.overflow else { throw CodexTokenLedgerError.invalidState }
                scopedTotal = sum.partialValue
            }
        }
        guard scopedTotal <= s.added, s.version == 3, s.openingBalance >= 0, s.added >= 0,
              !s.openingBalance.addingReportingOverflow(s.added).overflow,
              s.scopedDailyTokens?.values.allSatisfy({ $0.values.allSatisfy { $0 >= 0 } }) ?? true,
              s.files.values.allSatisfy({ c in c.previous.map { $0.values.count == 5 && $0.values[4] != nil && $0.values.compactMap { $0 }.allSatisfy { $0 >= 0 } } ?? true })
        else { throw CodexTokenLedgerError.invalidState }
        return s
    }
    // Reuse a validated checkpoint only while the file identity is unchanged.
    // Refresh calls this under the existing writer lock.
    private func loadCheckpoint(force: Bool = false) throws {
        let before = TokenFileIdentity(file)
        if !force, !isEvicted, let before, before == loadedCheckpoint { return }
        let loaded = try autoreleasepool { try Self.load(file) }
        state = loaded
        isEvicted = false
        snapshotFileStamps()
        checkpointReads += 1
        loadedCheckpoint = (before != nil && before == TokenFileIdentity(file)) ? before : nil
    }

    private func snapshotFileStamps() {
        var stamps: [String: FileStamp] = [:]
        stamps.reserveCapacity(state.files.count)
        for (path, cursor) in state.files {
            stamps[path] = FileStamp(offset: cursor.offset, modified: cursor.modified,identity:cursor.fileIdentity)
        }
        cachedFileStamps = stamps
    }

    /// 释放已持久化账本的巨型去重集合（seen / ownersBySignature 等），仅保留轻量游标索引与汇总。
    /// 下次 refresh 若无任何会话文件变动，直接命中轻量游标索引，不重新解码 50MB+ 账本。
    func releaseHeavyMemory() {
        guard !isEvicted, loadedCheckpoint != nil, FileManager.default.fileExists(atPath: file.path) else { return }
        snapshotFileStamps()
        state.seen.removeAll(keepingCapacity: false)
        state.ownersBySignature.removeAll(keepingCapacity: false)
        state.files.removeAll(keepingCapacity: false)
        state.parents.removeAll(keepingCapacity: false)
        state.knownOwners.removeAll(keepingCapacity: false)
        state.historicalByFile.removeAll(keepingCapacity: false)
        isEvicted = true
    }

    private func filesUnchangedAgainstStamps(_ files: [URL], scoped:Bool = false) -> Bool {
        for url in files {
            guard let stamp = cachedFileStamps[PublicSourceSafety.fileKey(url.path)], stamp.offset > 0 else { return false }
            if scoped {
                guard let identity=stamp.identity, TokenFileIdentity(url)==identity else { return false }
                continue
            }
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let fileSize = values.fileSize, UInt64(fileSize) == stamp.offset,
                  let modified = values.contentModificationDate?.timeIntervalSince1970,
                  modified == stamp.modified else {
                return false
            }
        }
        return true
    }

    private func persist() throws {
        loadedCheckpoint = nil
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try autoreleasepool {
            let data = try JSONEncoder().encode(state)
            try PublicSourceSafety.writeRegular(data,to:file)
        }
        // 仍在写锁内，原子替换和权限更新之后才记录最终文件身份。
        loadedCheckpoint = TokenFileIdentity(file)
    }
    private static func hash(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: SHA256.hash(data: data).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }
    private func key(_ parts: [String]) -> String { Self.hash(Data(parts.joined(separator: "\u{0}").utf8)) }
    private func signature(_ total: CodexTokenVector?, _ last: CodexTokenVector?) -> String {
        let numbers = [total, last].map { vector in vector?.values.map { $0.map(String.init) ?? "?" }.joined(separator: ",") ?? "nil" }
        return key(numbers)
    }
    private func add(_ value: Int64, to old: Int64) throws -> Int64 {
        let (result, overflow) = old.addingReportingOverflow(value)
        guard !overflow, value >= 0 else { throw CodexTokenLedgerError.overflow }
        return result
    }
    private func related(_ a: String, _ b: String) -> Bool {
        func family(_ value: String) -> Set<String> {
            var found: Set<String> = [value], cursor = value
            while let parent = state.parents[cursor], found.count < 128, !found.contains(parent) {
                found.insert(parent); cursor = parent
            }
            return found
        }
        return !family(a).isDisjoint(with: family(b))
    }
    private func review(_ reason: String, file: URL, cursor: CodexTokenEventLedgerState.Cursor,
                        tokens: Int64 = 0, timestamp: Date? = nil, eventKey: String? = nil) {
        let id = eventKey ?? key([file.path, String(cursor.offset), reason])
        let entry = CodexTokenEventLedgerState.Review(
            file: PublicSourceSafety.fileKey(file.path), reason: reason, tokens: tokens,
            timestamp: timestamp, historical: timestamp.map { $0 <= state.cutover } ?? true
        )
        if state.reviews[id] != entry {
            state.reviews[id] = entry
            stateMutated = true
        }
    }

    /// No terminal waiting, network, account credentials, or raw conversation storage.
    /// The lock spans reload -> read new events -> atomic checkpoint to avoid two-writer double counts.
    func refresh(roots: [URL], persistChanges: Bool = true,
                 legacySnapshot: Data? = nil, legacyBackupURL: URL? = nil,
                 allowed: () -> Bool = { true }, allowsFile: (URL) -> Bool = { _ in true },
                 allowsEvent: (Date?) -> Bool = { _ in true },
                 scopeKey: String? = nil) throws -> CodexTokenEventLedgerState {
        guard allowed() else { throw CodexTokenLedgerError.invalidScope }
        let started = ProcessInfo.processInfo.systemUptime
        guard roots.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { throw CodexTokenLedgerError.invalidScope }
        let backupState: CodexTokenEventLedgerState? = persistChanges ? nil : state
        var descriptor: Int32 = -1
        if persistChanges {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            descriptor = open(file.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            var lockStat=stat()
            guard descriptor >= 0, fstat(descriptor,&lockStat)==0, lockStat.st_mode & S_IFMT == S_IFREG,
                  lockStat.st_uid==getuid(), lockStat.st_nlink==1, lockStat.st_mode & 0o077 == 0 else {
                if descriptor >= 0 { close(descriptor) }; throw CodexTokenLedgerError.locked
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); throw CodexTokenLedgerError.locked }
        }
        defer { if descriptor >= 0 { flock(descriptor, LOCK_UN); close(descriptor) } }
        stateMutated = false
        do {
            bytesRead = 0
            var files: [URL] = []
            for root in roots {
                guard allowed() else { throw CodexTokenLedgerError.invalidScope }
                var enumerationError = false
                guard root.path == root.resolvingSymlinksInPath().path, let enumerator = FileManager.default.enumerator(at: root,
                    includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles],
                    errorHandler: { _, _ in enumerationError = true; return true }) else { throw CodexTokenLedgerError.invalidScope }
                for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                    guard allowed() else { throw CodexTokenLedgerError.invalidScope }
                    if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                       allowsFile(url) { files.append(url) }
                }
                guard !enumerationError else { throw CodexTokenLedgerError.invalidScope }
            }
            files = Array(Set(files)).sorted { $0.path < $1.path }

            // 轻量快速路径：已释放内存且账本文件与全部会话文件均无变化时，直接返回，零解码、零分配。
            if persistChanges, isEvicted,
               let currentID = TokenFileIdentity(file), currentID == loadedCheckpoint,
               filesUnchangedAgainstStamps(files,scoped:scopeKey != nil) {
                state.lastRefreshAt = now()
                state.lastScanBytes = 0
                state.lastScanSeconds = ProcessInfo.processInfo.systemUptime - started
                return state
            }

            if persistChanges {
                if FileManager.default.fileExists(atPath: file.path) { try loadCheckpoint() }
                else {
                    // The legacy snapshot is a one-time migration prerequisite. Once a
                    // v3 checkpoint exists, later v2 changes must not block v3 refreshes.
                    if let snapshot = legacySnapshot, let backup = legacyBackupURL {
                        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(),
                            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        if !FileManager.default.fileExists(atPath: backup.path) {
                            try snapshot.write(to: backup, options: .withoutOverwriting)
                            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                        }
                        guard try PublicSourceSafety.readRegular(backup) == snapshot else { throw CodexTokenLedgerError.invalidState }
                    }
                    try persist() // Durable cutover before the potentially long first scan.
                }
            } else if isEvicted, FileManager.default.fileExists(atPath: file.path) {
                try loadCheckpoint(force: true)
            }
            if !persistChanges { loadedCheckpoint = nil }

            // All parent edges are indexed before any child is accounted.
            for url in files where state.files[PublicSourceSafety.fileKey(url.path)] == nil {
                guard allowed() else { throw CodexTokenLedgerError.invalidScope }
                let handle = try PublicSourceSafety.openRegular(url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 64 * 1024) ?? Data()
                let line = data.prefix(while: { $0 != 10 })
                if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   object["type"] as? String == "session_meta", let payload = object["payload"] as? [String: Any],
                   let owner = Self.safeID(payload["id"]), let parent = Self.parent(payload) {
                    if state.parents[owner] != parent {
                        state.parents[owner] = parent
                        stateMutated = true
                    }
                }
            }
            // Prime provenance from every changed/new file before billing any one of them.
            // A late-enumerated ancestor must not allow an early child to charge its copied history.
            let cursors = state.files
            indexing = true
            defer { indexing = false }
            for url in files { try autoreleasepool { try scan(url, allowed: allowed, allowsEvent: allowsEvent, scopeKey:scopeKey) } }
            state.files = cursors
            indexing = false
            for url in files { try autoreleasepool { try scan(url, allowed: allowed, allowsEvent: allowsEvent, scopeKey:scopeKey) } }
            guard allowed() else { throw CodexTokenLedgerError.invalidScope }
            guard !state.openingBalance.addingReportingOverflow(state.added).overflow else { throw CodexTokenLedgerError.overflow }
            state.lastRefreshAt = now()
            state.lastScanBytes = bytesRead
            state.lastScanSeconds = ProcessInfo.processInfo.systemUptime - started
            // 新事件、游标或核对记录有变化时立即原子保存；空扫描只更新内存诊断信息。
            if persistChanges && stateMutated {
                try persist()
                snapshotFileStamps()
            }
            return state
        } catch {
            if let backupState {
                state = backupState
            } else if stateMutated {
                loadedCheckpoint = nil
                if FileManager.default.fileExists(atPath: file.path),
                   let restored = try? autoreleasepool(invoking: { try Self.load(file) }) {
                    state = restored
                    isEvicted = false
                    snapshotFileStamps()
                    loadedCheckpoint = TokenFileIdentity(file)
                }
            }
            throw error
        }
    }

    private static func safeID(_ value: Any?) -> String? {
        guard let text=value as? String, !text.isEmpty, text.utf8.count <= 128 else { return nil }
        return PublicSourceSafety.fileKey(text)
    }
    private static func parent(_ payload: [String: Any]) -> String? {
        if let direct = safeID(payload["forked_from_id"]) { return direct }
        let source = payload["source"] as? [String: Any]
        let subagent = source?["subagent"] as? [String: Any]
        let spawn = subagent?["thread_spawn"] as? [String: Any]
        return safeID(spawn?["parent_thread_id"])
    }
    private func anchor(_ handle: FileHandle, start: UInt64, count: Int) throws -> String {
        try handle.seek(toOffset: start)
        return Self.hash(try handle.read(upToCount: count) ?? Data())
    }

    private func scan(_ url: URL, allowed: () -> Bool, allowsEvent: (Date?) -> Bool, scopeKey: String?) throws {
        guard allowed() else { throw CodexTokenLedgerError.invalidScope }
        let handle = try PublicSourceSafety.openRegular(url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        let identity = TokenFileIdentity(url)
        let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970 ?? 0
        var cursor = state.files[PublicSourceSafety.fileKey(url.path)] ?? .init()
        if let prior=cursor.fileIdentity, let identity,
           prior.device != identity.device || prior.inode != identity.inode { cursor = .init() }
        if scopeKey != nil, cursor.offset > 0, cursor.fileIdentity == nil { cursor = .init() }
        if cursor.offset > 0 {
            let valid = try length >= cursor.offset
                && (length != cursor.offset || modified == cursor.modified)
                && (try anchor(handle, start: 0, count: Int(min(4096, cursor.offset)))) == cursor.prefix
                && (try anchor(handle, start: cursor.offset - min(256, cursor.offset), count: Int(min(256, cursor.offset)))) == cursor.tail
            if !valid { cursor = .init() } // Re-scan changed files; global event keys survive deletion/restoration.
        }
        if length == cursor.offset {
            if cursor.fileIdentity != identity {
                cursor.fileIdentity=identity
                if !indexing { stateMutated=true }
                state.files[PublicSourceSafety.fileKey(url.path)]=cursor
            }
            return
        }
        try handle.seek(toOffset: cursor.offset)
        var position = cursor.offset
        var line = Data()
        var oversized = false
        while position < length {
            guard allowed() else { throw CodexTokenLedgerError.invalidScope }
            // FileHandle also returns autoreleased NSData. Keep only this chunk alive,
            // rather than retaining both passes of the entire log corpus.
            let chunk = try autoreleasepool {
                try handle.read(upToCount: Int(min(256 * 1024, length - position))) ?? Data()
            }
            if chunk.isEmpty { break }
            bytesRead += UInt64(chunk.count)
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let end = chunk.withUnsafeBytes { bytes -> Int in
                    guard let base = bytes.baseAddress,
                          let newline = memchr(base.advanced(by: start), 10, chunk.endIndex - start) else { return chunk.endIndex }
                    return base.distance(to: newline)
                }
                if !oversized {
                    if line.count + end - start <= 1024 * 1024 { line.append(chunk[start..<end]) }
                    else { oversized = true }
                }
                let consumed = end - start + (end < chunk.endIndex ? 1 : 0)
                position += UInt64(consumed)
                if end < chunk.endIndex {
                    if oversized {
                        // Large business/image/tool rows are ignored; only usage-like headers are held for review.
                        let prefix = String(decoding: line.prefix(512), as: UTF8.self)
                        if prefix.contains("token_count") { review("oversized_usage", file: url, cursor: cursor) }
                    } else {
                        // JSONSerialization bridges Foundation objects. Drain each row so an
                        // initial multi-GB scan does not retain them for the whole background job.
                        try autoreleasepool { try process(line, file: url, cursor: &cursor, allowsEvent: allowsEvent, scopeKey:scopeKey) }
                    }
                    cursor.offset = position
                    line.removeAll(keepingCapacity: true); oversized = false
                }
                start = end < chunk.endIndex ? end + 1 : end
            }
        }
        // A partial final JSON line is NOT committed. Retry from its start on the next append.
        cursor.modified = modified
        cursor.fileIdentity = identity
        cursor.prefix = try anchor(handle, start: 0, count: Int(min(4096, cursor.offset)))
        cursor.tail = try anchor(handle, start: cursor.offset - min(256, cursor.offset), count: Int(min(256, cursor.offset)))
        if !indexing && state.files[PublicSourceSafety.fileKey(url.path)] != cursor {
            stateMutated = true
        }
        state.files[PublicSourceSafety.fileKey(url.path)] = cursor
    }

    private func process(_ line: Data, file: URL, cursor: inout CodexTokenEventLedgerState.Cursor,
                         allowsEvent: (Date?) -> Bool, scopeKey: String?) throws {
        let header = String(decoding: line.prefix(512), as: UTF8.self)
        guard header.contains("session_meta") || header.contains("turn_context")
            || header.contains("event_msg") || header.contains("inter_agent_communication") else { return }
        guard let item = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = item["type"] as? String, let payload = item["payload"] as? [String: Any] else {
            review("malformed_usage_or_metadata", file: file, cursor: cursor); return
        }
        if type == "session_meta" {
            if cursor.owner == nil {
                cursor.owner = Self.safeID(payload["id"])
                cursor.parent = Self.parent(payload)
                if let owner = cursor.owner {
                    if state.knownOwners.insert(owner).inserted { stateMutated = true }
                    if let parent = cursor.parent, state.parents[owner] != parent {
                        state.parents[owner] = parent
                        stateMutated = true
                    }
                }
                cursor.forkActive = cursor.parent == nil
            } else if let id = Self.safeID(payload["id"]), id != cursor.owner {
                cursor.embeddedMetadata = true
                cursor.forkActive = false
            } // Embedded parent metadata never changes the authoritative first owner.
            return
        }
        if type == "turn_context" {
            return
        }
        if (type == "inter_agent_communication_metadata" || type == "inter_agent_communication"),
           payload["trigger_turn"] as? Bool == true {
            cursor.forkActive = true; cursor.epoch += 1; return
        }
        guard type == "event_msg", let event = payload["type"] as? String else { return }
        if event == "task_started" {
            cursor.epoch += 1
            // Manual forks without embedded parent metadata use the normal task boundary.
            if !cursor.embeddedMetadata { cursor.forkActive = true }
            return
        }
        guard event == "token_count", let info = payload["info"] as? [String: Any] else { return }
        let total = CodexTokenVector.parse(info["total_token_usage"])
        let last = CodexTokenVector.parse(info["last_token_usage"])
        let timestamp = item["timestamp"] as? String
        let date = timestamp.flatMap { iso.date(from: $0) ?? basic.date(from: $0) }
        // In a bounded resumed scope a copied/older or undated monetary
        // event is not a valid baseline, provenance record or settlement.
        guard allowsEvent(date) else { return }
        let owner = cursor.owner ?? PublicSourceSafety.fileKey(file.lastPathComponent)
        let sig = signature(total, last)
        let id = key([owner, timestamp ?? "missing", sig])
        if indexing {
            if state.ownersBySignature[sig, default: []].insert(owner).inserted { stateMutated = true }
            return
        }
        let old = cursor.previous
        let boundary = cursor.epoch != cursor.previousEpoch
        defer { if let total { cursor.previous = total; cursor.previousEpoch = cursor.epoch } }
        guard !state.seen.contains(id) else { return }
        state.seen.insert(id)
        stateMutated = true
        let priorOwners = state.ownersBySignature[sig] ?? []
        state.ownersBySignature[sig, default: []].insert(owner)
        let historical = date.map { $0 <= state.cutover } ?? true

        func hold(_ reason: String) {
            review(reason, file: file, cursor: cursor, tokens: last?.total ?? 0, timestamp: date, eventKey: id)
        }
        guard cursor.owner != nil, date != nil else { hold("missing_identity_or_timestamp"); return }
        var ancestry: Set<String> = [owner], ancestor = owner
        while let parent = state.parents[ancestor] {
            guard !ancestry.contains(parent), ancestry.count < 128 else { hold("invalid_fork_graph"); return }
            guard state.knownOwners.contains(parent) else { hold("missing_fork_parent"); return }
            ancestry.insert(parent); ancestor = parent
        }
        guard cursor.forkActive else { hold("fork_prefix_or_missing_trigger"); return }
        guard let total, let last else { hold("missing_valid_usage_pair"); return }
        if priorOwners.contains(where: { $0 != owner && related($0, owner) }) { hold("related_history_snapshot"); return }
        let restart = boundary && total == last
        if let old, total == old, !restart { return } // Same epoch: repeated quota notification.
        let normal = old.map { total.isIncrement(from: $0, equalTo: last) } ?? (total == last)
        guard normal || restart else { hold("counter_or_last_delta_ambiguous"); return }
        if historical {
            state.historicalByFile[PublicSourceSafety.fileKey(file.lastPathComponent)] = try add(last.total, to: state.historicalByFile[PublicSourceSafety.fileKey(file.lastPathComponent)] ?? 0)
        } else {
            state.added = try add(last.total, to: state.added)
            state.acceptedEvents += 1
            if let scopeKey, let date {
                let parts = Calendar.current.dateComponents([.year,.month,.day],from:date)
                let day = String(format:"%04d-%02d-%02d",parts.year ?? 0,parts.month ?? 0,parts.day ?? 0)
                if state.scopedDailyTokens == nil { state.scopedDailyTokens = [:] }
                var days = state.scopedDailyTokens?[scopeKey] ?? [:]
                days[day] = try add(last.total,to:days[day] ?? 0)
                state.scopedDailyTokens?[scopeKey] = days
            }
        }
    }
}
