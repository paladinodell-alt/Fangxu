// MARK: - 功能模块：便签与固定事项存储
// 职责：统一新增、编辑、完成便签和每天固定事项，供三处界面共用。
// 主要入口：IntegratedNotesStore.add / rename / complete / toggleRoutineToday
// 数据与边界：固定事项完成只隐藏当天待办，不删除定义；使用原 ID、期望标题与原子写入防止并发覆盖。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation
import CryptoKit
#if canImport(IslandKit)
import IslandKit
#endif

enum IntegratedNoteStatus: String, Codable {
    case active
    case done
    case snoozed
}

struct IntegratedNoteItem: Codable {
    var id: UUID
    var title: String
    var note: String
    var status: IntegratedNoteStatus
    // Legacy v1 JSON field retained only for lossless schema compatibility; never used by the app.
    var pinned: Bool
    var createdAt: Date
    var updatedAt: Date
    var doneAt: Date?
    var routineID: UUID?
    var scheduledFor: Date?

    enum CodingKeys: String, CodingKey {
        case id, title, note, status, pinned
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case doneAt = "done_at"
        case routineID = "routine_id"
        case scheduledFor = "scheduled_for"
    }
}

struct IntegratedNoteDatabase: Codable {
    var version: Int = 1
    var tasks: [IntegratedNoteItem]

    init(tasks: [IntegratedNoteItem]) {
        self.tasks = tasks
    }

    enum CodingKeys: String, CodingKey { case version, tasks }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        guard version == 1 else { throw IntegratedNotesStoreError.dataUnavailable }
        tasks = try values.decode([IntegratedNoteItem].self, forKey: .tasks)
    }
}

enum IntegratedRoutineFrequency: String, Codable {
    case daily
    case weekdays
}

struct IntegratedRoutineItem: Codable {
    var id: UUID
    var title: String
    var enabled: Bool
    var frequency: IntegratedRoutineFrequency
    var createdAt: Date
    var updatedAt: Date
    var lastGeneratedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, title, enabled, frequency
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastGeneratedAt = "last_generated_at"
    }
}

struct IntegratedRoutineDatabase: Codable {
    var version: Int = 1
    var routines: [IntegratedRoutineItem]

    init(routines: [IntegratedRoutineItem]) {
        self.routines = routines
    }

    enum CodingKeys: String, CodingKey { case version, routines }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        guard version == 1 else { throw IntegratedNotesStoreError.dataUnavailable }
        routines = try values.decode([IntegratedRoutineItem].self, forKey: .routines)
    }
}

private enum IntegratedNotesStoreError: LocalizedError {
    case dataUnavailable
    case emptyTitle
    case itemUnavailable
    case titleChanged
    case invalidContent

    var errorDescription: String? {
        switch self {
        case .dataUnavailable: return "便签数据暂时无法读取，为避免覆盖原数据，本次修改已取消。"
        case .emptyTitle: return "便签内容不能为空。"
        case .itemUnavailable: return "这条事项已完成或不再可用，请刷新后重试。"
        case .titleChanged: return "这条事项已在其他位置修改，已保留当前草稿；请复制内容或重新打开。"
        case .invalidContent: return "请输入内容；标题最多 1000 字，正文最多 100000 字。超长内容不会被截断。"
        }
    }
}

/// 便签数据统一归属于方序；旧目录仅在首次读取时复制迁移。
final class IntegratedNotesStore {
    private(set) var notes: [IntegratedNoteItem] = []
    private(set) var routines: [IntegratedRoutineItem] = []
    private(set) var loadErrorMessage: String?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let storageDirectory: URL?
    // Digests refer only to validated primary files loaded for the current edit.
    private var validatedDigests: [URL: SHA256.Digest] = [:]
    // A synthetic fixture may interleave a second writer before the final check.
    private let beforePersist: (() -> Void)?

    private var fileURL: URL {
        storageDirectory?.appendingPathComponent("tasks.json")
            ?? AppDataDirectory.fileURL(named: "tasks.json")
    }

    private var routinesFileURL: URL {
        storageDirectory?.appendingPathComponent("routines.json")
            ?? AppDataDirectory.fileURL(named: "routines.json")
    }

    private var backupFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("tasks.backup.json")
    }

    private var routinesBackupFileURL: URL {
        routinesFileURL.deletingLastPathComponent().appendingPathComponent("routines.backup.json")
    }

    init(storageDirectory: URL? = nil, beforePersist: (() -> Void)? = nil) {
        self.storageDirectory = storageDirectory
        self.beforePersist = beforePersist
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        reload()
    }

    var activeNotes: [IntegratedNoteItem] {
        notes.filter { $0.status == .active && $0.routineID == nil }
            .sorted {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    var activeRoutines: [IntegratedRoutineItem] {
        routines.filter { $0.enabled }.sorted { $0.createdAt < $1.createdAt }
    }

    var pendingRoutines: [IntegratedRoutineItem] { pendingRoutines(on: Date()) }

    /// A daily review needs at least one explicitly active ordinary record or
    /// an enabled routine due today. No title/body is interpreted as task status.
    func hasPendingReminder(on date: Date) -> Bool {
        guard loadErrorMessage == nil else { return false }
        return notes.contains { $0.status == .active && $0.routineID == nil } || !pendingRoutines(on: date).isEmpty
    }

    // MARK: - 功能注释：pendingRoutines
    // 筛选指定日历日尚未完成的固定事项，供三处界面共用。
    func pendingRoutines(on date: Date) -> [IntegratedRoutineItem] {
        activeRoutines.filter { routine in
            let weekday = Calendar.current.component(.weekday, from: date)
            guard routine.frequency != .weekdays || (2...6).contains(weekday) else { return false }
            return !notes.contains { task in
                task.routineID == routine.id && task.status == .done &&
                    task.scheduledFor.map { Calendar.current.isDate($0, inSameDayAs: date) } == true
            }
        }
    }

    func reload() {
        loadErrorMessage = nil
        validatedDigests.removeAll()
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            notes = loadDatabase(IntegratedNoteDatabase.self, primary: fileURL,
                                 backup: backupFileURL)?.tasks ?? []
            routines = loadDatabase(IntegratedRoutineDatabase.self, primary: routinesFileURL,
                                    backup: routinesBackupFileURL)?.routines ?? []
        } catch {
            notes = []
            routines = []
            loadErrorMessage = error.localizedDescription
            NSLog("便签读取失败: %@", error.localizedDescription)
        }
    }

    /// Existing ordinary records only; routine instances and their definitions stay in their original storage.
    var allNotes: [IntegratedNoteItem] {
        notes.filter { $0.routineID == nil }.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    private func validateEditorContent(title: String, body: String) throws {
        guard title.count <= 1000, body.count <= 100_000,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw IntegratedNotesStoreError.invalidContent
        }
    }

    /// The caller supplies a stable UUID so retrying a lost acknowledgement never duplicates a note.
    func createNote(id: UUID, title: String, body: String) throws {
        try validateEditorContent(title: title, body: body)
        reload()
        try requireWritableData()
        if let existing = notes.first(where: { $0.id == id }) {
            guard existing.routineID == nil, existing.status == .active,
                  existing.title == title, existing.note == body else {
                throw IntegratedNotesStoreError.titleChanged
            }
            return
        }
        let now = Date()
        notes.append(IntegratedNoteItem(id: id, title: title, note: body, status: .active,
                                        pinned: false, createdAt: now, updatedAt: now,
                                        doneAt: nil, routineID: nil, scheduledFor: nil))
        try save()
    }

    /// Compare original fields instead of timestamps (ISO dates may have only second precision).
    /// Idempotently acknowledge a replay of the exact values; never overwrite another edit.
    func updateNote(id: UUID, title: String, body: String,
                    expectedTitle: String, expectedBody: String) throws {
        try validateEditorContent(title: title, body: body)
        reload()
        try requireWritableData()
        guard let index = notes.firstIndex(where: { $0.id == id && $0.status == .active && $0.routineID == nil }) else {
            throw IntegratedNotesStoreError.itemUnavailable
        }
        let previous = notes[index]
        if previous.title == title && previous.note == body { return }
        guard previous.title == expectedTitle && previous.note == expectedBody else {
            throw IntegratedNotesStoreError.titleChanged
        }
        notes[index].title = title
        notes[index].note = body
        notes[index].updatedAt = Date()
        try save()
    }

    /// Scoped physical deletion accepts all ordinary notes, never routine history.
    func deleteNote(id: UUID, expectedTitle: String, expectedBody: String) throws {
        reload()
        try requireWritableData()
        guard let index = notes.firstIndex(where: { $0.id == id && $0.routineID == nil }) else {
            throw IntegratedNotesStoreError.itemUnavailable
        }
        let previous = notes[index]
        guard previous.title == expectedTitle && previous.note == expectedBody else {
            throw IntegratedNotesStoreError.titleChanged
        }
        notes.remove(at: index)
        try save()
    }

    // MARK: - 功能注释：add
    // 新增非空便签，写入前合并最新数据并原子保存。
    func add(_ rawTitle: String) throws {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        reload()
        try requireWritableData()
        let now = Date()
        notes.append(IntegratedNoteItem(id: UUID(), title: title, note: "", status: .active,
                                        pinned: false, createdAt: now, updatedAt: now,
                                        doneAt: nil, routineID: nil, scheduledFor: nil))
        try save()
    }

    // MARK: - 功能注释：complete
    // 将指定便签标记完成，不把完成操作改成物理删除。
    func complete(_ id: UUID) throws {
        reload()
        try requireWritableData()
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[index].status = .done
        notes[index].doneAt = Date()
        notes[index].updatedAt = Date()
        try save()
    }

    // MARK: - 功能注释：rename
    // 按原 ID 和期望标题校验并发编辑，拒绝空标题或过期覆盖。
    /// 只修改同一事项的正文与更新时间；保存前回读，保留身份和其他字段。
    func rename(_ id: UUID, title rawTitle: String, expectedTitle: String) throws {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw IntegratedNotesStoreError.emptyTitle }
        reload()
        try requireWritableData()
        guard let index = notes.firstIndex(where: { $0.id == id && $0.status == .active && $0.routineID == nil }) else {
            throw IntegratedNotesStoreError.itemUnavailable
        }
        guard notes[index].title == expectedTitle else { throw IntegratedNotesStoreError.titleChanged }
        guard title != notes[index].title else { return }
        notes[index].title = title
        notes[index].updatedAt = Date()
        try save()
    }

    // MARK: - 功能注释：renameRoutine
    // 编辑固定事项定义，保留当天完成记录和其他元数据。
    func renameRoutine(_ id: UUID, title rawTitle: String, expectedTitle: String) throws {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw IntegratedNotesStoreError.emptyTitle }
        reload()
        try requireWritableData()
        guard let index = routines.firstIndex(where: { $0.id == id && $0.enabled }) else {
            throw IntegratedNotesStoreError.itemUnavailable
        }
        guard routines[index].title == expectedTitle else { throw IntegratedNotesStoreError.titleChanged }
        guard title != routines[index].title else { return }
        routines[index].title = title
        routines[index].updatedAt = Date()
        // 历史完成记录保留当时的标题与状态。
        try saveRoutines()
    }

    func addRoutine(_ rawTitle: String) throws {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        reload()
        try requireWritableData()
        let now = Date()
        routines.append(IntegratedRoutineItem(id: UUID(), title: title, enabled: true,
                                              frequency: .daily, createdAt: now,
                                              updatedAt: now, lastGeneratedAt: nil))
        try saveRoutines()
    }

    func isRoutineDoneToday(_ routineID: UUID) -> Bool {
        notes.contains { task in
            task.routineID == routineID && task.status == .done &&
            task.scheduledFor.map(Calendar.current.isDateInToday) == true
        }
    }

    // MARK: - 功能注释：toggleRoutineToday
    // 只切换当前日历日的完成状态；定义保留，次日重新进入待办。
    func toggleRoutineToday(_ routineID: UUID) throws {
        reload()
        try requireWritableData()
        let now = Date()
        if let index = notes.firstIndex(where: { task in
            task.routineID == routineID &&
            task.scheduledFor.map(Calendar.current.isDateInToday) == true
        }) {
            if notes[index].status == .done {
                notes[index].status = .active
                notes[index].doneAt = nil
            } else {
                notes[index].status = .done
                notes[index].doneAt = now
            }
            notes[index].updatedAt = now
        } else if let routine = routines.first(where: { $0.id == routineID }) {
            notes.append(IntegratedNoteItem(
                id: UUID(), title: routine.title, note: "", status: .done,
                pinned: false, createdAt: now, updatedAt: now, doneAt: now,
                routineID: routine.id,
                scheduledFor: Calendar.current.startOfDay(for: now)
            ))
        }
        if let index = routines.firstIndex(where: { $0.id == routineID }) {
            routines[index].updatedAt = now
            routines[index].lastGeneratedAt = now
            try saveRoutines()
        }
        try save()
    }

    private func requireWritableData() throws {
        guard loadErrorMessage == nil else {
            throw IntegratedNotesStoreError.dataUnavailable
        }
    }

    private func save() throws {
        let data = try encoder.encode(IntegratedNoteDatabase(tasks: notes))
        try writeValidated(data, primary: fileURL, backup: backupFileURL)
    }

    private func saveRoutines() throws {
        let data = try encoder.encode(IntegratedRoutineDatabase(routines: routines))
        try writeValidated(data, primary: routinesFileURL, backup: routinesBackupFileURL)
    }

    private func matchingPrimary(_ url: URL) throws -> Data? {
        let current: Data?
        do { current = try PublicSourceSafety.readRegular(url) }
        catch CocoaError.fileReadNoSuchFile { current = nil }
        guard current.map({ SHA256.hash(data: $0) }) == validatedDigests[url] else {
            throw IntegratedNotesStoreError.titleChanged
        }
        return current
    }

    private func writeValidated(_ data: Data, primary: URL, backup: URL) throws {
        beforePersist?()
        // Detect external edits or replacement since reload, including unrelated
        // notes. A freshly decoded backup alone would not detect such a conflict.
        if let current = try matchingPrimary(primary) {
            try PublicSourceSafety.writeRegular(current, to: backup)
        } else if FileManager.default.fileExists(atPath: backup.path) {
            // A backup appearing since reload is not evidence of a new empty store.
            throw IntegratedNotesStoreError.dataUnavailable
        }
        _ = try matchingPrimary(primary)
        try PublicSourceSafety.writeRegular(data, to: primary)
        validatedDigests[primary] = SHA256.hash(data: data)
    }

    /// A backup is for read-only recovery. Missing primary plus existing backup is
    /// different from a new store; neither case may silently replace history.
    private func loadDatabase<T: Decodable>(_ type: T.Type, primary: URL, backup: URL) -> T? {
        do {
            let data: Data
            do { data = try PublicSourceSafety.readRegular(primary) }
            catch CocoaError.fileReadNoSuchFile {
                guard FileManager.default.fileExists(atPath: backup.path) else { return nil }
                throw IntegratedNotesStoreError.dataUnavailable
            }
            let value = try decoder.decode(type, from: data)
            validatedDigests[primary] = SHA256.hash(data: data)
            return value
        } catch {
            let message = "\(primary.lastPathComponent) 读取失败，已暂停修改；原文件及备份保留供恢复。"
            loadErrorMessage = [loadErrorMessage, message].compactMap { $0 }.joined(separator: "\n")
            guard let data = try? PublicSourceSafety.readRegular(backup) else { return nil }
            return try? decoder.decode(type, from: data)
        }
    }

}
