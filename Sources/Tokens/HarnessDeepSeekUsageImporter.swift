import Foundation
import CoreFoundation
import Darwin
#if canImport(IslandKit)
import IslandKit
#endif

/// Read-only import of Harness v4 settlements. No conversation content is persisted.
/// Schema follows the installed dsh-token-meter usage projection: cache traffic is
/// input, same turn/step replaces its last sample, and retry-started opens a new slot.
final class HarnessDeepSeekUsageImporter {
    static let shared: HarnessDeepSeekUsageImporter = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return HarnessDeepSeekUsageImporter(store: .shared, roots: [home.appendingPathComponent(".dsh/sessions")])
    }()

    struct Sample {
        let id: String
        let taskID: String
        let input: Int64
        let output: Int64
        let date: Date
    }
    struct Projection {
        let samples: [Sample]
        let finishedTasks: [String]
        // A valid future-dated settlement can become eligible without any file change.
        let deferredUntil: Date?
    }
    private let store: DeepSeekTokenUsageStore
    private let roots: [URL]
    private let queue = DispatchQueue(label: "app.usage.harness", qos: .utility)
    private let lock = NSLock()
    private var inFlight = false
    private var lastScan = Date.distantPast
    private var stamps: [String: String] = [:]
    private var deferredTimes: [String: Date] = [:]
    private var lastCollectionScope: Date?

    init(store: DeepSeekTokenUsageStore, roots: [URL]) {
        self.store = store
        self.roots = roots
    }

    func refreshIfNeeded(allowed: @escaping () -> Bool = { true },
                         allowsFile: @escaping (URL) -> Bool = { _ in true },
                         allowsEvent: @escaping (Date) -> Bool = { _ in true }, strictEventScope: Bool = false, scopeStart:Date? = nil) {
        guard allowed() else { return }
        lock.lock()
        let start = !inFlight && Date().timeIntervalSince(lastScan) >= 3
        if start { inFlight = true; lastScan = Date() }
        lock.unlock()
        guard start else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let changed = allowed() ? self.scanNow(allowed: allowed, allowsFile: allowsFile, allowsEvent: allowsEvent, strictEventScope:strictEventScope,scopeStart:scopeStart) : 0
            self.lock.lock(); self.inFlight = false; self.lock.unlock()
            if changed > 0, allowed() {
                DispatchQueue.main.async {
                    guard allowed() else { return }
                    NotificationCenter.default.post(name: .deepSeekTokenUsageDidChange, object: nil)
                }
            }
        }
    }

    /// Called only by the serial background queue or isolated tests.
    @discardableResult
    func scanNow(now: Date = Date(), allowed: () -> Bool = { true },
                 allowsFile: (URL) -> Bool = { _ in true },
                 allowsEvent: (Date) -> Bool = { _ in true }, strictEventScope: Bool = false,scopeStart:Date? = nil) -> Int {
        guard allowed() else { return 0 }
        if lastCollectionScope != scopeStart {
            lastCollectionScope=scopeStart; stamps.removeAll(); deferredTimes.removeAll()
        }
        let previousStamps = stamps
        let previousDeferredTimes = deferredTimes
        func retryScan() {
            stamps = previousStamps
            deferredTimes = previousDeferredTimes
        }
        var samples: [Sample] = []
        var finished: [String] = []
        var seenRoots = Set<String>()
        for rawRoot in roots {
            guard allowed() else { retryScan(); return 0 }
            let root = rawRoot
            guard root.path == root.resolvingSymlinksInPath().path else { continue }
            guard seenRoots.insert(root.path).inserted else { continue }
            guard let files = FileManager.default.enumerator(at: root,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files
                where url.lastPathComponent == "session.v4.jsonl" {
                guard allowed() else { retryScan(); return 0 }
                guard allowsFile(url) else { continue }
                guard let attr = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let size = attr[.size] as? NSNumber,
                      let date = attr[.modificationDate] as? Date else { continue }
                let stamp = "\(size):\(date.timeIntervalSince1970)"
                let due = deferredTimes[url.path].map { $0 <= now } ?? false
                guard stamps[url.path] != stamp || due,
                      let data = try? Self.readLog(url, allowed:allowed),
                      let projection = Self.project(data, now: now, allowed:allowed,
                          allowsEvent:allowsEvent, strictEventScope:strictEventScope) else { continue }
                // Failed/incomplete compressed frames are retried on the next scan.
                // Future-dated settlements retry only when their time arrives.
                stamps[url.path] = stamp
                deferredTimes[url.path] = projection.deferredUntil
                samples += projection.samples.filter { allowsEvent($0.date) }
                finished += projection.finishedTasks
            }
        }
        guard allowed() else { retryScan(); return 0 }
        samples.sort { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date }
        var changed = 0
        for sample in samples {
            guard allowed() else { retryScan(); return changed }
            if store.recordHarnessUsage(inputTokens: sample.input, outputTokens: sample.output,
                requestID: sample.id, taskID: sample.taskID, now: sample.date) { changed += 1 }
        }
        for task in finished {
            guard allowed() else { retryScan(); return changed }
            if store.finishTask(taskID: task) { changed += 1 }
        }
        if store.storageIssue != nil { retryScan() }
        return changed
    }

    static func readLog(_ url: URL, allowed: () -> Bool = { true }) throws -> Data {
        // No external executable or decompression of untrusted streams in the public beta.
        guard url.lastPathComponent == "session.v4.jsonl" else { throw CocoaError(.fileReadUnsupportedScheme) }
        return try PublicSourceSafety.readRegular(url, allowed:allowed)
    }

    static func project(_ log: Data, now: Date = Date(), allowed: () -> Bool = { true },
                        allowsEvent: (Date)->Bool = { _ in true }, strictEventScope:Bool = false) -> Projection? {
        guard allowed() else { return nil }
        let lines = log.split(separator: 10, omittingEmptySubsequences: true)
        guard let first = lines.first,
              let header = try? JSONSerialization.jsonObject(with: Data(first)) as? [String: Any],
              header["type"] as? String == "session",
              (header["version"] as? NSNumber)?.intValue == 4,
              let rawSession = header["id"] as? String, !rawSession.isEmpty, rawSession.utf8.count <= 128 else { return nil }
        let session = PublicSourceSafety.fileKey(rawSession)
        var seeded = header["isSeeded"] as? Bool ?? false
        var config: [String: Any] = [:]
        var slots: [String: Sample] = [:]
        var retries: [String: Int] = [:]
        var finished = Set<String>()
        var deferredUntil: Date?
        for line in lines.dropFirst() {
            guard allowed() else { return nil }
            guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            do {
                guard let n=event["time"] as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite else { continue }
                let date=Date(timeIntervalSince1970:n.doubleValue/1000)
                guard !strictEventScope || allowsEvent(date) else { continue }
                // Future settlement records are deferred below; do not let
                // their untimely control metadata change a current turn.
                if date>now && type != "assistant/message" && type != "assistant/attempt" { continue }
            }
            let data = event["data"] as? [String: Any] ?? [:]
            if type == "session/end-seed" {
                seeded = false
                config = [:] // A fork's copied metadata is not a new request's route.
                continue
            }
            if type == "request/header" {
                // A header without readable configuration must not reuse a prior
                // request's provider. Existing valid headers remain the fallback.
                config = (data["header"] as? [String: Any])?["config"] as? [String: Any] ?? [:]
                continue
            }
            guard !seeded else { continue } // Forked context is not a second bill.
            guard let turn = data["turn"] as? NSNumber, integer(turn) != nil else { continue }
            let task = "harness:\(session):\(turn)"
            if type == "turn/end" { finished.insert(task); continue }
            guard let step = data["step"] as? NSNumber, integer(step) != nil else { continue }
            let slot = "\(turn):\(step)"
            if type == "llm/retry-started" { retries[slot, default: 0] += 1; continue }
            guard type == "assistant/message" || type == "assistant/attempt" else { continue }
            let message = data["message"] as? [String: Any]
            // A present but incomplete/unknown response source is authoritative
            // evidence of an unresolved route, not permission to inherit a known
            // request provider. Only an absent source falls back to the header.
            let source: [String: Any]?
            if let rawSource = message?["source"] {
                source = rawSource as? [String: Any]
            } else {
                source = config
            }
            var usage = type == "assistant/message" ? data["usage"] as? [String: Any] : nil
            if usage == nil, let stream = data["stream"] as? [[String: Any]] {
                for record in stream.reversed() {
                    guard record["type"] as? String == "chunk",
                          let chunk = record["chunk"] as? [String: Any],
                          chunk["type"] as? String == "usage" else { continue }
                    usage = chunk["usage"] as? [String: Any]; break
                }
            }
            guard let u = usage,
                  let input = integer(u["inputTokens"]), let output = integer(u["outputTokens"]),
                  let read = integer(u["cacheReadTokens"] ?? 0),
                  let write = integer(u["cacheWriteTokens"] ?? 0),
                  let time = event["time"] as? NSNumber,
                  CFGetTypeID(time) != CFBooleanGetTypeID(),
                  time.doubleValue.isFinite, time.doubleValue > 0 else { continue }
            let (a, overflow1) = input.addingReportingOverflow(read)
            let (totalInput, overflow2) = a.addingReportingOverflow(write)
            guard !overflow1 && !overflow2, totalInput <= Int64.max - output else { continue }
            let id = "harness:\(session):\(slot):\(retries[slot, default: 0])"
            let date = Date(timeIntervalSince1970: time.doubleValue / 1_000)
            if date > now {
                deferredUntil = min(deferredUntil ?? date, date)
                continue
            }
            let provider = (source?["provider"] as? String ?? "").lowercased()
            // Same exact source contract as the compact Harness route. The model
            // identifier is display metadata, never evidence of billing channel.
            guard provider == "deepseek" else {
                // The latest settlement supersedes a provisional sample on this
                // attempt; do not newly attribute it to either ledger. Never
                // remove a previously persisted historical record.
                slots.removeValue(forKey: id)
                continue
            }
            slots[id] = Sample(id: id, taskID: task, input: totalInput, output: output, date: date)
        }
        return Projection(samples: Array(slots.values), finishedTasks: Array(finished), deferredUntil: deferredUntil)
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue >= 0, number.doubleValue < Double(Int64.max),
              number.doubleValue.rounded(.down) == number.doubleValue else { return nil }
        return number.int64Value
    }
}
