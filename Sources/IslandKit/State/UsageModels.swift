import Foundation
import SwiftUI

// MARK: - Unified Usage Models

enum UnifiedRateMode: String, Equatable, CaseIterable {
  case speed
  case burn

  var unitLabel: String {
    switch self {
    case .speed: return "tok/s"
    case .burn: return "TPM"
    }
  }

  var title: String {
    switch self {
    case .speed: return "输出速率"
    case .burn: return "消耗速率"
    }
  }
}

enum UnifiedBreakdownMode: String, Equatable, CaseIterable {
  case tools
  case models
}

struct UnifiedQuotaWindow: Equatable, Identifiable {
  var id: String { group.map { "\($0):\(kind)" } ?? kind }
  var kind: String
  var label: String
  var remainingPercent: Double?
  var usedPercent: Double?
  var resetsAt: String?
  var resetsAtDate: Date?
  var group: String? = nil
  var readAt: Date? = nil
  var compactVerified: Bool = false
  var sessionDisabled: Bool = false

  var shortTitle: String {
    switch kind {
    case "weekly": return "每周"
    case "session": return "5 小时"
    default: return label
    }
  }

  /// Per-group current official observation; a cached or partial CLI result
  /// may still be shown as explicitly historical, never as current.
  func isFreshOfficial(at now: Date) -> Bool {
    guard compactVerified, let readAt, !isExpired(at: now) else { return false }
    let age = now.timeIntervalSince(readAt)
    return age >= 0 && age <= 600
  }

  /// Display-only evidence of a disabled five-hour window. Never converts
  /// missing data or an old weekly reading into a current zero.
  func hasRecordedDisabledSession(at now: Date) -> Bool {
    guard kind == "weekly", sessionDisabled, remainingPercent == 0,
          group == "Claude/GPT" || group == "Claude 与 GPT" || group == "Gemini",
          let readAt, readAt <= now, !isExpired(at: now) else { return false }
    return resetsAtDate != nil || now.timeIntervalSince(readAt) <= 600
  }

  func confirmsDisabledSession(at now: Date) -> Bool {
    hasRecordedDisabledSession(at: now) && isFreshOfficial(at: now)
  }

  func isExpired(at now: Date) -> Bool {
    guard let resetsAtDate else { return false }
    return resetsAtDate <= now
  }
}

struct UnifiedActiveTask: Equatable, Identifiable {
  var id: String
  var client: String
  var title: String
  var totalTokens: Int64?
}

struct UnifiedResetCard: Equatable, Identifiable {
  var id: String
  var type: String
  var expiresAt: String?
  var expiresAtDate: Date?

  var label: String {
    type == "codexRateLimits" ? "周＋5 小时重置" : "限额重置"
  }

  var tooltip: String? {
    type == "codexRateLimits" ? "完全重置每周和 5 小时使用限额" : nil
  }

  func isExpired(at now: Date) -> Bool {
    guard let expiresAtDate else { return false }
    return expiresAtDate <= now
  }
}

struct UnifiedCodexExtras: Equatable {
  var resetCount: Int?
  var resets: [UnifiedResetCard] = []
  var balance: Double?
  var unlimited: Bool = false

  func availableCards(at now: Date) -> (count: Int, first: Date?) {
    let valid = resets.filter { !$0.isExpired(at: now) }
    let count = max(0, (resetCount ?? resets.count) - (resets.count - valid.count))
    return (count, valid.compactMap(\.expiresAtDate).min())
  }
}

struct UnifiedUsageMetric: Equatable, Identifiable {
  var id: String { label }
  var label: String
  var tokens: Int64?
  var lowerBound: Bool = false
}

struct UnifiedUsageAnalytics: Equatable {
  var days: [String: Int64] = [:]
  var month: Int64?
  var todayKey: String?
  var metrics: [UnifiedUsageMetric] = []
  var model: String?

  var displayMetrics: [UnifiedUsageMetric] {
    metrics.filter { $0.label != "当前任务" }
  }
}

struct UnifiedBreakdownRow: Equatable, Identifiable {
  var id: String
  var name: String
  var tokens: Int64
  var share: Double
  var unattributed: Bool = false
  var tintKey: String
}

struct UnifiedTodayAggregate: Equatable {
  var collectionLimited = false
  var available: Bool = false
  var totalTokens: Int64 = 0
  var clients: [UnifiedBreakdownRow] = []
  var models: [UnifiedBreakdownRow] = []
}

struct UnifiedRateSource: Equatable, Identifiable {
  var id: String
  var label: String
  var burnTPM: Double
  var outputTPM: Double?


}

struct UnifiedLiveRate: Equatable {
  var burn: Double?
  var outputRate: Double?
  var speed: Double?
  var idle: Bool = true
  var waitingForUsage: Bool = false
  var deviceCount: Int = 0
  var sources: [UnifiedRateSource] = []

  var hasSample: Bool { burn != nil }

  func primaryValue(for mode: UnifiedRateMode) -> Double? {
    guard hasSample else { return nil }
    return mode == .burn ? burn : speed
  }

  func secondaryValue(for mode: UnifiedRateMode) -> Double? {
    guard hasSample else { return nil }
    return mode == .burn ? speed : burn
  }

  var statusText: String {
    if hasSample && !idle { return "实时" }
    if waitingForUsage { return "等待用量" }
    if !hasSample { return "暂无采样" }
    return "空闲"
  }

  var isLive: Bool { hasSample && !idle }
}

struct UnifiedRateHistoryPoint: Equatable, Identifiable {
  var id: TimeInterval { at }
  var at: TimeInterval
  var speed: Double
  var burn: Double

  func value(for mode: UnifiedRateMode) -> Double {
    mode == .burn ? burn : speed
  }
}

struct UnifiedCodexSection: Equatable {
  var collectionLimited = false
  var compactQuotaVerified = false
  var today: Int64?
  var activeCount: Int = 0
  var activeTasks: [UnifiedActiveTask] = []
  var stale: Bool = false
  var updatedAt: String?
  var plan: String?
  var windows: [UnifiedQuotaWindow] = []
  var extras = UnifiedCodexExtras()
  var models: [String: Int64] = [:]
  var analytics = UnifiedUsageAnalytics()
  var ratePerMinute: Double?
  var outputRatePerMinute: Double?
  var outputRateObservedAt: Date?
  var outputRateOldestAt: Date?
}

struct UnifiedAntigravitySection: Equatable {
  var collectionLimited = false
  var compactQuotaVerified = false
  var refreshFailed = false
  var refreshing = false
  var today: Int64?
  var activeCount: Int = 0
  var activeTasks: [UnifiedActiveTask] = []
  var stale: Bool = false
  var updatedAt: String?
  var windows: [UnifiedQuotaWindow] = []
  var models: [String: Int64] = [:]
  var analytics = UnifiedUsageAnalytics()
  var ratePerMinute: Double?
  var outputRatePerMinute: Double?
  var outputRateObservedAt: Date?
  var outputRateOldestAt: Date?
}

// The website wallet and the API balance have independent freshness/authority.
struct UnifiedDeepSeekSection: Equatable {
  var collectionLimited = false
  var present: Bool = false
  var today: Int64?
  var total: Int64?
  var models: [String: Int64] = [:]
  var activeAt: String?
  var runningUntilMs: Double?
  var isRunning: Bool = false
  var rawBalance: Double?
  var rawCurrency: String?
  var stale: Bool = false
  var updatedAt: String?
  var balanceAmount: Double?
  var balanceCurrency: String?
  var balanceUpdatedAt: String?
  var balanceStale: Bool = false
  var apiBalanceStale: Bool = false
  var ratePerMinute: Double?
  var outputRatePerMinute: Double?
  var outputRateObservedAt: Date?
  var outputRateOldestAt: Date?
}

struct UnifiedUsageSnapshot: Equatable {
  var hasData: Bool = false
  var capturedAt: Date = .distantPast
  var weekEnd: String?
  var today = UnifiedTodayAggregate()
  var liveRate = UnifiedLiveRate()
  var codex = UnifiedCodexSection()
  var antigravity = UnifiedAntigravitySection()
  var deepseek = UnifiedDeepSeekSection()

  static let empty = UnifiedUsageSnapshot()
}

struct UnifiedWeekDayBar: Equatable, Identifiable {
  var id: String { date }
  var date: String
  var shortLabel: String
  var tokens: Int64?
  var isToday: Bool
  var tooltip: String
}

// MARK: - Formatting & Calendar Helpers

enum UnifiedUsageFormat {
  private static let beijingZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!

  private static let isoWithFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()

  private static let isoBasic: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
  }()

  private static let beijingMDHM: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = beijingZone
    f.dateFormat = "MM/dd HH:mm"
    return f
  }()

  private static let utcDayParser: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(secondsFromGMT: 0)
    f.dateFormat = "yyyy-MM-dd"
    return f
  }()

  private static let groupingFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.locale = Locale(identifier: "en_US")
    f.numberStyle = .decimal
    f.maximumFractionDigits = 0
    return f
  }()

  static func parseBasicISO(_ text: String) -> Date? { isoBasic.date(from: text) }

  static func parseISO8601(_ text: String?) -> Date? {
    guard let text, !text.isEmpty else { return nil }
    return isoWithFractional.date(from: text) ?? isoBasic.date(from: text)
  }

  // Preserve the source's last successful timestamp. Local re-reading is not
  // verification, and absent/invalid/future timestamps cannot attest freshness.
  static func deepSeekTimestampIsFresh(_ timestamp: String?, now: Date) -> Bool {
    guard let verified = parseISO8601(timestamp) else { return false }
    let age = now.timeIntervalSince(verified)
    return age.isFinite && age >= 0 && age < 600
  }

  static func exactTokens(_ value: Int64?) -> String {
    guard let value, value >= 0 else { return "—" }
    return groupingFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
  }

  /// Localized Chinese compact token format matching `compactTokens.js` (万 / 亿).
  static func compactTokens(_ value: Int64?) -> String {
    guard let value, value >= 0 else { return "—" }
    if value < 10_000 { return exactTokens(value) }
    return formatLocalizedCompact(Double(value))
  }

  private static func formatLocalizedCompact(_ raw: Double) -> String {
    let absVal = abs(raw)
    let units: [(Double, String)] = [(1e4, "万"), (1e8, "亿")]
    var idx = absVal >= 1e8 ? 1 : 0
    func render(_ index: Int) -> (Double, String) {
      let scaled = raw / units[index].0
      let digits = abs(scaled) < 10 ? 2 : 1
      let formatted = String(format: "%.\(digits)f", scaled)
      return (Double(formatted) ?? scaled, formatted)
    }
    var (num, text) = render(idx)
    if abs(num) >= 10_000 && idx < units.count - 1 {
      idx += 1
      (_, text) = render(idx)
    }
    text = trimTrailingZeros(text)
    return text + units[idx].1
  }

  /// Rate formatting matching `dock.js` `formatRate`.
  static func rate(_ value: Double?) -> String {
    guard let value, value.isFinite, value >= 0 else { return "—" }
    if value > 0 && value < 0.1 { return "<0.1" }
    if value > 0 && value < 1 {
      return trimTrailingZeros(String(format: "%.1f", value))
    }
    let rounded = value.rounded()
    if rounded >= 1_000_000_000 {
      return String(format: "%.2fB", rounded / 1_000_000_000)
    }
    if rounded >= 1_000_000 {
      return String(format: "%.1fM", rounded / 1_000_000)
    }
    if rounded >= 1_000 {
      return String(format: "%.1fK", rounded / 1_000)
    }
    return String(format: "%.0f", rounded)
  }

  static func money(_ amount: Double?, currency: String?) -> String {
    guard let amount, amount.isFinite else { return "—" }
    let code = (currency ?? "").uppercased()
    let formatted = String(format: "%.2f", abs(amount))
    let sign = amount < 0 ? "-" : ""
    switch code {
    case "CNY", "RMB", "":
      return "\(sign)¥\(formatted)"
    case "USD":
      return "\(sign)$\(formatted)"
    case "EUR":
      return "\(sign)€\(formatted)"
    default:
      return "\(sign)\(code) \(formatted)"
    }
  }

  static func costPerMillion(_ value: Double?) -> String? {
    guard let value, value.isFinite, value >= 0 else { return nil }
    let text: String
    if value >= 100 {
      text = String(format: "%.0f", value)
    } else if value >= 10 {
      text = trimTrailingZeros(String(format: "%.1f", value))
    } else if value >= 1 {
      text = trimTrailingZeros(String(format: "%.2f", value))
    } else {
      text = trimTrailingZeros(String(format: "%.3f", value))
    }
    return "≈ ¥\(text) / 百万"
  }

  static func resetCountdown(_ date: Date?, now: Date) -> String? {
    guard let date else { return nil }
    let diff = date.timeIntervalSince(now)
    if diff <= 0 { return "已过期" }
    let totalMinutes = max(0, Int((diff / 60.0).rounded()))
    let days = totalMinutes / 1440
    let hours = (totalMinutes % 1440) / 60
    let minutes = totalMinutes % 60
    if days > 0 { return "\(days)d \(hours)h 后重置" }
    if hours > 0 { return "\(hours)h \(minutes)m 后重置" }
    if minutes > 0 { return "\(minutes)m 后重置" }
    return "<1m 后重置"
  }

  static func beijingTime(_ date: Date?) -> String {
    guard let date else { return "到期时间未知" }
    return beijingMDHM.string(from: date)
  }

  static func officialSnapshotStamp(_ verifiedAt: String?) -> String? {
    guard let verified = parseISO8601(verifiedAt) else { return nil }
    return "快照 \(beijingMDHM.string(from: verified)) · 北京时间"
  }

  static func relativeAgo(_ iso: String?, now: Date) -> String? {
    guard let date = parseISO8601(iso) else { return nil }
    let minutes = Int(max(0, now.timeIntervalSince(date) / 60.0).rounded())
    if minutes < 1 { return "刚刚" }
    if minutes < 60 { return "\(minutes) 分钟前" }
    let hours = Int((Double(minutes) / 60.0).rounded())
    if hours < 24 { return "\(hours) 小时前" }
    return "\(Int((Double(hours) / 24.0).rounded())) 天前"
  }

  static func weekBars(end: String?, days: [String: Int64]) -> (bars: [UnifiedWeekDayBar], summary: String)? {
    guard let end, let anchor = utcDayParser.date(from: end) else { return nil }
    var bars: [UnifiedWeekDayBar] = []
    var recordedTotal: Int64? = 0
    var recordedCount = 0
    for offset in stride(from: -6, through: 0, by: 1) {
      let dayDate = anchor.addingTimeInterval(Double(offset) * 86_400)
      let iso = utcDayParser.string(from: dayDate)
      let short = String(iso.suffix(5)).replacingOccurrences(of: "-", with: "/")
      let value = days[iso]
      if let v = value, v >= 0 {
        recordedTotal = recordedTotal.flatMap { total in
          let (sum, overflow) = total.addingReportingOverflow(v)
          return overflow ? nil : sum
        }
        recordedCount += 1
      }
      let tip: String
      if let v = value, v >= 0 {
        if v >= 10_000 {
          tip = "\(iso) · \(compactTokens(v)) (\(exactTokens(v)))"
        } else {
          tip = "\(iso) · \(exactTokens(v))"
        }
      } else {
        tip = "\(iso) · 无记录"
      }
      bars.append(UnifiedWeekDayBar(
        date: iso,
        shortLabel: short,
        tokens: (value != nil && value! >= 0) ? value : nil,
        isToday: iso == end,
        tooltip: tip
      ))
    }
    let summary = recordedCount == 7
      ? (recordedTotal.map { "合计 \(compactTokens($0))" } ?? "合计 —（超出统计范围）")
      : "已记录 \(recordedCount)/7 天"
    return (bars, summary)
  }

  private static func trimTrailingZeros(_ text: String) -> String {
    guard text.contains(".") else { return text }
    var out = text
    while out.last == "0" { out.removeLast() }
    if out.last == "." { out.removeLast() }
    return out
  }
}
