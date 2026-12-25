import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - State & Models

final class CeremonyState: ObservableObject {
  @Published var payload: CeremonyPayload?
}

enum CeremonyKind: String {
  case refill
  case cardArrival
  case cardExpiry
  case warn
  case systemWarning
  case systemDanger
  case systemRecovery
  case systemInfo
  case noteReminder

  static func parse(_ raw: String) -> CeremonyKind {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let exact = CeremonyKind(rawValue: trimmed) { return exact }
    switch trimmed.lowercased() {
    case "refill", "refreshed", "quota_refill":
      return .refill
    case "cardarrival", "card_arrival", "arrival", "card":
      return .cardArrival
    case "cardexpiry", "card_expiry", "expiry":
      return .cardExpiry
    case "warn", "warning", "quota_warn":
      return .warn
    case "systemwarning", "system_warning", "alert_warning":
      return .systemWarning
    case "systemdanger", "system_danger", "danger", "critical", "alert_danger":
      return .systemDanger
    case "systemrecovery", "system_recovery", "recovery":
      return .systemRecovery
    default:
      return .warn
    }
  }

  var usesFlipCard: Bool {
    switch self {
    case .cardArrival:
      return true
    case .refill, .cardExpiry, .warn, .systemWarning, .systemDanger, .systemRecovery, .systemInfo, .noteReminder:
      return false
    }
  }

  var isSystemAlert: Bool {
    self == .systemWarning || self == .systemDanger || self == .systemRecovery || self == .systemInfo
  }
}

struct CeremonyScreenMetrics: Equatable {
  let cutoutWidth: CGFloat
  let notchHeight: CGFloat
  let canvasWidth: CGFloat
  let canvasHeight: CGFloat

  var hasHardwareNotch: Bool { cutoutWidth > 1 }

  static func resolve(for screen: NSScreen?) -> CeremonyScreenMetrics {
    guard let screen else {
      return CeremonyScreenMetrics(
        cutoutWidth: 0, notchHeight: 30, canvasWidth: 680, canvasHeight: 580)
    }
    let geometry = IslandGeometry.resolve(screen, verbose: false, usage: false, count: 0)
    // Negative manual offsets may shrink the normal strip, but the reminder
    // must never place text over the physical camera cutout.
    let physicalGap: CGFloat
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
       screen.safeAreaInsets.top > 0 {
      physicalGap = max(0, right.minX - left.maxX)
    } else { physicalGap = 0 }
    return CeremonyScreenMetrics(
      cutoutWidth: max(geometry.cutout, physicalGap),
      notchHeight: max(geometry.height, screen.safeAreaInsets.top),
      canvasWidth: min(680, screen.frame.width),
      canvasHeight: min(580, screen.frame.height)
    )
  }
}

struct CeremonyPayload: Identifiable {
  let id: UUID
  let kind: CeremonyKind
  let title: String
  let detail: String
  let provider: String
  let count: Int
  let expiry: Date?
  let startedAt: Date
  var metrics: CeremonyScreenMetrics
  var reduceMotion: Bool

  var totalDuration: TimeInterval { 5.5 }

  var accessibilitySummary: String {
    switch kind {
    case .refill:
      let label = title.isEmpty ? "额度恢复" : title
      let window = detail.isEmpty ? "5h" : detail
      return "\(provider) \(label) \(window)"
    case .cardArrival:
      return "\(provider) 重置卡已到账，共 \(count) 张"
    case .cardExpiry:
      let right = CeremonyText.expiryCountdownText(expiry: expiry, fallbackDetail: detail)
      return "\(provider) 重置卡即将过期，\(right)"
    case .warn:
      let label = title.isEmpty ? "用量预警" : title
      let right = detail.isEmpty ? "即将耗尽" : detail
      return "\(provider) \(label) \(right)"
    case .systemWarning:
      let label = title.isEmpty ? "系统预警" : title
      return detail.isEmpty ? label : "\(label)，\(detail)"
    case .systemDanger:
      let label = title.isEmpty ? "系统危险" : title
      return detail.isEmpty ? label : "\(label)，\(detail)"
    case .systemRecovery:
      let label = title.isEmpty ? "设备已连接" : title
      return detail.isEmpty ? label : "\(label)，\(detail)"
    case .systemInfo, .noteReminder:
      return detail.isEmpty ? title : "\(title)，\(detail)"
    }
  }
}

// MARK: - Text, Formatting & Device Icon Helpers

enum CeremonyText {
  static func sanitizeProvider(_ raw: String) -> String {
    switch raw.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() {
    case "codex", "openai": return "Codex"
    case "antigravity", "反重力": return "Antigravity"
    case "claude", "claude/gpt": return "Claude/GPT"
    case "gemini": return "Gemini"
    case "dsh", "deepseek", "deepseek harness": return "DeepSeek"
    case "system", "系统": return "系统"
    case "notes", "便签": return "便签"
    default: return "方序"
    }
  }

  static func sanitizeText(_ raw: String) -> String {
    raw.trimmingCharacters(in:.whitespacesAndNewlines)
  }

  static func expiryDateText(expiry: Date?, fallbackDetail: String) -> String {
    if let expiry {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "zh_CN")
      formatter.dateFormat = "M月d日"
      return "\(formatter.string(from: expiry)) 到期"
    }
    if !fallbackDetail.isEmpty {
      return fallbackDetail
    }
    return "到期时间未知"
  }

  static func expiryCountdownText(expiry: Date?, fallbackDetail: String) -> String {
    if !fallbackDetail.isEmpty {
      return fallbackDetail
    }
    guard let expiry else { return "到期时间未知" }
    let seconds = expiry.timeIntervalSinceNow
    if seconds <= 0 { return "即将过期" }
    let hours = Int(ceil(seconds / 3600.0))
    if hours >= 48 {
      let days = Int(ceil(seconds / 86400.0))
      return "\(days) 天后过期"
    }
    if hours >= 1 {
      return "\(hours) 小时后过期"
    }
    let minutes = max(1, Int(ceil(seconds / 60.0)))
    return "\(minutes) 分钟后过期"
  }

  static func systemSymbol(provider: String, title: String, detail: String, isDanger: Bool) -> String
  {
    let combined = "\(provider) \(title) \(detail)".lowercased()
    if combined.contains("温度") || combined.contains("高温") || combined.contains("过热")
      || combined.contains("thermal") || combined.contains("temp") || combined.contains("°c")
      || combined.contains("℃") || combined.contains("cpu") || combined.contains("gpu")
    {
      return "thermometer.high"
    }
    if combined.contains("内存") || combined.contains("memory") || combined.contains("ram") {
      return "memorychip"
    }
    if combined.contains("风扇") || combined.contains("转速") || combined.contains("fan")
      || combined.contains("rpm")
    {
      return "fanblades.fill"
    }
    if combined.contains("键盘") || combined.contains("keyboard") || combined.contains("x100") {
      if combined.contains("断连") || combined.contains("断开") || combined.contains("离线")
        || combined.contains("未连接") || combined.contains("disconnect")
      {
        return "keyboard"
      }
      return "keyboard.badge.ellipsis"
    }
    if combined.contains("鼠标") || combined.contains("mouse") {
      if combined.contains("断连") || combined.contains("断开") || combined.contains("离线")
        || combined.contains("未连接") || combined.contains("disconnect")
      {
        return "computermouse"
      }
      return "computermouse.fill"
    }
    if combined.contains("耳机") || combined.contains("airpods") || combined.contains("headphone") {
      return "headphones"
    }
    if combined.contains("磁盘") || combined.contains("硬盘") || combined.contains("存储")
      || combined.contains("disk") || combined.contains("ssd") || combined.contains("storage")
    {
      return "internaldrive.fill"
    }
    if combined.contains("网络") || combined.contains("wifi") || combined.contains("wi-fi") {
      return "wifi.exclamationmark"
    }
    if combined.contains("电量") || combined.contains("低电") || combined.contains("电池")
      || combined.contains("battery") || combined.contains("充电")
    {
      return "battery.25"
    }
    if combined.contains("断连") || combined.contains("断开") || combined.contains("离线")
      || combined.contains("失联") || combined.contains("读数") || combined.contains("未连接")
      || combined.contains("disconnect") || combined.contains("offline")
    {
      return "bolt.slash.fill"
    }
    return isDanger ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
  }


  static func systemHeadline(provider: String, title: String, detail: String, isDanger: Bool)
    -> String
  {
    let cleaned = title
      .replacingOccurrences(of: "已到账", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleaned.isEmpty {
      return cleaned
    }
    let trimmedProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedProvider.isEmpty && trimmedProvider.lowercased() != "codex" {
      return isDanger ? "\(trimmedProvider)危险" : "\(trimmedProvider)预警"
    }
    return isDanger ? "系统危险" : "系统预警"
  }

  static func systemMetricText(provider: String, title: String, detail: String, isDanger: Bool)
    -> String
  {
    let combined = "\(provider) \(title) \(detail)".lowercased()
    let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)

    // Temperature: e.g. "当前最高温度 92°C（>90°C）" -> "最高温度 92°C"
    if combined.contains("温度") || combined.contains("高温") || combined.contains("过热")
      || combined.contains("°c") || combined.contains("℃") || combined.contains("temp")
    {
      if let temp = extractTemperature(from: stripTrailingClause(trimmedDetail)) {
        return "最高温度 \(temp)"
      }
    }

    // Battery: e.g. "当前电量 18%（≤20%），建议准备充电" -> "剩余电量 18%"
    if combined.contains("电量") || combined.contains("低电") || combined.contains("电池")
      || combined.contains("battery")
    {
      if let pct = extractPercent(from: stripTrailingClause(trimmedDetail)) {
        return "剩余电量 \(pct)"
      }
    }

    // Memory: e.g. "占用 93% · 压力很高" -> "内存占用 93%"
    if combined.contains("内存") || combined.contains("memory") || combined.contains("ram") {
      if let pct = extractPercent(from: stripTrailingClause(trimmedDetail)) {
        return "内存占用 \(pct)"
      }
      if trimmedDetail.contains("压力很高") {
        return "压力很高"
      }
      if trimmedDetail.contains("压力升高") {
        return "压力升高"
      }
    }

    // Fan: e.g. "6,800 RPM · 91%" -> "6,800 RPM" or "转速 85%"
    if combined.contains("风扇") || combined.contains("转速") || combined.contains("fan")
      || combined.contains("rpm")
    {
      if let rpm = extractRPM(from: trimmedDetail) {
        return rpm
      }
      if let pct = extractPercent(from: stripTrailingClause(trimmedDetail)) {
        return "转速 \(pct)"
      }
    }

    // Disconnected
    if combined.contains("断连") || combined.contains("断开") || combined.contains("离线")
      || combined.contains("未连接") || combined.contains("disconnect") || combined.contains("offline")
    {
      if combined.contains("传感器") {
        return "连接已断开"
      }
      return "当前未连接"
    }

    // Generic concise fallback from detail (strip threshold parens & trailing advice)
    if !trimmedDetail.isEmpty {
      let compact = stripTrailingClause(trimmedDetail)
      if !compact.isEmpty {
        return compact
      }
    }
    return isDanger ? "状态危险" : "请关注"
  }

  struct WarnDisplay {
    let text: String
    let progress: Double?
  }

  static func parseWarnDetail(_ detail: String) -> WarnDisplay {
    let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return WarnDisplay(text: "—", progress: nil)
    }
    if let pctString = extractPercent(from: trimmed),
      let pctValue = Double(pctString.dropLast()), pctValue.isFinite, (0...100).contains(pctValue)
    {
      let fraction = CeremonyMath.clamp01(pctValue / 100.0)
      let stripped = trimmed
        .replacingOccurrences(of: "已用", with: " ")
        .split(whereSeparator: { $0.isWhitespace })
        .joined(separator: " ")
        .replacingOccurrences(of: " %", with: "%")
      let displayText = stripped.isEmpty ? pctString : stripped
      return WarnDisplay(text: displayText, progress: fraction)
    }
    return WarnDisplay(text: trimmed, progress: nil)
  }

  private static func stripTrailingClause(_ text: String) -> String {
    var result = text
    for separator in ["（", "(", "，", ",", "。"] {
      if let range = result.range(of: separator) {
        result = String(result[..<range.lowerBound])
      }
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func extractPercent(from text: String) -> String? {
    guard let pctIdx = text.firstIndex(of: "%") else { return nil }
    var cursor = pctIdx
    while cursor > text.startIndex {
      let prev = text.index(before: cursor)
      if text[prev] == " " { cursor = prev } else { break }
    }
    var start = cursor
    while start > text.startIndex {
      let prev = text.index(before: start)
      let ch = text[prev]
      if (ch >= "0" && ch <= "9") || ch == "." {
        start = prev
      } else {
        break
      }
    }
    guard start < cursor, let value = Double(text[start..<cursor]), value.isFinite,
          (0...100).contains(value), start == text.startIndex || !"-+≤≥<>".contains(text[text.index(before: start)]) else { return nil }
    return "\(text[start..<cursor])%"
  }

  private static func extractTemperature(from text: String) -> String? {
    let unitRange = text.range(of: "°C", options: [.caseInsensitive])
      ?? text.range(of: "℃")
    guard let unitRange else { return nil }
    var cursor = unitRange.lowerBound
    while cursor > text.startIndex {
      let prev = text.index(before: cursor)
      if text[prev] == " " { cursor = prev } else { break }
    }
    var start = cursor
    while start > text.startIndex {
      let prev = text.index(before: start)
      let ch = text[prev]
      if (ch >= "0" && ch <= "9") || ch == "." {
        start = prev
      } else {
        break
      }
    }
    guard start < cursor, let value = Double(text[start..<cursor]), value.isFinite,
          start == text.startIndex || !"-+≤≥<>".contains(text[text.index(before: start)]) else { return nil }
    return "\(text[start..<cursor])°C"
  }

  private static func extractRPM(from text: String) -> String? {
    guard let rpmRange = text.range(of: "RPM", options: [.caseInsensitive]) else { return nil }
    var cursor = rpmRange.lowerBound
    while cursor > text.startIndex {
      let prev = text.index(before: cursor)
      if text[prev] == " " { cursor = prev } else { break }
    }
    var start = cursor
    while start > text.startIndex {
      let prev = text.index(before: start)
      let ch = text[prev]
      if (ch >= "0" && ch <= "9") || ch == "," {
        start = prev
      } else {
        break
      }
    }
    guard start < cursor else { return nil }
    return "\(text[start..<cursor]) RPM"
  }
}
