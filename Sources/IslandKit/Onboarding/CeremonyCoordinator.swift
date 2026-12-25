import AppKit
import Foundation

struct CeremonyEvent: Equatable {
  let kind: String
  let title: String
  let detail: String
  let provider: String
  let count: Int
  let expiry: Date?
  let preview: Bool
  let playSound: Bool
  let enqueuedAt: Date
  let sourceKey: String?
  let warningCondition: CeremonyWarningCondition?
  let validUntil: Date?
  let inventoryRequired: Bool

  init(
    kind: String,
    title: String,
    detail: String,
    provider: String,
    count: Int = 0,
    expiry: Date? = nil,
    preview: Bool = false,
    playSound: Bool = true,
    enqueuedAt: Date = Date(),
    sourceKey: String? = nil,
    warningCondition: CeremonyWarningCondition? = nil,
    validUntil: Date? = nil,
    inventoryRequired: Bool = false
  ) {
    self.kind = kind
    self.title = title
    self.detail = detail
    self.provider = provider
    self.count = count
    self.expiry = expiry
    self.preview = preview
    self.playSound = playSound
    self.enqueuedAt = enqueuedAt
    self.sourceKey = sourceKey
    self.warningCondition = warningCondition
    self.validUntil = validUntil
    self.inventoryRequired = inventoryRequired
  }
}

/// Bounded pending queue while the user is working. Only confirmed, still
/// relevant alerts replay. Missing reads are unknown, not a recovery.
struct CeremonyPendingQueue {
  private(set) var events: [CeremonyEvent] = []
  private var remaining: [String: Double] = [:]
  private var balances: [String: Double] = [:]
  private var inventory: ResetCardInventory?
  private var systemKinds: [String: String]?
  private var systemObservations: [String: IslandAlert] = [:]
  static let maxCount = 24

  mutating func clear() { events.removeAll() }

  mutating func discardCodexQuota() {
    events.removeAll { $0.provider == "Codex" &&
      ["warn", "refill", "cardArrival", "cardExpiry"].contains($0.kind) }
  }

  private static func lifetime(_ event: CeremonyEvent) -> TimeInterval {
    switch event.kind {
    case "warn", "refill": return 30 * 60
    case "cardArrival": return 6 * 3600
    case "cardExpiry": return 24 * 3600
    case "systemDanger" where event.sourceKey?.hasPrefix("system:") == true: return .infinity
    default: return 60
    }
  }

  private func expired(_ event: CeremonyEvent, now: Date) -> Bool {
    now.timeIntervalSince(event.enqueuedAt) > Self.lifetime(event)
      || (event.validUntil.map { $0 <= now } ?? false)
      || ((event.kind == "cardArrival" || event.kind == "cardExpiry")
          && (event.expiry.map { $0 <= now } ?? false))
  }

  /// nil means not currently verified; hold, don't present or fabricate.
  private func warningCurrent(_ event: CeremonyEvent) -> Bool? {
    switch event.warningCondition {
    case .quotaUsedAtLeast(let source, let threshold):
      guard let v = remaining[source], v.isFinite, (0...100).contains(v) else { return nil }
      return 100 - v >= threshold
    case .balanceBelow(let source, let threshold):
      guard let v = balances[source], v.isFinite else { return nil }
      return v < threshold
    case nil: return true
    }
  }

  private func inventoryCurrent(_ event: CeremonyEvent) -> Bool? {
    guard event.inventoryRequired else { return true }
    guard let inventory else { return nil }
    if let expiry = event.expiry {
      if inventory.byExpiry[expiry, default: 0] > 0 { return true }
      if inventory.byExpiry.values.reduce(0, +) < inventory.count { return nil }
      return false
    }
    return inventory.count > 0
  }

  private func systemCurrent(_ event: CeremonyEvent) -> Bool {
    guard let key = event.sourceKey, let systemKinds, key.hasPrefix("system:") else { return true }
    if event.kind == "systemRecovery" { return systemKinds[key] == nil }
    if event.kind == "systemWarning" || event.kind == "systemDanger" {
      return systemKinds[key] == event.kind
    }
    return true
  }

  mutating func reconcile(remaining: [String: Double], balances: [String: Double],
                          inventory: ResetCardInventory?, now: Date) {
    self.remaining = remaining
    self.balances = balances
    self.inventory = inventory
    prune(now: now)
  }

  mutating func reconcileSystem(_ active: [IslandAlert], now: Date) {
    self.systemKinds = Dictionary(uniqueKeysWithValues: active.map {
      ("system:" + $0.kind.rawValue, $0.severity == .danger ? "systemDanger" : "systemWarning")
    })
    self.systemObservations = Dictionary(uniqueKeysWithValues: active.map {
      ("system:" + $0.kind.rawValue, $0)
    })
    prune(now: now)
  }

  mutating func prune(now: Date) {
    events = events.filter {
      !expired($0, now: now) && warningCurrent($0) != false
        && inventoryCurrent($0) != false && systemCurrent($0)
    }
  }

  mutating func enqueue(_ event: CeremonyEvent, now: Date) {
    prune(now: now)
    guard event.enqueuedAt <= now, !expired(event, now: now), warningCurrent(event) != false,
          inventoryCurrent(event) != false, systemCurrent(event) else { return }
    // A typed card count increase is a separate observed arrival, not an
    // invented stable card ID; preserve distinct deltas even with equal expiry.
    let duplicate = events.firstIndex { old in
      guard old.kind == event.kind, old.provider == event.provider, old.title == event.title,
            old.sourceKey == event.sourceKey else { return false }
      if event.kind == "cardArrival" { return old == event }
      if event.kind == "cardExpiry" { return old.expiry == event.expiry }
      return true
    }
    if let duplicate { events[duplicate] = event; return }
    if events.count >= Self.maxCount {
      let drop = events.firstIndex { ["systemWarning", "systemRecovery", "systemInfo", "noteReminder"].contains($0.kind) }
        ?? events.firstIndex { $0.kind == "warn" }
        ?? events.firstIndex { $0.kind == "refill" }
        ?? events.firstIndex { $0.kind != "systemDanger" }
        ?? 0
      events.remove(at: drop)
    }
    events.append(event)
  }

  mutating func take(now: Date, allow: (CeremonyEvent) -> Bool = { _ in true }) -> CeremonyEvent? {
    prune(now: now)
    events.removeAll { !allow($0) }
    func verified(_ event: CeremonyEvent) -> Bool {
      guard warningCurrent(event) == true && inventoryCurrent(event) == true && systemCurrent(event) else { return false }
      // A persistent danger queued behind an approval/draft may be old,
      // but must be backed by a recent actual abnormal observation to replay.
      if event.kind == "systemDanger", let key = event.sourceKey, key.hasPrefix("system:") {
        let stamp = systemObservations[key]?.updatedAt ?? event.enqueuedAt
        return now.timeIntervalSince(stamp) >= -2 && now.timeIntervalSince(stamp) <= 120
      }
      return true
    }
    let next = events.firstIndex { $0.kind == "systemDanger" && verified($0) }
      ?? events.firstIndex { verified($0) }
    guard let next else { return nil }
    let event = events.remove(at: next)
    // This is the original observed event, shown with freshly verified values.
    // Arrival deltas stay historical facts; "共 N 张" is current inventory.
    var count = event.count
    var detail = event.detail
    if event.kind == "systemDanger" || event.kind == "systemWarning",
       let key = event.sourceKey, let current = systemObservations[key] {
      detail = current.detail
    }
    if event.inventoryRequired, let inventory {
      if event.kind == "cardArrival" {
        count = inventory.count
        let delta = detail.components(separatedBy: " · 共 ").first ?? detail
        detail = delta + " · 共 \(count) 张"
      } else if event.kind == "cardExpiry", let expiry = event.expiry {
        count = inventory.byExpiry[expiry, default: 0]
        let left = expiry.timeIntervalSince(now)
        let time = left >= 86400 ? "\(Int(ceil(left / 86400))) 天" : "\(max(1, Int(ceil(left / 3600)))) 小时"
        detail = "\(count) 张 · \(time)后过期"
      }
    }
    if case let .quotaUsedAtLeast(source, _) = event.warningCondition,
       let v = remaining[source], let part = detail.range(of: "已用 ") {
      detail = String(detail[..<part.upperBound]) + "\(Int((100 - v).rounded()))%"
    }
    if case let .balanceBelow(source, _) = event.warningCondition,
       event.provider == "Codex", let v = balances[source] {
      detail = "余额低于阈值（当前 \(String(format: "%.2f", v))）"
    }
    guard count != event.count || detail != event.detail else { return event }
    return CeremonyEvent(kind:event.kind, title:event.title, detail:detail, provider:event.provider,
      count:count, expiry:event.expiry, preview:event.preview, playSound:event.playSound,
      enqueuedAt:event.enqueuedAt, sourceKey:event.sourceKey, warningCondition:event.warningCondition,
      validUntil:event.validUntil, inventoryRequired:event.inventoryRequired)
  }
}

final class CeremonyCoordinator {
  static let shared = CeremonyCoordinator()
  static let displayDuration: TimeInterval = 5.5

  private(set) var isPresenting = false
  private var activeEvent: CeremonyEvent?
  private var queue = CeremonyPendingQueue()
  private var finishWorkItem: DispatchWorkItem?

  var screenProvider: () -> NSScreen? = { NSScreen.main ?? NSScreen.screens.first }
  var isLocked: () -> Bool = { false }
  var isBusyOrInterruptible: () -> Bool = { false }
  var isQuietSuppressed: () -> Bool = { false }
  var onHideIsland: () -> Void = {}
  var onRestoreIsland: () -> Void = {}

  var hasPendingQueue: Bool { !queue.events.isEmpty }

  /// Presentation-only substitution, never a replacement for expanded or
  /// user-attention state. App cancels an active reminder before revealing
  /// those routes; the queue's business state is not affected.
  static func coversCollapsedStrip(presenting: Bool, expanded: Bool, blocked: Bool) -> Bool {
    presenting && !expanded && !blocked
  }

  /// Hover uses only the previously visible ordinary strip's current geometry.
  /// Its invisible frame is a hover proxy while a reminder owns the pixels;
  /// the larger glow canvas stays completely click-through.
  static func pointerInsideProgrammingStrip(panelVisible: Bool, panelFrame: CGRect,
    coveredFrame: CGRect?, presenting: Bool, expanded: Bool, hoverEnabled: Bool, point: CGPoint
  ) -> Bool {
    if panelVisible { return panelFrame.contains(point) }
    guard coversCollapsedStrip(presenting:presenting,expanded:expanded,blocked:false),
          hoverEnabled, let coveredFrame else { return false }
    return coveredFrame.contains(point)
  }

  private init() {}

  /// Explicit previews may replace one another but never a real reminder.
  static func mayPreview(locked: Bool, blocked: Bool, activePreview: Bool?) -> Bool {
    !locked && !blocked && activePreview != false
  }

  func preview(kind: String) {
    onMain { [self] in
      guard Self.mayPreview(locked:isLocked(), blocked:isBusyOrInterruptible(), activePreview:activeEvent?.preview) else { return }
      let now = Date()
      let allowSound = !flag("muteQuota." + kind)
      let event: CeremonyEvent
      switch kind {
      case "refill":
        event = CeremonyEvent(
          kind: "refill",
          title: "额度恢复",
          detail: "5h",
          provider: "Codex",
          count: 0,
          expiry: nil,
          preview: true,
          playSound: allowSound,
          enqueuedAt: now
        )
      case "cardArrival":
        event = CeremonyEvent(
          kind: "cardArrival",
          title: "重置卡已到账",
          detail: "新增 1 张 · 共 2 张",
          provider: "Codex",
          count: 2,
          expiry: now.addingTimeInterval(7 * 86400),
          preview: true,
          playSound: allowSound,
          enqueuedAt: now
        )
      case "cardExpiry":
        event = CeremonyEvent(
          kind: "cardExpiry",
          title: "即将过期",
          detail: "24 小时后过期",
          provider: "Codex",
          count: 1,
          expiry: now.addingTimeInterval(24 * 3600),
          preview: true,
          playSound: allowSound,
          enqueuedAt: now
        )
      case "warn":
        let pct = ReminderSchedule.values(true).first ?? "100%"
        let window = flag("warn5") ? "5h" : (flag("warn7") ? "7d" : "")
        let detail = window.isEmpty ? "已用 \(pct)" : "\(window) 已用 \(pct)"
        event = CeremonyEvent(
          kind: "warn",
          title: "用量预警",
          detail: detail,
          provider: "Codex",
          count: 0,
          expiry: nil,
          preview: true,
          playSound: allowSound,
          enqueuedAt: now
        )
      default:
        return
      }
      presentNow(event)
    }
  }

  func enqueue(_ event: CeremonyEvent) {
    onMain { [self] in
      if event.preview {
        guard Self.mayPreview(locked:isLocked(), blocked:isBusyOrInterruptible(), activePreview:activeEvent?.preview) else { return }
        presentNow(event)
        return
      }
      // Current persistent dangers may wait silently through a quiet
      // scene, then replay only with fresh source confirmation.
      if (isLocked() || isQuietSuppressed()) && event.kind != "systemDanger" { return }
      queue.enqueue(event, now: Date())
      drainIfIdle()
    }
  }

  func discardCodexQuota() {
    onMain { [self] in queue.discardCodexQuota() }
  }

  func reconcileQuota(remaining: [String: Double], balances: [String: Double],
                      inventory: ResetCardInventory?, now: Date) {
    onMain { [self] in
      queue.reconcile(remaining: remaining, balances: balances, inventory: inventory, now: now)
    }
  }

  func reconcileSystem(_ active: [IslandAlert]) {
    onMain { [self] in
      queue.reconcileSystem(active, now: Date())
      if let event = activeEvent, let key = event.sourceKey, key.hasPrefix("system:"),
         event.kind == "systemDanger" || event.kind == "systemWarning" {
        let matching = active.contains {
          ("system:" + $0.kind.rawValue) == key
            && ($0.severity == .danger ? "systemDanger" : "systemWarning") == event.kind
        }
        if !matching { cancelActive() }
      }
    }
  }

  func enqueueSystemAlert(
    _ alert: IslandAlert,
    preferences: IslandAlertPreferences = IslandAlertCenter.shared.preferences
  ) {
    onMain { [self] in
      guard preferences.enabled, !preferences.focusMute else { return }
      let kind = alert.severity == .danger ? "systemDanger" : "systemWarning"
      let event = CeremonyEvent(
        kind: kind,
        title: alert.title,
        detail: alert.detail,
        provider: Self.providerLabel(for: alert.kind),
        count: 0,
        expiry: nil,
        preview: false,
        playSound: !preferences.muted && !preferences.focusMute,
        enqueuedAt: Date(),
        sourceKey: "system:" + alert.kind.rawValue
      )
      enqueue(event)
    }
  }

  func enqueuePowerNotice(_ notice: IslandPowerNotice,
                          preferences: IslandAlertPreferences = IslandAlertCenter.shared.preferences) {
    guard preferences.enabled, !preferences.focusMute else { return }
    enqueue(.init(kind: "systemInfo", title: notice.title, detail: notice.detail,
                  provider: notice.source.title, playSound: !preferences.muted,
                  enqueuedAt: notice.observedAt, sourceKey: notice.sourceKey,
                  validUntil: notice.observedAt.addingTimeInterval(60)))
  }

  func enqueueSystemRecovery(
    _ recovery: IslandAlertRecovery,
    preferences: IslandAlertPreferences = IslandAlertCenter.shared.preferences
  ) {
    onMain { [self] in
      guard preferences.enabled, !preferences.focusMute else { return }
      let event = CeremonyEvent(
        kind: "systemRecovery",
        title: recovery.title,
        detail: recovery.detail,
        provider: Self.providerLabel(for: recovery.kind),
        count: 0,
        expiry: nil,
        preview: false,
        playSound: !preferences.muted && !preferences.focusMute,
        enqueuedAt: Date(),
        sourceKey: "system:" + recovery.kind.rawValue
      )
      enqueue(event)
    }
  }

  func cancelActive(clearQueue: Bool = false, restoreIsland: Bool = true, holdPersistentDanger: Bool = false) {
    onMain { [self] in
      finishWorkItem?.cancel()
      finishWorkItem = nil
      if clearQueue { queue.clear() }
      guard isPresenting else { return }
      if holdPersistentDanger && !clearQueue, let event = activeEvent,
         event.kind == "systemDanger", event.sourceKey?.hasPrefix("system:") == true, !event.preview {
        queue.enqueue(CeremonyEvent(kind:event.kind,title:event.title,detail:event.detail,provider:event.provider,
          count:event.count,expiry:event.expiry,playSound:false,enqueuedAt:event.enqueuedAt,
          sourceKey:event.sourceKey,warningCondition:event.warningCondition,validUntil:event.validUntil,
          inventoryRequired:event.inventoryRequired), now: Date())
      }
      isPresenting = false
      activeEvent = nil
      NotchCeremony.shared.dismiss()
      SoundBank.stopCeremony()
      if restoreIsland { onRestoreIsland() }
    }
  }

  func drainIfIdle() {
    onMain { [self] in
      guard !isPresenting else { return }
      let now = Date()
      queue.prune(now: now)
      guard !isLocked(), !isQuietSuppressed(), !isBusyOrInterruptible(),
            let next = queue.take(now: now, allow: { Self.enabledAtDelivery($0) }) else { return }
      presentNow(next)
    }
  }

  /// Respect notification switches changed while the event waited. Display
  /// visibility (compact, detail, menu) is deliberately not a notification gate.
  static func enabledAtDelivery(_ event: CeremonyEvent,
                                getFlag: (String) -> Bool = flag,
                                providerEnabled: (String) -> Bool = enabled,
                                systemEnabled: Bool = IslandAlertCenter.shared.preferences.enabled,
                                systemFocusMuted: Bool = IslandAlertCenter.shared.preferences.focusMute) -> Bool {
    if ["Codex", "Antigravity"].contains(event.provider), !providerEnabled(event.provider) { return false }
    switch event.kind {
    case "warn":
      guard getFlag("warn") else { return false }
      if let key = event.sourceKey {
        if key.hasSuffix("5 小时") { return getFlag("warn5") }
        if key.hasSuffix("每周") { return getFlag("warn7") }
      }
      return true
    case "refill":
      if event.title == "特别重置" { return getFlag("specialReset") }
      guard getFlag("refill") else { return false }
      if let key = event.sourceKey {
        if key.hasSuffix("5 小时") { return getFlag("refill5") }
        if key.hasSuffix("每周") { return getFlag("refill7") }
      }
      return true
    case "cardArrival": return getFlag("cardArrival")
    case "cardExpiry": return getFlag("cardExpiry")
    case "systemInfo":
      guard systemEnabled, !systemFocusMuted, let key = event.sourceKey else { return false }
      return IslandAlertCenter.shared.isPowerNoticeCurrent(key)
    case "systemDanger", "systemWarning", "systemRecovery": return systemEnabled && !systemFocusMuted
    case "noteReminder": return getFlag("notes.dailyReminder.enabled")
    default: return false
    }
  }

  private func presentNow(_ event: CeremonyEvent) {
    finishWorkItem?.cancel()
    finishWorkItem = nil
    SoundBank.stopCeremony()

    isPresenting = true
    activeEvent = event
    onHideIsland()

    let screen = screenProvider()
    NotchCeremony.shared.present(
      kind: event.kind,
      screen: screen,
      title: event.title,
      detail: event.detail,
      provider: event.provider,
      count: event.count,
      expiry: event.expiry
    )
    let systemMuted = event.kind.hasPrefix("system") &&
      IslandAlertCenter.shared.preferences.isSilenced
    if event.playSound && !systemMuted && (event.kind != "noteReminder" || flag("audio")) {
      SoundBank.playCeremony(event.kind, sourceKey: event.sourceKey, preview: event.preview)
    }

    let job = DispatchWorkItem { [weak self] in
      guard let self, self.isPresenting else { return }
      self.finishWorkItem = nil
      self.isPresenting = false
      self.activeEvent = nil
      NotchCeremony.shared.dismiss()
      SoundBank.stopCeremony()
      self.drainIfIdle()
      // The pending queue may contain only temporarily unverified events;
      // never leave the normal island hidden while waiting for a new reading.
      if !self.isPresenting { self.onRestoreIsland() }
    }
    finishWorkItem = job
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.displayDuration, execute: job)
  }

  private func onMain(_ body: @escaping () -> Void) {
    if Thread.isMainThread {
      body()
    } else {
      DispatchQueue.main.async(execute: body)
    }
  }

  private static func providerLabel(for kind: IslandAlertKind) -> String {
    switch kind {
    case .systemTemperature: return "Mac 温度"
    case .systemMemory: return "Mac 内存"
    case .systemFan: return "Mac 风扇"
    case .systemHealth: return "Mac 系统"
    case .systemBattery: return "Mac 电池"
    case .systemDisconnected: return "Mac 传感器"
    }
  }
}
