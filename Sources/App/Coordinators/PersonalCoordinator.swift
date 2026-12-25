import AppKit
import Foundation
import IslandKit

/// 负责便签、工时统计、个人财务摘要、店铺利润日报与倒计时管理。
final class PersonalCoordinator {

    let dailyActivityTimeService = DailyActivityTimeService.shared
    private lazy var notesStore = IntegratedNotesStore()
    private var countdownEditor: CountdownEditorPanel?

    var onFlushDock: () -> Void = {}
    var onNoteReminder: () -> Void = {}

    private var notesReadAt = Date.distantPast
    private var notesFeedback: [String: String] = [:]


    private var collectionObserver: NSObjectProtocol?
    private var workTimeline: [[Double]] = []
    private var workTimelineAt = Date.distantPast


    func start() {
        if !ApplicationIdentity.isDiagnosticLaunch {
            dailyActivityTimeService.collectionAccess = { name in
                let policy = AgentCollectionPolicy.shared
                guard let source = AgentCollectionSource(rawValue:name), let permit = policy.permit(source) else { return nil }
                return .init(allowed:{ policy.permits(permit) },
                             allowsFile:{ permit.allowsNewFile($0) },
                             allowsEvent:{ permit.allowsEvent(at:$0) })
            }
            dailyActivityTimeService.start()
            collectionObserver = NotificationCenter.default.addObserver(forName:AgentCollectionPolicy.changed,object:nil,queue:.main) { [weak self] _ in
                self?.dailyActivityTimeService.collectionDidChange()
            }
        }
    }

    func stop() {
        if let collectionObserver { NotificationCenter.default.removeObserver(collectionObserver) }
        collectionObserver = nil
        dailyActivityTimeService.stop()
    }

    func pollSources(isSleeping: Bool, remindersSuspended: Bool) {
        let now = Date()
        if !ApplicationIdentity.isDiagnosticLaunch,
           NoteReminderSchedule.claimDueReminder(now: now, suspended: isSleeping || remindersSuspended) {
            // One fresh due-time read, even when the UI snapshot cache is
            // recent: an external writer may have just completed the last task.
            notesStore.reload()
            notesReadAt = now
            if notesStore.hasPendingReminder(on: now) { onNoteReminder() }
        }
    }

    func remainingCountdownDays(now: Date = Date()) -> Int {
        X100CountdownSettings.remainingDays(now: now)
    }

    func workStatus(now: Date, harnessActivity: [Date]) -> [String: Any] {
        let activity = dailyActivityTimeService.snapshot
        let start = Calendar.current.startOfDay(for: now)
        let elapsed = now.timeIntervalSince(workTimelineAt)
        if elapsed >= 10 || elapsed < 0 || workTimelineAt < start {
            workTimelineAt = now
            workTimeline = dailyActivityTimeService.todayBreakdown.timeline.map { segment in
                let lane: Double
                switch segment.kind { case .manual: lane = 0; case .codex: lane = 1; case .antigravity: lane = 2 }
                let from = min(1, max(0, segment.start.timeIntervalSince(start) / 86_400))
                let to = min(1, max(0, segment.end.timeIntervalSince(start) / 86_400))
                return [lane, from, to]
            }
        }
        func points(_ samples: [Date]) -> [Double] {
            samples.compactMap { timestamp in
                guard timestamp >= start, timestamp <= now else { return nil }
                return min(1, timestamp.timeIntervalSince(start) / 86_400)
            }
        }
        var work = dailyActivityTimeService.dockStatistics(now: now)
        work["today"] = activity.compactText
        work["seconds"] = activity.activeSeconds
        work["active"] = activity.isActive
        let collection = AgentCollectionPolicy.shared
        work["collectionLimited"] = !UserDefaults.standard.bool(forKey:"manualWorkConsent") || AgentCollectionSource.allCases.contains {
            !collection.isEnabled($0) || collection.permit($0)?.earliestNewFile != nil
        }
        work["issue"] = dailyActivityTimeService.storageIssue as Any? ?? NSNull()
        work["timeline"] = workTimeline
        work["harnessPoints"] = points(harnessActivity)
        work["dayFraction"] = min(1, max(0, now.timeIntervalSince(start) / 86_400))
        return work
    }

    private func refreshNotesIfNeeded(now: Date) {
        if now.timeIntervalSince(notesReadAt) >= 3 || now < notesReadAt {
            notesStore.reload()
            notesReadAt = now
        }
    }

    func notesStatus(now: Date) -> [String: Any] {
        refreshNotesIfNeeded(now: now)
        return [
            "items": notesStore.activeNotes.map { noteSnapshot($0) },
            "allItems": notesStore.allNotes.map { noteSnapshot($0) },
            "error": notesStore.loadErrorMessage as Any? ?? NSNull(),
            "feedback": notesFeedback
        ]
    }

    private func noteSnapshot(_ item: IntegratedNoteItem) -> [String: Any] {
        [
            "id": item.id.uuidString, "title": item.title, "body": item.note,
            "status": item.status.rawValue,
            "updatedAt": item.updatedAt.timeIntervalSince1970
        ]
    }

    private enum NotesCommandError: LocalizedError {
        case invalid
        var errorDescription: String? { "便签指令不完整，未写入数据。" }
    }

    func applyNotesCommand(_ command: NotesCommand) {
        applyNotesOperation(request: command.request, operation: command.operation.rawValue,
                            id: command.id, title: command.title, expectedTitle: command.expectedTitle,
                            content: command.content, expectedContent: command.expectedContent)
    }

    private func applyNotesOperation(
        request: String, operation: String, id: UUID?, title: String?, expectedTitle: String?,
        content: NotesCommand.Content? = nil, expectedContent: NotesCommand.Content? = nil
    ) {
        notesFeedback = ["request": request]
        do {
            switch operation {
            case "add":
                guard let title else { throw NotesCommandError.invalid }
                try notesStore.add(title)
            case "rename":
                guard let id, let title, let expectedTitle else { throw NotesCommandError.invalid }
                try notesStore.rename(id, title: title, expectedTitle: expectedTitle)
            case "complete":
                guard let id else { throw NotesCommandError.invalid }
                try notesStore.complete(id)
            case "create":
                guard let id, let content else { throw NotesCommandError.invalid }
                try notesStore.createNote(id: id, title: content.title, body: content.body)
                notesFeedback["id"] = id.uuidString
            case "update":
                guard let id, let content, let expectedContent else { throw NotesCommandError.invalid }
                try notesStore.updateNote(id: id, title: content.title, body: content.body,
                                          expectedTitle: expectedContent.title, expectedBody: expectedContent.body)
                notesFeedback["id"] = id.uuidString
            case "delete":
                guard let id, let expectedContent else { throw NotesCommandError.invalid }
                try notesStore.deleteNote(id: id, expectedTitle: expectedContent.title,
                                          expectedBody: expectedContent.body)
                notesFeedback["id"] = id.uuidString
            default:
                throw NotesCommandError.invalid
            }
        } catch {
            notesFeedback["error"] = error.localizedDescription
        }
        notesStore.reload()
        notesReadAt = Date()
        onFlushDock()
    }

    private func showCountdownEditor(title: String, detail: String, accessory: NSView,
                                     save: @escaping () -> String?) {
        if let editor = countdownEditor {
            editor.show()
            return
        }
        let editor = CountdownEditorPanel(title: title, detail: detail, accessory: accessory, save: save)
        editor.onClose = { [weak self, weak editor] in
            guard let self, let editor, self.countdownEditor === editor else { return }
            self.countdownEditor = nil
        }
        countdownEditor = editor
        editor.show()
    }

    func editCountdownTarget() {
        if let editor = countdownEditor { editor.show(); return }
        let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 260, height: 28))
        picker.datePickerElements = .yearMonthDay
        picker.datePickerStyle = .textFieldAndStepper
        picker.setAccessibilityLabel("倒计时目标日期")
        let calendar = Calendar.autoupdatingCurrent
        let today = calendar.startOfDay(for: Date())
        picker.calendar = calendar
        picker.timeZone = calendar.timeZone
        picker.minDate = today
        picker.dateValue = max(today, X100CountdownSettings.targetDate())
        showCountdownEditor(title: "修改倒计时目标日期",
                            detail: "请选择今天或之后的日期。修改目标日期将从当天重新计算倒计时，不影响历史工时。",
                            accessory: picker) { [weak self] in
            let now = Date()
            let chosen = calendar.startOfDay(for: picker.dateValue)
            guard chosen != calendar.startOfDay(for: X100CountdownSettings.targetDate(now: now)) else { return nil }
            guard X100CountdownSettings.setTargetDay(chosen, now: now) else {
                return "请选择今天或之后的有效日期。原目标未改变。"
            }
            self?.onFlushDock()
            return nil
        }
    }

}
