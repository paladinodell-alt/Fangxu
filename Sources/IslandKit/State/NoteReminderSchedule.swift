import Foundation

/// Two opt-in daily reminders of the notes page, independent of note contents.
/// The existing host poll claims only a currently due wall-clock minute.
public enum NoteReminderSchedule {
  public static let enabledKey = "notes.dailyReminder.enabled"
  public static let morningKey = "notes.dailyReminder.morning"
  public static let afternoonKey = "notes.dailyReminder.afternoon"
  private static let historyKey = "notes.dailyReminder.claimedDays"
  private static let slots = ["morning", "afternoon"]
  public static let morningDefault = 9 * 60
  public static let afternoonDefault = 15 * 60

  public static func minutes(key: String, fallback: Int, defaults: UserDefaults = .standard) -> Int {
    guard let value = defaults.object(forKey: key) as? Int, (0..<1440).contains(value) else { return fallback }
    return value
  }

  /// Persist a daily slot claim before scheduling presentation. Same-minute
  /// duplicate slots coalesce; sleep/lock, missed minutes and disabled settings
  /// do not enqueue a backlog. The date key follows the local calendar and
  /// keeps recent dates so a clock/time-zone rollback cannot replay the slot.
  public static func claimDueReminder(now: Date = Date(), suspended: Bool,
                                      defaults: UserDefaults = .standard,
                                      calendar: Calendar = .autoupdatingCurrent) -> Bool {
    guard !suspended, defaults.bool(forKey: enabledKey) else { return false }
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
    guard let year = parts.year, let month = parts.month, let day = parts.day,
          let hour = parts.hour, let minute = parts.minute else { return false }
    let current = hour * 60 + minute
    let configured = [minutes(key: morningKey, fallback: morningDefault, defaults: defaults),
                      minutes(key: afternoonKey, fallback: afternoonDefault, defaults: defaults)]
    let due = zip(slots, configured).filter { $0.1 == current }.map { $0.0 }
    guard !due.isEmpty else { return false }
    let dateKey = String(format: "%04d-%02d-%02d", year, month, day)
    var claimed = defaults.dictionary(forKey: historyKey) as? [String: [String]] ?? [:]
    // If both configured slots collide, one presentation claims both even if
    // one already fired and the user subsequently moved the other to this minute.
    let previouslyClaimed = due.contains { claimed[$0, default: []].contains(dateKey) }
    var changed = false
    for slot in due where !claimed[slot, default: []].contains(dateKey) {
      claimed[slot, default: []].append(dateKey)
      claimed[slot] = Array(claimed[slot, default: []].suffix(32))
      changed = true
    }
    if changed { defaults.set(claimed, forKey: historyKey) }
    return changed && !previouslyClaimed
  }
}
