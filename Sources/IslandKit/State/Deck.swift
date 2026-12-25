import Foundation
import SwiftUI

// MARK: - Typed Snapshot Models (Cross-module via [String: Any] only)

struct DeckSnapshot: Equatable {
  var weekEnd: String?
  var codex = DeckCodexSnapshot()
  var work = DeckWorkSnapshot()
  var notes = DeckNotesSnapshot()
  var system = DeckSystemSnapshot()
  var capsule = DeckCapsuleSnapshot()
  var hasData = false
}

// UnifiedUsageState owns all other provider telemetry. Only this compatibility
// value is still read by Store when a reset-card event carries no count.
struct DeckCodexSnapshot: Equatable {
  var resetCount: Int?
}

struct DeckNoteItem: Equatable, Identifiable {
  var id: String
  var title: String
  var body: String = ""
  var status = "active"
  var updatedAt: Date?
  var content: NotesCommand.Content { .init(title: title, body: body) }
  var displayTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "无标题" : title }
  var summary: String {
    body.split(whereSeparator: \.isNewline)
      .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).map(String.init) ?? ""
  }
}

struct DeckNotesSnapshot: Equatable {
  var items: [DeckNoteItem] = []
  var allItems: [DeckNoteItem] = []
  var hasCompleteList = false
  var loaded = false
  var error: String?
  var feedbackRequest: String?
  var feedbackError: String?
  var feedbackID: String?
}

struct DeckNoteDraft: Equatable {
  var id: String
  var content: NotesCommand.Content
  var original: NotesCommand.Content?
  var status = "active"
  var updatedAt: Date?

  var writable: Bool { status == "active" && UUID(uuidString: id) != nil }
  var hasText: Bool {
    // A title already establishes content. Avoid copying every line of a large
    // body on each view update; a blank checklist marker is not content itself.
    if !content.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
    return content.body.split(whereSeparator: \.isNewline).contains { line in
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      return !trimmed.isEmpty && !["- [ ]", "- [x]", "- [X]"].contains(trimmed)
    }
  }
  var dirty: Bool { writable && (original.map { $0 != content } ?? hasText) }
}

struct DeckWorkSegment: Equatable {
  var lane: Int
  var start: Double
  var end: Double
}

struct DeckWorkDay: Equatable, Identifiable {
  var id: String { date }
  var date: String
  var seconds: Double?
  var duration: String?
}

struct DeckWorkSnapshot: Equatable {
  var collectionLimited = false
  var today: String?
  var seconds: Double?
  var active: Bool = false
  var issue: String?
  var weekEnd: String?
  var week: String?
  var month: String?
  var year: String?
  var averageDay: String?
  var averageWeek: String?
  var averageYear: String?
  var comparison: [String] = []
  var recentDays: [DeckWorkDay] = []
  var timeline: [DeckWorkSegment] = []
  var harnessPoints: [Double] = []
  var dayFraction: Double?
}

struct DeckFanSnapshot: Equatable, Identifiable {
  var id: Int { index }
  var index: Int
  var rpm: Int?
  var percent: Int?
  var level: Int?
}

struct DeckSystemSnapshot: Equatable {
  var title: String?
  var summary: String?
  var level: Int?
  var healthReadingFresh: Bool = false
  var hasValues: Bool = false
  var cpuTemp: Double?
  var gpuTemp: Double?
  var peakTemperature: Double?
  var cpuUsage: Double?
  var gpuUsage: Double?
  var cpuPower: Double?
  var gpuPower: Double?
  var systemPower: Double?
  var systemPowerSource: String?
  var previousSystemPowerWatts: Double?
  var previousSystemPowerTime: String?
  var chargingPower: Double?
  var adapterPower: Double?
  var memoryPercent: Double?
  var memoryPressure: String?
  var fans: [DeckFanSnapshot] = []
  var storageUsed: Int64?
  var storageTotal: Int64?
  var diskRead: Int64?
  var diskWritten: Int64?
  var batteryCycles: Int?
  var batteryPercent: Int?
  var externalPowerConnected: Bool?
  var charging: Bool?
}

struct DeckCountdownSnapshot: Equatable {
  var days: Int?
  var elapsed: Int?
  var target: String?
  var cycleDays: Int?
}



struct DeckCapsuleSnapshot: Equatable {
  var countdown = DeckCountdownSnapshot()
}

// MARK: - IslandDeck Shared Observable State

final class IslandDeck: ObservableObject {
  static let shared = IslandDeck()

  @Published private(set) var snapshot = DeckSnapshot()

  // Draft state preserved across snapshot updates
  @Published var newNoteDraft: String = ""
  @Published var editingNoteID: String?
  @Published var editingNoteDraft: String = ""
  @Published var editingNoteOriginal: String = ""
  @Published private(set) var pendingNoteRequest: String?
  @Published private(set) var noteActionError: String?
  @Published private(set) var noteEditor: DeckNoteDraft?
  @Published private(set) var notesListVisible = false
  @Published private(set) var noteFocusRequest = 0
  private enum NoteDestination { case editor(DeckNoteItem), blank(Bool), list }
  private var nextNoteDestination: NoteDestination?
  private var noteDebounce: DispatchWorkItem?
  private var noteReceiptTimeout: DispatchWorkItem?
  private var noteSentContent: NotesCommand.Content?
  private var failedEditorOperation: String?
  private static let lastNoteKey = "island.notes.lastOpenedUUID"
  var noteDeletionPending: Bool { pendingNoteOperation == "editor-delete" || pendingNoteOperation == "list-delete" }
  var hasUnsavedNoteDraft: Bool { noteEditor?.dirty == true || pendingNoteRequest != nil }
  // Host-injected callbacks (default to no-op)
  var device: (DockCommand) -> Void = { _ in }
  var notes: (NotesCommand) -> Void = { _ in }

  private var pendingNoteOperation: String?
  private var pendingNoteTargetID: String?
  private var dismissedFeedbackRequest: String?

  private init() {}

  func ingest(_ data: [String: Any], alert: Bool = true) {
    let apply = { [weak self] in
      if alert { IslandAlertCenter.shared.ingest(data) }
      UnifiedUsageState.shared.ingest(data)
      guard let self else { return }
      let parsed = DeckParser.parse(data)
      if parsed != self.snapshot {
        self.snapshot = parsed
      }
      if let pendingReq = self.pendingNoteRequest,
        parsed.notes.feedbackRequest == pendingReq
      {
        let op = self.pendingNoteOperation
        let targetID = self.pendingNoteTargetID
        self.pendingNoteRequest = nil
        self.pendingNoteOperation = nil
        self.pendingNoteTargetID = nil
        self.noteReceiptTimeout?.cancel()
        self.noteActionError = parsed.notes.feedbackError
        if op == "editor-create" || op == "editor-update" || op == "editor-delete" {
          self.finishEditorSave(operation: op!, targetID: targetID, snapshot: parsed.notes)
        } else if op == "list-delete" {
          self.finishListDelete(targetID: targetID, snapshot: parsed.notes)
        } else if parsed.notes.feedbackError == nil {
          if op == "add" {
            self.newNoteDraft = ""
          } else if op == "rename" {
            self.editingNoteID = nil
            self.editingNoteDraft = ""
            self.editingNoteOriginal = ""
          } else if op == "complete", let targetID, self.editingNoteID == targetID {
            self.editingNoteID = nil
            self.editingNoteDraft = ""
            self.editingNoteOriginal = ""
          }
        }
      } else if self.pendingNoteRequest == nil, self.noteActionError == nil,
                parsed.notes.loaded, parsed.notes.error == nil,
                let draft = self.noteEditor, draft.original != nil {
        if let latest = parsed.notes.allItems.first(where: {
          $0.id.caseInsensitiveCompare(draft.id) == .orderedSame
        }) {
          // Never replace a local draft or editing focus with an external edit.
          if !draft.dirty {
            let refreshed = DeckNoteDraft(id: draft.id, content: latest.content, original: latest.content,
                                          status: latest.status, updatedAt: latest.updatedAt)
            if draft != refreshed { self.noteEditor = refreshed }
          }
        } else if parsed.notes.hasCompleteList {
          self.noteDebounce?.cancel()
          if draft.dirty {
            self.noteActionError = "这条便签已在其他位置删除，当前草稿已保留。请复制需要保留的文字或放弃更改。"
          } else {
            // A successful full snapshot confirms deletion; never display a stale
            // clean editor as saved, nor leave the list when a list is open.
            self.noteEditor = DeckNoteDraft(id: UUID().uuidString, content: .init(title: "", body: ""))
            UserDefaults.standard.removeObject(forKey: Self.lastNoteKey)
          }
        }
      }
    }
    if Thread.isMainThread {
      apply()
    } else {
      DispatchQueue.main.async(execute: apply)
    }
  }

  // MARK: - Quick notes editor: a single draft per selected UUID, outside the view lifecycle.
  func ensureNoteEditor() {
    guard noteEditor == nil, snapshot.notes.loaded else { return }
    let last = UserDefaults.standard.string(forKey: Self.lastNoteKey)
    if let item = snapshot.notes.allItems.first(where: { $0.id == last }) ??
        snapshot.notes.items.first {
      showNoteDestination(.editor(item))
    } else {
      showNoteDestination(.blank(false))
    }
  }

  func openAllNotes() { navigateNotes(.list) }
  func returnToNoteEditor() { guard !noteDeletionPending else { return }; notesListVisible = false; ensureNoteEditor() }
  func newQuickNote() { navigateNotes(.blank(true)) }
  func selectQuickNote(_ item: DeckNoteItem) { navigateNotes(.editor(item)) }

  private func navigateNotes(_ destination: NoteDestination) {
    guard !noteDeletionPending else { return }
    if hasUnsavedNoteDraft {
      nextNoteDestination = destination
      flushNoteEditor()
    } else {
      showNoteDestination(destination)
    }
  }

  private func showNoteDestination(_ destination: NoteDestination) {
    noteDebounce?.cancel()
    nextNoteDestination = nil
    noteActionError = nil
    failedEditorOperation = nil
    dismissedFeedbackRequest = snapshot.notes.feedbackRequest
    switch destination {
    case .list:
      notesListVisible = true
    case .editor(let selected):
      // Resolve the latest value when navigation waited for a save.
      guard let item = snapshot.notes.allItems.first(where: { $0.id == selected.id }) else {
        noteActionError = "这条便签已在其他位置删除，请选择其他便签。"
        return
      }
      noteEditor = DeckNoteDraft(id: item.id, content: item.content, original: item.content,
                                status: item.status, updatedAt: item.updatedAt)
      UserDefaults.standard.set(item.id, forKey: Self.lastNoteKey)
      notesListVisible = false
    case .blank(let focus):
      noteEditor = DeckNoteDraft(id: UUID().uuidString, content: .init(title: "", body: ""))
      notesListVisible = false
      if focus { noteFocusRequest += 1 }
    }
  }

  func changeNoteTitle(_ title: String) { changeNoteContent { $0.title = title } }
  func changeNoteBody(_ body: String) { changeNoteContent { $0.body = body } }
  private func changeNoteContent(_ change: (inout NotesCommand.Content) -> Void) {
    guard !noteDeletionPending, var draft = noteEditor, draft.writable, snapshot.notes.error == nil else { return }
    change(&draft.content)
    noteEditor = draft
    // A failed write is intentionally not retried just because a refresh arrived.
    if noteActionError == nil { scheduleNoteEditorSave() }
  }

  private func scheduleNoteEditorSave() {
    noteDebounce?.cancel()
    guard noteEditor?.dirty == true else { return }
    let job = DispatchWorkItem { [weak self] in self?.flushNoteEditor() }
    noteDebounce = job
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: job)
  }

  func retryNoteSave() {
    let failed = failedEditorOperation
    noteActionError = nil
    failedEditorOperation = nil
    // Deletion retries require a new explicit confirmation; never replay a destructive action.
    if failed != "editor-delete" && failed != "list-delete" { flushNoteEditor() }
  }
  func discardNoteChanges() {
    guard pendingNoteRequest == nil else { return }
    nextNoteDestination = nil
    guard let draft = noteEditor else { return }
    if let latest = snapshot.notes.allItems.first(where: { $0.id == draft.id }) {
      showNoteDestination(.editor(latest))
    } else {
      showNoteDestination(.blank(false))
    }
  }

  /// Called on explicit navigation, editor disappearance and 400ms of quiet typing.
  func flushNoteEditor() {
    noteDebounce?.cancel()
    guard pendingNoteRequest == nil, noteActionError == nil else { return }
    guard let draft = noteEditor, draft.dirty else {
      if let next = nextNoteDestination { showNoteDestination(next) }
      return
    }
    if let error = snapshot.notes.error { noteActionError = error; return }
    if draft.original != nil, snapshot.notes.hasCompleteList,
       !snapshot.notes.allItems.contains(where: { $0.id.caseInsensitiveCompare(draft.id) == .orderedSame }) {
      noteActionError = "这条便签已在其他位置删除，当前草稿已保留。请复制需要保留的文字或放弃更改。"
      return
    }
    guard draft.content.title.count <= 1000, draft.content.body.count <= 100_000,
          draft.hasText, let id = UUID(uuidString: draft.id) else {
      noteActionError = "请输入内容；标题最多 1000 字，正文最多 100000 字。草稿已保留。"
      return
    }
    let operation: NotesCommand.Operation = draft.original == nil ? .create : .update
    let request = UUID().uuidString
    let command = NotesCommand(request: request, operation: operation, id: id,
                               content: draft.content, expectedContent: draft.original)
    beginEditorRequest(command, tag: draft.original == nil ? "editor-create" : "editor-update", content: draft.content)
  }

  func deleteQuickNote(confirmed: DeckNoteDraft) {
    guard pendingNoteRequest == nil, snapshot.notes.error == nil, let draft = noteEditor,
          draft == confirmed, UUID(uuidString: draft.id) != nil else {
      noteActionError = "便签已变化，请重新确认删除。"
      return
    }
    noteDebounce?.cancel()
    guard let original = draft.original else { showNoteDestination(.blank(false)); return }
    guard let id = UUID(uuidString: draft.id) else { return }
    let command = NotesCommand(request: UUID().uuidString, operation: .delete, id: id,
                               expectedContent: original)
    beginEditorRequest(command, tag: "editor-delete", content: nil)
  }

  func deleteListedNote(confirmed item: DeckNoteItem) {
    guard pendingNoteRequest == nil, !hasUnsavedNoteDraft, notesListVisible,
          snapshot.notes.loaded, snapshot.notes.error == nil,
          snapshot.notes.allItems.contains(item), let id = UUID(uuidString: item.id) else {
      noteActionError = "便签或草稿已变化，请刷新后重新确认删除。"
      return
    }
    let command = NotesCommand(request: UUID().uuidString, operation: .delete, id: id,
                               expectedContent: item.content)
    beginEditorRequest(command, tag: "list-delete", content: nil)
  }

  private func finishListDelete(targetID: String?, snapshot: DeckNotesSnapshot) {
    guard noteActionError == nil else { failedEditorOperation = "list-delete"; return }
    guard snapshot.error == nil, let targetID,
          snapshot.feedbackID?.caseInsensitiveCompare(targetID) == .orderedSame,
          !snapshot.allItems.contains(where: { $0.id.caseInsensitiveCompare(targetID) == .orderedSame }) else {
      failedEditorOperation = "list-delete"
      noteActionError = "删除回执与已读数据不一致，请刷新后重新确认。"
      return
    }
    if noteEditor?.id.caseInsensitiveCompare(targetID) == .orderedSame {
      noteDebounce?.cancel()
      noteEditor = DeckNoteDraft(id: UUID().uuidString, content: .init(title: "", body: ""))
      UserDefaults.standard.removeObject(forKey: Self.lastNoteKey)
    }
  }

  func dismissListNoteError() {
    guard notesListVisible, pendingNoteRequest == nil else { return }
    noteActionError = nil
    failedEditorOperation = nil
  }

  private func beginEditorRequest(_ command: NotesCommand, tag: String, content: NotesCommand.Content?) {
    pendingNoteRequest = command.request
    pendingNoteOperation = tag
    pendingNoteTargetID = command.id?.uuidString
    noteSentContent = content
    noteActionError = nil
    failedEditorOperation = nil
    dismissedFeedbackRequest = snapshot.notes.feedbackRequest
    let timeout = DispatchWorkItem { [weak self] in
      guard let self, self.pendingNoteRequest == command.request else { return }
      self.pendingNoteRequest = nil
      self.pendingNoteOperation = nil
      self.pendingNoteTargetID = nil
      self.noteSentContent = nil
      self.failedEditorOperation = tag
      self.noteActionError = "尚未收到保存回执；草稿已保留，请重试或重新打开。"
    }
    noteReceiptTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
    notes(command)
  }

  private func finishEditorSave(operation: String, targetID: String?, snapshot: DeckNotesSnapshot) {
    let sent = noteSentContent
    noteSentContent = nil
    guard noteActionError == nil else { failedEditorOperation = operation; return }
    if let error = snapshot.error {
      failedEditorOperation = operation
      noteActionError = error
      return
    }
    guard let targetID, snapshot.feedbackID?.caseInsensitiveCompare(targetID) == .orderedSame,
          var draft = noteEditor, draft.id.caseInsensitiveCompare(targetID) == .orderedSame else {
      failedEditorOperation = operation
      noteActionError = "写入回执缺少匹配的便签，草稿已保留。"
      return
    }
    if operation == "editor-delete" {
      guard !snapshot.allItems.contains(where: { $0.id.caseInsensitiveCompare(targetID) == .orderedSame }) else {
        failedEditorOperation = operation
        noteActionError = "删除回执与已读数据不一致，原便签仍存在，请重试或重新打开。"
        return
      }
      UserDefaults.standard.removeObject(forKey: Self.lastNoteKey)
      showNoteDestination(.blank(false))
      return
    }
    guard let sent, let persisted = snapshot.allItems.first(where: {
      $0.id.caseInsensitiveCompare(targetID) == .orderedSame
    }), persisted.content == sent else {
      noteActionError = "保存回执与已读数据不一致，草稿已保留。"
      return
    }
    draft.original = sent
    draft.updatedAt = persisted.updatedAt
    // The user may have typed again while this request was in flight.
    noteEditor = draft
    UserDefaults.standard.set(targetID, forKey: Self.lastNoteKey)
    if draft.dirty { scheduleNoteEditorSave() }
    else if let next = nextNoteDestination { showNoteDestination(next) }
  }

  // MARK: - Command Helpers

  func sendDevice(_ code: DockCommand) {
    device(code)
  }

}

// MARK: - Strict Snapshot Parser (Never coerces missing/invalid values to 0)

protocol SnapshotFields {}

extension SnapshotFields {
  static func str(_ dict: [String: Any]?, _ key: String) -> String? {
    guard let value = dict?[key] as? String else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  static func rawStr(_ dict: [String: Any]?, _ key: String) -> String? {
    dict?[key] as? String
  }

  static func bool(_ dict: [String: Any]?, _ key: String) -> Bool? {
    guard let val = dict?[key] else { return nil }
    if let b = val as? Bool { return b }
    if let n = val as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
    return nil
  }

  static func number(_ dict: [String: Any]?, _ key: String, trim: Bool) -> Double? {
    guard let val = dict?[key], !(val is NSNull) else { return nil }
    if let b = val as? NSNumber, CFGetTypeID(b) == CFBooleanGetTypeID() { return nil }
    if let d = val as? Double, d.isFinite { return d }
    if let n = val as? NSNumber {
      let d = n.doubleValue
      return d.isFinite ? d : nil
    }
    if let s = val as? String, let d = Double(trim ? s.trimmingCharacters(in: .whitespacesAndNewlines) : s),
       d.isFinite { return d }
    return nil
  }
}

enum DeckParser: SnapshotFields {
  static func double(_ dict: [String: Any]?, _ key: String) -> Double? {
    number(dict, key, trim: false)
  }

  static func int(_ dict: [String: Any]?, _ key: String) -> Int? {
    guard let d = double(dict, key) else { return nil }
    return Int(exactly: d.rounded())
  }

  static func int64(_ dict: [String: Any]?, _ key: String) -> Int64? {
    guard let val = dict?[key], !(val is NSNull) else { return nil }
    if let b = val as? NSNumber, CFGetTypeID(b) == CFBooleanGetTypeID() { return nil }
    if let i = val as? Int64 { return i }
    if let i = val as? Int { return Int64(i) }
    if let n = val as? NSNumber {
      let d = n.doubleValue
      return Int64(exactly: d.rounded())
    }
    return nil
  }

  static func parse(_ data: [String: Any]) -> DeckSnapshot {
    var snap = DeckSnapshot()
    snap.hasData = !data.isEmpty
    snap.weekEnd = str(data, "weekEnd")
    if let codex = data["codex"] as? [String: Any],
       let extras = codex["extras"] as? [String: Any] {
      snap.codex.resetCount = int(extras, "resetCount")
    }

    if let notes = data["notes"] as? [String: Any] {
      func parseNotes(_ raw: Any?) -> [DeckNoteItem] {
        guard let items = raw as? [[String: Any]] else { return [] }
        return items.compactMap { item in
          guard let id = str(item, "id"), let title = rawStr(item, "title") else { return nil }
          return DeckNoteItem(id: id, title: title, body: rawStr(item, "body") ?? "",
            status: str(item, "status") ?? "active",
            updatedAt: double(item, "updatedAt").map { Date(timeIntervalSince1970: $0) })
        }
      }
      snap.notes.loaded = true
      snap.notes.items = parseNotes(notes["items"])
      snap.notes.allItems = notes["allItems"] == nil ? snap.notes.items : parseNotes(notes["allItems"])
      if let raw = notes["allItems"] as? [[String: Any]] {
        snap.notes.hasCompleteList = raw.count == snap.notes.allItems.count
      }
      snap.notes.error = str(notes, "error")
      if let fb = notes["feedback"] as? [String: Any] {
        snap.notes.feedbackRequest = str(fb, "request")
        snap.notes.feedbackError = str(fb, "error")
        snap.notes.feedbackID = str(fb, "id")
      }
    }


    if let work = data["work"] as? [String: Any] {
      snap.work.today = str(work, "today")
      snap.work.seconds = double(work, "seconds")
      snap.work.active = bool(work, "active") ?? false
      snap.work.issue = str(work, "issue")
      snap.work.weekEnd = str(work, "weekEnd") ?? snap.weekEnd
      snap.work.week = str(work, "week")
      snap.work.month = str(work, "month")
      snap.work.year = str(work, "year")
      snap.work.averageDay = str(work, "averageDay")
      snap.work.averageWeek = str(work, "averageWeek")
      snap.work.averageYear = str(work, "averageYear")
      snap.work.comparison = (work["comparison"] as? [String]) ?? []
      snap.work.dayFraction = double(work, "dayFraction")
      snap.work.collectionLimited = bool(work,"collectionLimited") == true
      if let rows = work["recentDays"] as? [[String: Any]] {
        snap.work.recentDays = rows.compactMap { row in
          guard let date = str(row, "date") else { return nil }
          return DeckWorkDay(
            date: date, seconds: double(row, "seconds"), duration: str(row, "duration"))
        }
      }
      if let tl = work["timeline"] as? [[Any]] {
        snap.work.timeline = tl.compactMap { seg in
          guard seg.count >= 3,
            let lane = (seg[0] as? NSNumber)?.intValue,
            let start = (seg[1] as? NSNumber)?.doubleValue,
            let end = (seg[2] as? NSNumber)?.doubleValue,
            start.isFinite, end.isFinite, end > start
          else { return nil }
          return DeckWorkSegment(lane: lane, start: start, end: end)
        }
      }
      snap.work.harnessPoints =
        (work["harnessPoints"] as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue }
        .filter { $0.isFinite && $0 >= 0 && $0 <= 1 } ?? []
    }

    if let sys = data["system"] as? [String: Any] {
      snap.system.title = str(sys, "title")
      snap.system.summary = str(sys, "summary")
      snap.system.peakTemperature = double(sys, "peakTemperature")
      snap.system.level = parseSystemLevel(sys, "level")
      snap.system.healthReadingFresh = bool(sys, "systemStale") == false && bool(sys, "thermalStale") == false
      snap.system.memoryPressure = str(sys, "memoryPressure")
      snap.system.batteryCycles = int(sys, "batteryCycles")
      snap.system.batteryPercent = int(sys, "batteryPercent").flatMap { (0...100).contains($0) ? $0 : nil }
      snap.system.externalPowerConnected = bool(sys, "externalPowerConnected")
      snap.system.charging = bool(sys, "charging")
      if let vals = sys["values"] as? [String: Any] {
        snap.system.hasValues = true
        snap.system.cpuTemp = double(vals, "cpuTemperature")
        snap.system.gpuTemp = double(vals, "gpuTemperature")
        snap.system.cpuUsage = double(vals, "cpuUsage")
        snap.system.gpuUsage = double(vals, "gpuUsage")
        snap.system.cpuPower = double(vals, "cpuPower")
        snap.system.gpuPower = double(vals, "gpuPower")
        snap.system.systemPower = double(vals, "systemPower")
        snap.system.systemPowerSource = str(sys, "systemPowerSource")
        snap.system.chargingPower = double(vals, "chargingPower")
        snap.system.adapterPower = double(vals, "adapterPower")
        snap.system.memoryPercent = double(vals, "memory")
      }
      if let prev = sys["previousSystemPower"] as? [String: Any] {
        snap.system.previousSystemPowerWatts = double(prev, "watts")
        snap.system.previousSystemPowerTime = str(prev, "time")
      }
      if let fans = sys["fans"] as? [[String: Any]] {
        snap.system.fans = fans.compactMap { fan in
          guard let index = int(fan, "index") else { return nil }
          let rpm = IslandFanScale.validRPM(int(fan, "rpm"))
          let maximum = int(fan, "maximumRPM")
          return DeckFanSnapshot(
            index: index,
            rpm: rpm,
            percent: IslandFanScale.ratio(rpm: rpm, maximumRPM: maximum).map { Int(($0 * 100).rounded()) },
            level: IslandFanScale.level(rpm: rpm, maximumRPM: maximum)
          )
        }
      }
      if let storage = sys["storage"] as? [String: Any] {
        snap.system.storageUsed = int64(storage, "used")
        snap.system.storageTotal = int64(storage, "total")
        snap.system.diskRead = int64(storage, "read")
        snap.system.diskWritten = int64(storage, "written")
      }
    }

    if let cap = data["capsule"] as? [String: Any] {
      if let cd = cap["countdown"] as? [String: Any] {
        snap.capsule.countdown.days = int(cd, "days")
        snap.capsule.countdown.elapsed = int(cd, "elapsed")
        snap.capsule.countdown.target = str(cd, "target")
        snap.capsule.countdown.cycleDays = int(cd, "cycleDays")
      }

    }

    return snap
  }

  private static func parseSystemLevel(_ dict: [String: Any]?, _ key: String) -> Int? {
    if let i = int(dict, key) { return i }
    switch str(dict, key)?.lowercased() {
    case "normal", "good", "ok", "green", "healthy": return 0
    case "warning", "elevated", "warm", "orange": return 1
    case "critical", "high", "danger", "red": return 2
    case "unavailable": return 3
    case "disconnected": return 4
    default: return nil
    }
  }

}

// MARK: - Shared Formatting & Notch Card Styling

enum DeckFormat {
  static func levelColor(_ level: Int?) -> Color {
    switch level {
    case 0: return Color(red: 0.40, green: 0.81, blue: 0.61)
    case 1: return Color(red: 1.00, green: 0.71, blue: 0.38)
    case 2: return Color(red: 1.00, green: 0.47, blue: 0.43)
    default: return .secondary
    }
  }

}

private struct DeckCardMinHeightKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
  /// 用量/工时/经营/系统四个页签共用：卡片至少撑满可视区，保证四页尺寸一致。
  var deckCardMinHeight: CGFloat {
    get { self[DeckCardMinHeightKey.self] }
    set { self[DeckCardMinHeightKey.self] = newValue }
  }
}

struct DeckPillButton: View {
  let title: String
  var symbol: String? = nil
  var active: Bool = false
  var tint: Color = .cyan
  var disabled: Bool = false
  let action: () -> Void
  @State private var over = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)) }
        Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .foregroundStyle(active ? tint : .white.opacity(disabled ? 0.35 : 0.88))
      .background(
        (active ? tint.opacity(0.22) : Color.white.opacity(over && !disabled ? 0.16 : 0.08)),
        in: RoundedRectangle(cornerRadius: 7)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 7)
          .stroke(active ? tint.opacity(0.45) : Color.white.opacity(0.08), lineWidth: 1)
      )
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .onHover { over = $0 }
  }
}
