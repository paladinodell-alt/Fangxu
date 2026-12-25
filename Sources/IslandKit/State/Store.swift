import ServiceManagement
import SwiftUI
import UserNotifications

let prefs = UserDefaults.standard
let defaults: [String: Any] = [
  "hover": true, "delay": 0.15, "smart": true, "hideFull": true, "leave": true,
  "audio": true, "volume": 0.3, "startSound": BuiltInChimeIdentity.defaultSelection,
  "doneSound": BuiltInChimeIdentity.defaultSelection, "errorSound": BuiltInChimeIdentity.defaultSelection, "askSound": BuiltInChimeIdentity.defaultSelection,
  "contextSound": BuiltInChimeIdentity.defaultSelection, "idleSound": "关闭",
  "warnSound": BuiltInChimeIdentity.defaultSelection, "refreshedSound": BuiltInChimeIdentity.defaultSelection, "cardSound": BuiltInChimeIdentity.defaultSelection,
  "burstSound": "关闭",
  "language": "简体中文", "match": "前缀匹配", "mode": "跟随焦点",
  "quietLock": true,
  ExpandedPanelSize.Axis.height.key: ExpandedPanelSize.Axis.height.standard,
  ExpandedPanelSize.Axis.width.key: ExpandedPanelSize.Axis.width.standard,
  "showContextWarning": false,
  "glanceVisible.Codex": true, "glanceVisible.Antigravity": true, "glanceVisible.DSH": true,
  "compactUsage": true, "usage.Codex": true, "usage.Antigravity": true, "usage.DSH": true,
  "ratio": "已用量", "provider": "自动（跟随会话）", "currency": "预估美元", "threshold": 80,
  "warn": true, "warn5": true, "warn7": true, "refill": true, "refill5": true, "refill7": true,
  "cardArrival": true, "cardExpiry": true, "early": "7 天", "second": "12 小时", "secondEnabled": true,
  "specialReset": true, "resetCard": true,
  "screen": "主显示器", "style": "纯黑", "refresh": 3,
]
func flag(_ key: String) -> Bool { prefs.bool(forKey: key) }
func num(_ key: String) -> Int { prefs.integer(forKey: key) }
func str(_ key: String) -> String { prefs.string(forKey: key) ?? "" }
func enabled(_ agent: String) -> Bool {
  guard let source = AgentCollectionSource(rawValue: agent) else { return !flag("off." + agent) }
  #if ISLAND_TEST
  // Existing synthetic UI fixtures supply explicit volatile off.* values.
  return !flag("off." + agent)
  #else
  return AgentCollectionPolicy.shared.isEnabled(source)
  #endif
}
func clip(_ text: String) {
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(text, forType: .string)
}
func play(_ name: String) { SoundBank.play(name) }
func icon(_ agent: String) -> Image {
  switch agent.lowercased() {
  case "codex": return Image(systemName:"terminal")
  case "antigravity": return Image(systemName:"sparkle")
  case "dsh": return Image(systemName:"cloud")
  default: return Image(systemName:"circle")
  }
}
extension Item {
  var key: String { sessionKey }
  var sessionKey: String { agent + ":" + id }
  var folder: String {
    if let project { return project }
    return cwd.isEmpty ? "" : URL(fileURLWithPath: cwd).lastPathComponent
  }

}
final class Store: ObservableObject {
  // Synthetic preview/self-test sessions must never emit real user notifications.
  var sessionNotificationsEnabled = true
  var reset = [String: Date]()
  var geminiReset = [String: Date]()
  var credits: Double?
  @Published var cloudUsage = HostCloudSnapshot()
  private(set) var compactLeadKey: String?
  @Published var items = [Item]() {
    didSet {
      compactLeadKey = CompactPresentation.lead(in: items, previous: compactLeadKey, now: Date())?.key
    }
  }
  @Published var all = [Item]()
  @Published var limits = [String: Double]()
  @Published var effectiveExpandedSize: CGSize = CGSize(width: ExpandedPanelSize.standard.width, height: ExpandedPanelSize.standard.height)
  @Published var expandedTopInset: CGFloat?
  @Published var expanded = false
  @Published var pinned = false
  /// Ordinary expansion never routes to a session, even during approval.
  func prepareExpandedRoute(openingPreferences: UserDefaults = prefs) {
    guard !expanded else { return }
    if let module = UnifiedIslandModule.openingModule(in: openingPreferences) {
      openingPreferences.set(module.rawValue, forKey: UnifiedIslandModule.preferenceKey)
    }
  }
  @Published var tab = 0
  @Published var geometry = IslandGeometry.make(
    gap: 0, top: 0, verbose: false, usage: false, count: 0)
  @Published var feedback = ""
  @Published var live = false
  let bridge = Bridge()
  @Published var loading = Set<String>()
  var events = [String: Item](), disk = [Item]()
  var seen = [String: Phase]()
  var initial = true
  var onShow: (() -> Void)?, onHide: (() -> Void)?, onSettings: (() -> Void)?,
    onSettingsTab: ((Int) -> Void)?,
    onUpdate: (() -> Void)?
  var settingsChanged: (() -> Void)?
  var noticeTask: DispatchWorkItem?
  var onGuide: (() -> Void)?
  var screenLocked = false
  var mutedScene: Bool {
    QuietScene.muted(focus:QuietScene.focus,locked:screenLocked,mirror:mirrored,
      quietLock:flag("quietLock"),quietMirror:flag("quietScreen"))
  }
  // 仅在主线程检查；退出后不再合并迟到的扫描结果或派发下一轮。
  private var polling = false
  private var collectionObserver: NSObjectProtocol?
  private var pollingAgents: [String: AgentCollectionPermit] = [:]
  func stopPolling() {
    polling = false
    if let collectionObserver { NotificationCenter.default.removeObserver(collectionObserver) }
    collectionObserver = nil
    pollingAgents.removeAll()
    noticeTask?.cancel()
    noticeTask = nil
  }
  func start() {
    guard !polling else { return }
    polling = true
    bridge.onItem = { [weak self] s in
      guard let self, self.polling else { return }
      guard enabled(s.agent) else { return }
      if let cue = s.cue, ["contextSound", "burstSound"].contains(cue) {
        if self.sessionNotificationsEnabled && !self.mutedScene { play(cue) }
        return
      }
      if s.cue == "compact" && self.sessionNotificationsEnabled && !self.mutedScene { play("contextSound") }
      let observation = s
      let key = observation.sessionKey
      guard self.events[key].map({ observation.date >= $0.date }) ?? true else { return }
      self.events[key] = observation
      self.merge()
    }
    live = bridge.start()
    collectionObserver = NotificationCenter.default.addObserver(forName: AgentCollectionPolicy.changed,
      object: nil, queue: .main) { [weak self] _ in self?.reconcileCollectionLoops() }
    reconcileCollectionLoops()
  }

  /// Only a continuous enabled interval owns a Feed loop. Disabled agents
  /// keep their disk history; removing memory state cannot delete a ledger.
  private func reconcileCollectionLoops() {
    guard polling else { return }
    let policy = AgentCollectionPolicy.shared
    for name in agents {
      guard let source = AgentCollectionSource(rawValue: name) else { continue }
      if let permit = policy.permit(source) {
        if pollingAgents[name] == permit { continue }
        pollingAgents[name] = permit
        loading.insert(name)
        poll(name, feed: Feed(permit: permit, allowed: { policy.permits(permit) }), permit: permit)
      } else {
        pollingAgents[name] = nil
        loading.remove(name)
        disk.removeAll { $0.agent == name }
        events = events.filter { $0.value.agent != name }
        seen = seen.filter { !$0.key.hasPrefix(name + ":") }
      }
    }
    merge()
  }
  private let monitor = QuotaMonitor()
  private var cardMonitor = ResetCardMonitor()
  func checkQuota(_ record: Obj, now: Date = Date(),
                  antigravityReminders: [String: Double]? = nil,
                  quotaResetDates: [String: Date] = [:], codexGeneration: UInt64? = nil) {
    if monitor.observeCodexGeneration(codexGeneration) {
      cardMonitor = ResetCardMonitor()
      CeremonyCoordinator.shared.discardCodexQuota()
    }
    let codex = enabled("Codex")
    var values = [String: Double]()
    if codex { for (k, v) in limits { values["Codex " + k] = v } }
    if enabled("Antigravity") {
      // nil denotes a legacy aggregate snapshot, [] is a real (empty/stale)
      // grouped reminder read. Never fall back to stale display values.
      if let antigravityReminders {
        for (k, v) in antigravityReminders { values[k] = v }
      } else {
        for (k, v) in Usage.shared.values { values["Antigravity " + k] = v }
      }
    }
    let expiry = (record["resetCardExpiresAt"] as? String).flatMap {
      UnifiedUsageFormat.parseBasicISO($0)
    }
    let inventory = codex ? record["nexusCardInventory"] as? ResetCardInventory : nil
    var balanceValues = [String: Double]()
    if codex, let credits, credits.isFinite { balanceValues["balance:Codex"] = credits }
    // Reconcile pending warnings even in a quiet scene; a recovery is not a new
    // notification and must invalidate old held reminders.
    CeremonyCoordinator.shared.reconcileQuota(remaining: values, balances: balanceValues,
      inventory: inventory, now: now)
    let muted = mutedScene
    let notices = monitor.update(
      remaining: values, balance: codex ? credits : nil, cardExpiry: expiry, now: now,
      special: record["specialReset"] as? Bool == true, muted:muted,
      thresholds: ReminderSchedule.values(true).compactMap { Double($0.dropLast()) },
      reminders: ReminderSchedule.values(false).map(ReminderSchedule.interval))
    guard !muted else { return }
    var cardEvents = [CeremonyEvent]()
    if let inventory {
      cardEvents = cardMonitor.update(inventory, now: now,
        reminders: ReminderSchedule.values(false).map(ReminderSchedule.interval), enabled: flag)
    }
    guard !notices.isEmpty || !cardEvents.isEmpty else { return }
    let cardCount = resolvedResetCardCount(from: record, fallback: IslandDeck.shared.snapshot.codex.resetCount)
    for notice in notices {
      CeremonyCoordinator.shared.enqueue(
        quotaCeremonyEvent(
          notice: notice,
          expiry: expiry,
          cardCount: cardCount,
          validUntil: notice.sourceKey.flatMap { quotaResetDates[$0] },
          now: now
        )
      )
    }
    for event in cardEvents { CeremonyCoordinator.shared.enqueue(event) }
    let message = (notices.map(\.message) + cardEvents.map { $0.title + " " + $0.detail }).joined(separator: " · ")
    toast(message)
    if flag("banners"), Bundle.main.bundleIdentifier != nil {
      let content = UNMutableNotificationContent()
      content.title = "用量提醒"
      content.body = message
      UNUserNotificationCenter.current().add(
        .init(identifier: "usage." + UUID().uuidString, content: content, trigger: nil))
    }
  }
  func resolvedResetCardCount(from record: Obj, fallback: Int?) -> Int? {
    if let count = record["resetCardCount"] as? Int, count > 0 { return count }
    if let num = record["resetCardCount"] as? NSNumber, num.intValue > 0 { return num.intValue }
    if let count = fallback, count > 0 { return count }
    return nil
  }
  private func parseQuotaSource(_ key: String) -> (provider: String, window: String) {
    let window: String
    let stripped: String
    if key.hasSuffix(" 5 小时") {
      window = "5h"
      stripped = String(key.dropLast(" 5 小时".count))
    } else if key.hasSuffix("5 小时") {
      window = "5h"
      stripped = String(key.dropLast("5 小时".count)).trimmingCharacters(in: .whitespaces)
    } else if key.hasSuffix(" 每周") {
      window = "7d"
      stripped = String(key.dropLast(" 每周".count))
    } else if key.hasSuffix("每周") {
      window = "7d"
      stripped = String(key.dropLast("每周".count)).trimmingCharacters(in: .whitespaces)
    } else {
      window = ""
      stripped = key
    }
    if stripped == "Codex" || stripped.hasPrefix("Codex ") {
      return ("Codex", window)
    }
    if stripped == "Antigravity" || stripped.hasPrefix("Antigravity ") {
      let group = String(stripped.dropFirst("Antigravity".count))
        .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "·")))
      return ("Antigravity", [group, window].filter { !$0.isEmpty }.joined(separator: " "))
    }
    if stripped.hasPrefix("扩展 ") {
      let name = String(stripped.dropFirst("扩展 ".count)).trimmingCharacters(in: .whitespaces)
      return (name.isEmpty ? "扩展" : name, window)
    }
    return (stripped.isEmpty ? "Codex" : stripped, window)
  }
  private func quotaCeremonyEvent(
    notice: QuotaNotice,
    expiry: Date?,
    cardCount: Int?,
    validUntil: Date?,
    now: Date
  ) -> CeremonyEvent {
    let message = notice.message
    let allowSound = !notice.sound.isEmpty
    if message.contains("额度已刷新至剩余 ") {
      let keyPart = message.components(separatedBy: "额度已刷新至剩余 ").first ?? ""
      let parsed = parseQuotaSource(keyPart)
      return CeremonyEvent(
        kind: "refill",
        title: "额度恢复",
        detail: parsed.window.isEmpty ? "已恢复" : parsed.window,
        provider: parsed.provider,
        count: 0,
        expiry: nil,
        preview: false,
        playSound: allowSound,
        enqueuedAt: now,
        sourceKey: notice.sourceKey, warningCondition: notice.warningCondition, validUntil: validUntil
      )
    }
    if message.contains("已用达 ") {
      let parts = message.components(separatedBy: "已用达 ")
      let parsed = parseQuotaSource(parts.first ?? "")
      let pct = parts.count > 1 ? parts[1] : ""
      let detail = parsed.window.isEmpty ? "已用 \(pct)" : "\(parsed.window) 已用 \(pct)"
      return CeremonyEvent(
        kind: "warn",
        title: "用量预警",
        detail: detail,
        provider: parsed.provider,
        count: 0,
        expiry: nil,
        preview: false,
        playSound: allowSound,
        enqueuedAt: now,
        sourceKey: notice.sourceKey, warningCondition: notice.warningCondition, validUntil: validUntil
      )
    }
    if message == "新重置卡已到账" {
      let total = max(1, cardCount ?? 1)
      return CeremonyEvent(
        kind: "cardArrival",
        title: "重置卡已到账",
        detail: total > 1 ? "新增 1 张 · 共 \(total) 张" : "新增 1 张",
        provider: "Codex",
        count: total,
        expiry: expiry,
        preview: false,
        playSound: allowSound,
        enqueuedAt: now,
        sourceKey: notice.sourceKey, warningCondition: notice.warningCondition, validUntil: validUntil
      )
    }
    if message.hasPrefix("重置卡将在 ") {
      let detail: String
      if let expiry, expiry > now {
        let left = expiry.timeIntervalSince(now)
        if left >= 86400 {
          detail = "\(Int(ceil(left / 86400))) 天后过期"
        } else {
          detail = "\(max(1, Int(ceil(left / 3600)))) 小时后过期"
        }
      } else {
        detail = message
          .replacingOccurrences(of: "重置卡将在 ", with: "")
          .replacingOccurrences(of: "内过期", with: "后过期")
      }
      return CeremonyEvent(
        kind: "cardExpiry",
        title: "即将过期",
        detail: detail,
        provider: "Codex",
        count: max(1, cardCount ?? 1),
        expiry: expiry,
        preview: false,
        playSound: allowSound,
        enqueuedAt: now,
        sourceKey: notice.sourceKey, warningCondition: notice.warningCondition, validUntil: validUntil
      )
    }
    if message == "重置卡已触发特别重置" {
      return CeremonyEvent(
        kind: "refill",
        title: "特别重置",
        detail: "已重置",
        provider: "Codex",
        count: 0,
        expiry: nil,
        preview: false,
        playSound: allowSound,
        enqueuedAt: now,
        sourceKey: notice.sourceKey, warningCondition: notice.warningCondition, validUntil: validUntil
      )
    }
    if message.hasSuffix(" 余额低于预警线") {
      let name = String(message.dropLast(" 余额低于预警线".count))
      return CeremonyEvent(
        kind: "warn",
        title: "余额预警",
        detail: message,
        provider: name.isEmpty ? "扩展" : name,
        count: 0,
        expiry: nil,
        preview: false,
        playSound: allowSound,
        enqueuedAt: now,
        sourceKey: notice.sourceKey, warningCondition: notice.warningCondition, validUntil: validUntil
      )
    }
    return CeremonyEvent(
      kind: "warn",
      title: "用量预警",
      detail: message,
      provider: "Codex",
      count: 0,
      expiry: nil,
      preview: false,
      playSound: allowSound,
      enqueuedAt: now,
        sourceKey: notice.sourceKey, warningCondition: notice.warningCondition, validUntil: validUntil
    )
  }
  // Independent serial loops: waiting for a Documents permission on one source must
  // never stall other providers, or enqueue more copies of the blocked read.
  private func poll(_ name: String, feed: Feed, permit: AgentCollectionPermit) {
    let policy = AgentCollectionPolicy.shared
    guard polling, pollingAgents[name] == permit, policy.permits(permit) else { return }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard policy.permits(permit) else { return }
      let rows = feed.snapshot(only: name)
      guard policy.permits(permit) else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, polling, pollingAgents[name] == permit, policy.permits(permit) else { return }
        disk.removeAll { $0.agent == name }
        disk.append(contentsOf: rows)
        if loading.contains(name) {
          loading.remove(name)
          for row in rows where seen[row.sessionKey] == nil { seen[row.sessionKey] = row.phase }
        }
        merge()
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(max(1, num("refresh")))) { [weak self] in
          self?.poll(name, feed: feed, permit: permit)
        }
      }
    }
  }
  func merge(now: Date = Date()) {
    events = events.filter {
      $0.value.date.timeIntervalSince(now) > -86400 &&
      (!$0.value.phase.waiting || CompactPresentation.currentPending($0.value, now: now))
    }
    var map = [String: Item]()
    for source in disk where enabled(source.agent) {
      let row = source
      if map[row.sessionKey].map({ $0.date > row.date }) != true { map[row.sessionKey] = row }
    }
    for event in events.values where enabled(event.agent) {
      var s = event
      if let local = map[s.sessionKey] {
        s.origin = local.origin ?? s.origin
        s.adoptMoreRecentWork(from: local)
        s.codexDirectory = local.codexDirectory
        s.recentContextFraction = local.recentContextFraction
        s.tokens = local.tokens ?? s.tokens
        s.effort = s.effort ?? local.effort
        s.adoptCompactEvidence(from: local)
        if s.speedObservedAt == nil { s.speed = s.speed ?? local.speed }
        if s.agent != "DSH", s.route == nil || local.date > s.date {
          s.route = local.route
          if !local.model.isEmpty { s.model = local.model }
        }
        if let first = local.firstPrompt {
          s.firstPrompt = first
          s.firstRequestPreview = local.firstRequestPreview
        }
        s.subagent = s.subagent ?? local.subagent
        s.silent = local.silent
        s.project = local.project
        s.activity = s.activity ?? local.activity
        s.goal = local.goal
        s.tasks = local.tasks
        s.branch = local.branch
        s.jobs = local.jobs
        s.started = local.started
        s.children = local.children
      }
      if var local = map[s.sessionKey] {
        let hasLaterSourceTransition = [local.workObservedAt, local.turnBoundaryAt]
          .compactMap { $0 }.contains { $0 > s.date && $0 <= local.date.addingTimeInterval(2) }
        // A known subsequent tool/turn transition may happen within five
        // seconds of the waiting hook. The debounce is only for metadata;
        // it must never keep an already-resumed or completed approval visible.
        let resumedAfterWaiting = s.phase.waiting && !local.phase.waiting
          && local.date >= s.date && hasLaterSourceTransition
        let newerMetadata = local.date > s.date.addingTimeInterval(5)
          && (!s.phase.waiting || local.phase.waiting || hasLaterSourceTransition)
        if resumedAfterWaiting || newerMetadata {
          local.adoptMoreRecentWork(from: s)
          local.adoptCompactEvidence(from: s)
          map[s.sessionKey] = local
          continue
        }
      }
      var row = s
      if let local = map[s.sessionKey] {
        if row.title == row.agent { row.title = local.title }
        if row.cwd.isEmpty { row.cwd = local.cwd }
      }
      map[s.sessionKey] = row
    }
    let sorted = map.values.sorted {
      if $0.phase.waiting != $1.phase.waiting { return $0.phase.waiting }
      return $0.date > $1.date
    }
    if all != sorted { all = sorted }
    // The collapsed presentation already owns a bounded freshness window.
    // Retire the old user-adjustable cleanup filter; source history/all stays
    // intact and legacy preferences cannot conceal current work or approvals.
    let filtered = sorted.filter { row in
      if row.phase.waiting { return CompactPresentation.currentPending(row, now: now) }
      return !(row.agent == "Antigravity" && row.origin == "CLI" && row.phase == .ready)
        && (!flag("compactIdle") || row.phase == .busy || row.phase == .failed)
        && CompactPresentation.age(row.date, at: now, limit: CompactPresentation.maxActiveAge)
    }
    items = filtered
    let freshLive = Set(events.values.filter { CompactPresentation.age($0.date, at: now, limit: 15) }.map(\.sessionKey))
    let updates = items.filter { seen[$0.sessionKey] != $0.phase && (!initial || freshLive.contains($0.sessionKey)) }
    seen = Dictionary(uniqueKeysWithValues: all.map { ($0.sessionKey, $0.phase) })
    initial = false
    notify(updates.filter { $0.phase.waiting || $0.date.timeIntervalSince(now) > -15 })
    onUpdate?()
  }
  private var mirrored: Bool {
    NSScreen.screens.contains { d in
      guard let id = d.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else {
        return false
      }
      return CGDisplayIsInMirrorSet(id) != 0
    }
  }
  func notify(_ rows: [Item]) {
    guard sessionNotificationsEnabled, flag("audio"), !mutedScene else { return }
    let front = bundles.first {
      $0.value == NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }?.key
    if let event = SessionSoundPolicy.bestEvent(rows:rows, mode:str("mode"), front:front,
      enabled: { let name = str($0); return !name.isEmpty && name != "关闭" }) {
      play(event)
    }
  }
  func toast(_ text: String) {
    feedback = text
    noticeTask?.cancel()
    let job = DispatchWorkItem { [weak self] in self?.feedback = "" }
    noticeTask = job
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: job)
  }
}
