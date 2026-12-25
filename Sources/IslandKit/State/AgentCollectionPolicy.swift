import Foundation
import Darwin

/// Collection is distinct from displaying or retaining already recorded history.
public enum AgentCollectionSource: String, CaseIterable, Sendable {
    case codex = "Codex", antigravity = "Antigravity", deepSeek = "DSH"
}

/// An asynchronous operation is associated with the continuous enabled interval
/// in which it began. Old completions from off/on cycles cannot start new work.
public struct AgentCollectionPermit: Equatable, Sendable {
    public let source: AgentCollectionSource
    fileprivate let generation: UInt64
    /// nil only for a migrated, continuously authorized legacy source.
    /// Re-enabled/newly selected sources must not scan old files by default.
    public let earliestNewFile: Date?

    /// Metadata-only conservative test for formats where a secure incremental
    /// byte cursor is not yet available. Recent mtime alone is insufficient.
    public func allowsNewFile(createdAt: Date?, modifiedAt: Date?) -> Bool {
        guard let since = earliestNewFile else { return true }
        guard let createdAt, let modifiedAt else { return false }
        return createdAt > since && modifiedAt >= since
    }

    public func allowsNewFile(_ url: URL) -> Bool {
        let original = url.standardizedFileURL
        let real = original.resolvingSymlinksInPath()
        guard original.path == real.path else { return false }
#if !ISLAND_TEST
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots: [URL]
        switch source {
        case .codex:
            roots = ([home.appendingPathComponent(".codex")] + (UserDefaults.standard.stringArray(forKey:"codex.branchDirectories") ?? []).map{ URL(fileURLWithPath:$0) }).flatMap { [$0.appendingPathComponent("sessions"),$0.appendingPathComponent("archived_sessions")] }
            guard real.pathExtension == "jsonl", real.lastPathComponent.hasPrefix("rollout-") else { return false }
        case .antigravity:
            roots = [home.appendingPathComponent(".gemini/antigravity/brain"),home.appendingPathComponent(".gemini/antigravity-cli/brain")]
            guard real.path.hasSuffix("/.system_generated/logs/transcript.jsonl") else { return false }
        case .deepSeek:
            roots = [home.appendingPathComponent(".dsh/sessions")]
            guard real.lastPathComponent == "session.v4.jsonl" else { return false }
        }
        guard roots.contains(where:{ $0.standardizedFileURL.path == $0.resolvingSymlinksInPath().path && real.path.hasPrefix($0.standardizedFileURL.path+"/") }) else { return false }
        var st = stat()
        guard lstat(real.path,&st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o022 == 0, st.st_nlink == 1 else { return false }
#endif
        guard earliestNewFile != nil else { return true }
        guard let values = try? real.resourceValues(forKeys:[.isRegularFileKey,.creationDateKey,.contentModificationDateKey]),
              values.isRegularFile == true else { return false }
        let now = Date()
        guard let creation = values.creationDate, let modified = values.contentModificationDate,
              creation <= now, modified <= now else { return false }
        return allowsNewFile(createdAt:creation, modifiedAt:modified)
    }

    public func allowsEvent(at date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && date <= Date() && (earliestNewFile.map { date >= $0 } ?? true)
    }
}

public final class AgentCollectionPolicy: @unchecked Sendable {
    public static let shared = AgentCollectionPolicy(initializeSelection:false)
    public static let changed = Notification.Name("Fangxu.AgentCollectionPolicy.changed")
    public static let selectionKey = "agentCollection.explicitSelection.v1"
    public static let boundaryKey = "agentCollection.resumeBoundary.v1"
    private static let legacyWideKey = "agentCollection.legacyContinuous.v1"
    private static let disabledAtKey = "agentCollection.disabledAt.v1"
    private static let policyInitializedKey = "agentCollection.initialized.v1"
    private let clock: () -> Date
    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let lock = NSLock()
    private struct Interval {
        var allowed: Bool
        var generation: UInt64
        var boundary: Date?
    }
    private var intervals: [AgentCollectionSource: Interval] = [:]

    public init(defaults: UserDefaults = .standard, center: NotificationCenter = .default,
                clock: @escaping () -> Date = Date.init, initializeSelection: Bool = true) {
        self.defaults = defaults
        self.center = center
        self.clock = clock
        if initializeSelection { prepareForCollection() }
    }

    /// Call only on a normal app launch before any collector. Looking at
    /// settings from a diagnostic/CLI process must not mutate preferences.
    public func prepareForCollection() {
        lock.lock(); defer { lock.unlock() }
        guard defaults.object(forKey: Self.selectionKey) == nil else { return }
        let selected:[String] = []
        defaults.set(true,forKey:Self.policyInitializedKey)
        defaults.set(selected, forKey: Self.selectionKey)
    }

    private func selectedLocked() -> Set<String> {
        if let selection = defaults.stringArray(forKey: Self.selectionKey) { return Set(selection) }
        return []
    }

    private func boundaryLocked(_ source: AgentCollectionSource) -> Date? {
        let boundaries = defaults.dictionary(forKey: Self.boundaryKey) ?? [:]
        if let valid = boundaries[source.rawValue] as? Date,
           valid.timeIntervalSince1970.isFinite { return valid }
        // Only a known, uninterrupted legacy migration has unbounded scope.
        // Lost/corrupted resume preferences cannot silently permit old logs.
        return .distantFuture
    }
    private func recordBoundaryLocked(_ source: AgentCollectionSource) {
        var boundaries = defaults.dictionary(forKey: Self.boundaryKey) ?? [:]
        let previous = boundaries[source.rawValue] as? Date
        let disabled = (defaults.dictionary(forKey:Self.disabledAtKey) ?? [:])[source.rawValue] as? Date
        boundaries[source.rawValue] = [clock(),previous,disabled].compactMap { $0 }.max() ?? clock()
        defaults.set(boundaries, forKey: Self.boundaryKey)
        var legacy = Set(defaults.stringArray(forKey: Self.legacyWideKey) ?? [])
        legacy.remove(source.rawValue)
        defaults.set(legacy.sorted(),forKey:Self.legacyWideKey)
    }
    private func recordDisabledLocked(_ source: AgentCollectionSource) {
        var values = defaults.dictionary(forKey:Self.disabledAtKey) ?? [:]
        let previous = values[source.rawValue] as? Date
        values[source.rawValue] = max(clock(),previous ?? .distantPast)
        defaults.set(values,forKey:Self.disabledAtKey)
    }
    private func readAllowedLocked(_ source: AgentCollectionSource) -> Bool {
        selectedLocked().contains(source.rawValue) && !defaults.bool(forKey: "off." + source.rawValue)
    }
    private func refreshLocked(_ source: AgentCollectionSource) -> Interval {
        let allowed = readAllowedLocked(source)
        let boundary = allowed ? boundaryLocked(source) : nil
        var interval = intervals[source] ?? .init(allowed: allowed, generation: 0, boundary:boundary)
        if interval.allowed != allowed || interval.boundary != boundary {
            interval.allowed = allowed
            interval.boundary = boundary
            interval.generation &+= 1
        }
        intervals[source] = interval
        return interval
    }

    public func isEnabled(_ source: AgentCollectionSource) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return refreshLocked(source).allowed
    }

    /// Call before scheduling a new source read. Check again on the performing
    /// queue immediately before I/O, and before any follow-up or publication.
    public func permit(_ source: AgentCollectionSource) -> AgentCollectionPermit? {
        lock.lock(); defer { lock.unlock() }
        let value = refreshLocked(source)
        return value.allowed ? .init(source: source, generation: value.generation,
                                     earliestNewFile: value.boundary) : nil
    }

    public func permits(_ permit: AgentCollectionPermit) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // All in-app mutations are serialized by the same policy lock.
        // Avoid rebuilding UserDefaults arrays/dictionaries in every log chunk.
        guard let interval = intervals[permit.source] else { return false }
        return interval.allowed && interval.generation == permit.generation
            && interval.boundary == permit.earliestNewFile
    }

    /// All Settings and onboarding writes must use this service. No history
    /// paths, credentials, API keys, official browser sessions, or other app
    /// preferences are deleted or replaced.
    public func setEnabled(_ enabled: Bool, source: AgentCollectionSource) {
        lock.lock()
        let before = refreshLocked(source).allowed
        var selected = selectedLocked()
        // Persist scope before enabling so a Hook process or interrupted
        // settings write can never briefly recover old unbounded access.
        if enabled {
            if !before { recordBoundaryLocked(source) }
            selected.insert(source.rawValue)
        } else {
            defaults.set(true,forKey:"off." + source.rawValue)
            if before { recordDisabledLocked(source) }
            selected.remove(source.rawValue)
        }
        defaults.set(selected.sorted(), forKey: Self.selectionKey)
        defaults.set(!enabled, forKey: "off." + source.rawValue)
        let after = refreshLocked(source).allowed
        lock.unlock()
        if before != after { center.post(name: Self.changed, object: nil, userInfo: ["source": source.rawValue]) }
    }

    /// Batch choice from onboarding. A skip should NOT call this with defaults;
    /// it preserves whichever explicit selections the user already accepted.
    public func applySelection(_ selected: Set<AgentCollectionSource>) {
        lock.lock()
        let before = Dictionary(uniqueKeysWithValues: AgentCollectionSource.allCases.map { ($0, refreshLocked($0).allowed) })
        for source in AgentCollectionSource.allCases {
            if selected.contains(source) {
                if before[source] != true { recordBoundaryLocked(source) }
            } else {
                defaults.set(true,forKey:"off." + source.rawValue)
                if before[source] == true { recordDisabledLocked(source) }
            }
        }
        defaults.set(selected.map(\.rawValue).sorted(), forKey: Self.selectionKey)
        for source in AgentCollectionSource.allCases where selected.contains(source) {
            defaults.set(false,forKey:"off." + source.rawValue)
        }
        let changed = AgentCollectionSource.allCases.filter { before[$0] != refreshLocked($0).allowed }
        lock.unlock()
        if !changed.isEmpty { center.post(name: Self.changed, object: nil) }
    }
}
