import Foundation

// The quota API exposes counts and expiry dates, not stable card IDs.
// Never infer redemption or a special reset just from a decrease in inventory.
struct ResetCardInventory {
  let count: Int
  let byExpiry: [Date: Int]

  init?(_ extras: Obj, now: Date) {
    let rows = extras["resets"] as? [Obj]
    let reported = (extras["resetCount"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
    guard rows != nil || reported != nil else { return nil }
    let dates = (rows ?? []).compactMap { UnifiedUsageFormat.parseISO8601($0["expiresAt"] as? String) }
    let valid = dates.filter { $0 > now }
    let expired = dates.count - valid.count
    let total = reported ?? rows?.count ?? 0
    // Contradictory count/date inventory cannot create ghost expiry reminders.
    guard dates.count <= total else { return nil }
    count = total - expired
    byExpiry = count == 0 ? [:] : Dictionary(grouping: valid, by: { $0 }).mapValues(\.count)
  }
}

struct ResetCardMonitor {
  private var previous: ResetCardInventory?
  private var fired = [Date: Set<TimeInterval>]()

  mutating func update(_ inventory: ResetCardInventory, now: Date,
                       reminders: [TimeInterval], enabled: (String) -> Bool) -> [CeremonyEvent] {
    let old = previous
    previous = inventory
    let knownCount = inventory.byExpiry.values.reduce(0, +)
    fired = fired.filter {
      $0.key > now && inventory.count > 0 &&
        (inventory.byExpiry[$0.key, default: 0] > 0 || knownCount < inventory.count)
    }
    let dates = inventory.byExpiry.keys.sorted()
    var result = [CeremonyEvent]()
    if let old, enabled("cardArrival") {
      let elapsed = old.byExpiry.filter { $0.key <= now }.values.reduce(0, +)
      let added = inventory.count - max(0, old.count - elapsed)
      if added > 0 {
        let newExpiry = dates.first { inventory.byExpiry[$0, default: 0] > old.byExpiry[$0, default: 0] }
        result.append(CeremonyEvent(kind: "cardArrival", title: "重置卡已到账",
          detail: "新增 \(added) 张 · 共 \(inventory.count) 张", provider: "Codex",
          count: inventory.count, expiry: newExpiry, playSound: !enabled("muteQuota.cardArrival"), enqueuedAt: now, inventoryRequired: true))
      }
    }
    guard enabled("cardExpiry") else { return result }
    for date in dates {
      let left = date.timeIntervalSince(now)
      let due = reminders.filter { $0 > 0 && left > 0 && left <= $0 && !(fired[date]?.contains($0) ?? false) }
      guard !due.isEmpty else { continue }
      fired[date, default: []].formUnion(due)
      guard old != nil else { continue }
      let count = inventory.byExpiry[date, default: 0]
      let time = left >= 86400 ? "\(Int(ceil(left / 86400))) 天" : "\(Int(ceil(left / 3600))) 小时"
      result.append(CeremonyEvent(kind: "cardExpiry", title: "重置卡即将过期",
        detail: "\(count) 张 · \(time)后过期", provider: "Codex", count: count, expiry: date,
        playSound: !enabled("muteQuota.cardExpiry"), enqueuedAt: now, inventoryRequired: true))
    }
    return result
  }
}
