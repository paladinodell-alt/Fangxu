import AppKit
import Foundation
import CoreFoundation

let args = CommandLine.arguments

/// Host bridge between the native app and the embedded IslandKit module.
public final class HostBridge {
  private let app = App()

  public init() {}

  public static func handleCommand() {
    signal(SIGPIPE, SIG_IGN)
    if args.contains("--run-filter") { exit(64) }
    if args.contains("--event") { exit(cli(args.last ?? "")) }
  }

  public func start(
    _ note: Notification,
    previewOnly: Bool = false,
    refresh: @escaping () -> Void,
    device: @escaping (DockCommand) -> Void,
    notes: @escaping (NotesCommand) -> Void
  ) {
    let legacyNotchHeight = app.selectedScreen?.safeAreaInsets.top ?? 0
    if !previewOnly {
      ExpandedPanelSize.migrate(prefs, legacyNotchHeight: legacyNotchHeight)
      retireLegacySidebarPreferences(in: prefs)
    }
    prefs.register(defaults: defaults)
    Usage.shared.onHostRefresh = refresh
    IslandDeck.shared.device = device
    IslandDeck.shared.notes = notes
    app.s.sessionNotificationsEnabled = !previewOnly
    app.previewOnly = previewOnly
    app.applicationDidFinishLaunching(note)
  }

  /// Normal app termination waits for the editor's real write acknowledgement.
  public func prepareNotesForTermination() -> Bool {
    IslandDeck.shared.flushNoteEditor()
    return !IslandDeck.shared.hasUnsavedNoteDraft
  }

  public var notesTerminationError: String? {
    IslandDeck.shared.noteActionError
  }

  public func stop(_ note: Notification) {
    app.applicationWillTerminate(note)
    Usage.shared.onHostRefresh = nil
    IslandDeck.shared.device = { _ in }
    IslandDeck.shared.notes = { _ in }
  }

  public func menu() -> NSMenu {
    let m = NSMenu()
    app.menuNeedsUpdate(m)
    return m
  }

  public func togglePanel() {
    app.togglePanel()
  }

  public func showPanel() {
    app.show()
    app.panel.makeKey()
  }

  public func showSettings() {
    app.showSettings()
  }

  public var needsLiveRefresh: Bool {
    !app.locked && (app.s.expanded || app.settings?.isVisible == true || app.s.items.contains { $0.phase == .busy || $0.phase.waiting })
  }

  /// Actual expanded quota page only; a running snapshot publisher is not
  /// visibility, and the collapsed strip/settings must not accelerate polling.
  public var isAntigravityQuotaPageVisible: Bool {
    !app.previewOnly && !app.locked && app.s.expanded && app.panel.isVisible &&
      prefs.integer(forKey: UnifiedIslandModule.preferenceKey) == UnifiedIslandModule.usage.rawValue &&
      prefs.string(forKey: "island.usageProvider") == UsageProviderID.antigravity.rawValue &&
      UsageProviderID.available.contains(.antigravity)
  }

  /// Notes coordinator supplies only its verified due-event summary, never the
  /// private body. The same independent queue protects approvals and drafts.
  @discardableResult
  public func presentNoteReminder(title: String, detail: String) -> Bool {
    guard !app.previewOnly, !app.locked, !app.s.mutedScene, flag("notes.dailyReminder.enabled") else { return false }
    let now = Date()
    let title = String(title.prefix(80))
    let detail = String(detail.prefix(120))
    CeremonyCoordinator.shared.enqueue(.init(kind: "noteReminder", title: title, detail: detail,
      provider: "便签", playSound: flag("audio"), enqueuedAt: now,
      sourceKey: "note:daily", validUntil: now.addingTimeInterval(60)))
    return true
  }

  @MainActor public func publishQuotaRepair(_ report: QuotaRepairReport) {
    Usage.shared.quotaRepairReport = report
  }

  public func consume(_ snapshot: HostSnapshot) {
    app.s.consumeHostSnapshot(snapshot.storeDigest, alert: !app.previewOnly)
    IslandDeck.shared.ingest(snapshot.rawPayload, alert: !app.previewOnly)
  }

  public func consume(_ data: [String: Any]) {
    app.s.consumeHostSnapshot(data, alert: !app.previewOnly)
    IslandDeck.shared.ingest(data, alert: !app.previewOnly)
  }

  public func loadPreviewSessions() {
    let now = Date()
    var approval = Item(
      id: "preview-codex-approval",
      agent: "Codex",
      title: "审查宿主构建脚本与隔离配置",
      phase: .approve,
      date: now,
      cwd: "/Workspace/Project",
      tool: "Bash",
      model: "gpt-5.4",
      detail: "{\"command\":\"./build.command\"}",
      tokens: 18420
    )
    approval.origin = "CLI"
    approval.branch = "preview/island-host"

    var busy = Item(
      id: "preview-ag-busy",
      agent: "Antigravity",
      title: "合并刘海板块与原生数据推送",
      phase: .busy,
      date: now.addingTimeInterval(-12),
      cwd: "/Workspace/Project",
      tool: "edit_file",
      model: "Gemini"
    )
    busy.activity = "正在同步便签与系统快照"
    busy.tasks = ["✓ 隔离预览版路径", "◉ 接入 IslandDeck 契约", "○ 验证构建产物"]

    var done = Item(
      id: "preview-dsh-done",
      agent: "DSH",
      title: "云端任务摘要整理",
      phase: .done,
      date: now.addingTimeInterval(-95),
      cwd: "/Workspace/Project",
      model: "deepseek-chat"
    )
    done.route = .cloud

    app.s.events = [approval.sessionKey: approval]
    app.s.disk = [busy, done]
    app.s.merge()
  }

  public static func runSelfTest(snapshot: [String: Any]) -> (passed: Bool, lines: [String]) {
    prefs.register(defaults: defaults)
    var lines = [String]()
    var ok = true

    func check(_ name: String, _ condition: Bool, _ detail: String) {
      if !condition { ok = false }
      lines.append("\(condition ? "PASS" : "FAIL")\t\(name)\t\(detail)")
    }

    let store = Store()
    store.sessionNotificationsEnabled = false
    store.consumeHostSnapshot(snapshot, now: Date(), alert: false)
    check(
      "Codex 额度同步",
      store.limits["5 小时"] == 72 && store.limits["每周"] == 84 && store.credits == 125.0,
      "5h=\(store.limits["5 小时"] ?? -1), 7d=\(store.limits["每周"] ?? -1), credits=\(store.credits ?? -1)"
    )
    check(
      "Gemini 额度同步",
      Usage.shared.values["Gemini · 5 小时"] == 90 && Usage.shared.values["Gemini · 每周"] == 80,
      "values=\(Usage.shared.values)"
    )
    check("DeepSeek 云端用量", store.cloudUsage.today == 42_000, "cloud=\(store.cloudUsage.today ?? -1)")

    let deck = IslandDeck.shared
    deck.ingest(snapshot, alert: false)
    check("Deck 原始快照摄入", true, "keys=\(snapshot.keys.count)")

    var gotNotes: NotesCommand?
    deck.notes = { gotNotes = $0 }
    let sampleNotes = NotesCommand(request: "selftest-req", operation: .add, title: "自检便签")
    deck.notes(sampleNotes)
    check("便签回调", gotNotes == sampleNotes, "synthetic")
    let originalQA = prefs.volatileDomain(forName:UserDefaults.argumentDomain)
    prefs.setVolatileDomain(originalQA.merging([AgentCollectionPolicy.selectionKey:["Codex"],"off.Codex":false],uniquingKeysWith:{_,new in new}),forName:UserDefaults.argumentDomain)
    defer { prefs.setVolatileDomain(originalQA,forName:UserDefaults.argumentDomain) }
    let approval = Item(id:"selftest-approval",agent:"Codex",title:"合成被动审批",phase:.approve,date:Date())
    store.events[approval.sessionKey]=approval; store.merge()
    check("被动审批只呈现收起态", !store.expanded && store.items.contains { $0.id==approval.id && $0.phase == .approve },
      "no request or auto opening")
    let routeSuite="fangxu.selftest.opening."+UUID().uuidString
    let routePrefs=UserDefaults(suiteName:routeSuite)!
    defer { routePrefs.removePersistentDomain(forName:routeSuite) }
    routePrefs.set(UnifiedIslandModule.notes.rawValue,forKey:UnifiedIslandModule.openingPreferenceKey)
    store.prepareExpandedRoute(openingPreferences:routePrefs)
    check("待审批不覆盖默认便签页", routePrefs.integer(forKey:UnifiedIslandModule.preferenceKey)==UnifiedIslandModule.notes.rawValue,
      "default dashboard unchanged")
    check("旧会话通知不再路由", IslandNotificationRouter.resolve(identifier:approval.id) == .ignoreSession,
      "no session route")

    deck.device = { _ in }
    deck.notes = { _ in }
    check("公开模型白名单拒绝任意名称", PublicModelIdentity.normalize("gpt-private-example") == nil &&
      PublicModelIdentity.normalize("gemini-3-pro") == "gemini-3-pro", "unknown models are never echoed")
    return (ok, lines)
  }
}

extension Store {
  func consumeHostSnapshot(_ digest: HostStoreDigest, now: Date = Date(), alert: Bool = true) {
    func extractWindows(
      stale: Bool,
      windows: [HostQuotaWindow],
      prefix: String = ""
    ) -> ([String: Double], [String: Date]) {
      var rates = [String: Double](), dates = [String: Date]()
      guard !stale else { return (rates, dates) }
      for row in windows {
        let title = row.kind == .weekly ? "每周" : "5 小时"
        guard (0...100).contains(row.remainingPercent) else { continue }
        if let reset = row.resetsAt {
          guard reset > now else { continue }
          dates[prefix + title] = reset
        }
        rates[prefix + title] = row.remainingPercent
      }
      return (rates, dates)
    }
    let (rates, dates) = extractWindows(stale: digest.codexStale, windows: digest.codexWindows)
    let (agWindows, agDates) = extractWindows(stale: digest.geminiStale, windows: digest.geminiWindows)
    // A typed grouped snapshot (including an empty one) is authoritative.
    // A legacy ungrouped snapshot is explicitly Gemini-only.
    let grouped = digest.antigravityReminderWindows.map {
      AntigravityReminderWindow.displayReadings($0, now: now)
    }
    geminiReset = grouped?.resets ?? Dictionary(uniqueKeysWithValues: agDates.map { ("Gemini · " + $0.key, $0.value) })
    let ag = grouped?.remaining ?? Dictionary(uniqueKeysWithValues: agWindows.map { ("Gemini · " + $0.key, $0.value) })
    let balance = digest.codexStale ? nil : digest.codexCreditsBalance
    if cloudUsage.today != digest.deepSeekToday { cloudUsage = HostCloudSnapshot(today: digest.deepSeekToday) }
    if Usage.shared.values != ag { Usage.shared.values = ag }
    let changed = limits != rates || reset != dates || credits != balance
    reset = dates
    credits = balance
    if changed { limits = rates }
    if alert {
      var record: Obj = [:] // Only authenticated host inventory may drive Codex reset reminders.
      if !digest.codexStale, let count = digest.codexResetCount {
        let iso = ISO8601DateFormatter()
        let extra: Obj = [
          "resetCount": count,
          "resets": digest.codexResetCards.map { card -> Obj in
            var item: Obj = ["type": card.type]
            if let exp = card.expiresAt { item["expiresAt"] = iso.string(from: exp) }
            return item
          },
        ]
        if let cards = ResetCardInventory(extra, now: now) {
          record["nexusCardInventory"] = cards
        }
      }
      let agReminders = digest.antigravityReminderWindows.map {
        AntigravityReminderWindow.readings($0, now: now)
      }
      var sourceResets = Dictionary(uniqueKeysWithValues: dates.map { ("Codex " + $0.key, $0.value) })
      if let agReminders {
        sourceResets.merge(agReminders.resets) { _, new in new }
      } else {
        sourceResets.merge(Dictionary(uniqueKeysWithValues: agDates.map {
          ("Antigravity Gemini · " + $0.key, $0.value)
        })) { _, new in new }
      }
      checkQuota(record, now: now, antigravityReminders: agReminders?.remaining,
                 quotaResetDates: sourceResets, codexGeneration: digest.codexCredentialGeneration)
    }
  }

  func consumeHostSnapshot(_ data: Obj, now: Date = Date(), alert: Bool = true) {
    let codex = data["codex"] as? Obj ?? [:], gemini = data["gemini"] as? Obj ?? [:]
    let cloud = data["deepseek"] as? Obj ?? [:]
    func parseWindows(_ source: Obj) -> [HostQuotaWindow] {
      (source["windows"] as? [Obj] ?? []).compactMap { row in
        guard let kindRaw = row["kind"] as? String,
              let kind = HostQuotaWindow.Kind(rawValue: kindRaw),
              let amount = (row["remainingPercent"] as? NSNumber)?.doubleValue else { return nil }
        let reset = (row["resetsAt"] as? String).flatMap(UnifiedUsageFormat.parseBasicISO)
        return HostQuotaWindow(kind: kind, remainingPercent: amount, resetsAt: reset)
      }
    }
    let codexStale = codex["stale"] as? Bool != false
    let extra = codexStale ? nil : codex["extras"] as? Obj
    let balance = (extra?["balance"] as? String).flatMap(Double.init)
    let resetCount = (extra?["resetCount"] as? NSNumber)?.intValue
    let resetCards: [HostResetCard] = (extra?["resets"] as? [Obj] ?? []).compactMap { item in
      guard let type = item["type"] as? String else { return nil }
      let exp = (item["expiresAt"] as? String).flatMap(UnifiedUsageFormat.parseBasicISO)
      return HostResetCard(type: type, expiresAt: exp)
    }
    let rawAG = gemini["windows"] as? [Obj] ?? []
    // Raw grouped callers must supply actual per-window timestamps. Legacy
    // ungrouped callers keep their existing compact/Gemini-only behavior.
    let hasGroupedRows = rawAG.contains { $0["group"] != nil }
    let reminderRows: [AntigravityReminderWindow] = gemini["stale"] as? Bool == false ? rawAG.compactMap { row in
      guard let rawGroup = row["group"] as? String,
            let group = AntigravityReminderWindow.Group(rawValue: rawGroup),
            let rawKind = row["kind"] as? String, let kind = HostQuotaWindow.Kind(rawValue: rawKind),
            let numeric = row["remainingPercent"] as? NSNumber, CFGetTypeID(numeric) != CFBooleanGetTypeID(),
            let readAt = UnifiedUsageFormat.parseISO8601(row["readAt"] as? String) else { return nil }
      let result = AntigravityReminderWindow(group: group, kind: kind,
        remainingPercent: numeric.doubleValue, readAt: readAt,
        resetsAt: UnifiedUsageFormat.parseISO8601(row["resetsAt"] as? String))
      return result.isCurrent(at: now) ? result : nil
    } : []
    let digest = HostStoreDigest(
      codexStale: codexStale,
      codexWindows: parseWindows(codex),
      codexCreditsBalance: balance,
      codexResetCount: resetCount,
      codexResetCards: resetCards,
      geminiStale: gemini["stale"] as? Bool != false,
      geminiWindows: parseWindows(gemini),
      antigravityReminderWindows: hasGroupedRows ? reminderRows : nil,
      deepSeekToday: (cloud["today"] as? NSNumber)?.int64Value
    )
    consumeHostSnapshot(digest, now: now, alert: alert)
  }
}
