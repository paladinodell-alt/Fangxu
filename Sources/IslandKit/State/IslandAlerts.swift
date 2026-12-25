import Foundation
import SwiftUI
import UserNotifications

// MARK: - Models

public enum IslandAlertSeverity: Int, Comparable, Codable, Hashable, Sendable {
  case warning = 1
  case danger = 2

  public static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  public var label: String {
    switch self {
    case .warning: return "预警"
    case .danger: return "危险"
    }
  }
}

public enum IslandAlertKind: String, CaseIterable, Codable, Hashable, Sendable {
  case systemTemperature
  case systemMemory
  case systemFan
  case systemHealth
  case systemBattery
  case systemDisconnected

  public var priority: Int {
    switch self {
    case .systemTemperature: return 0
    case .systemMemory: return 1
    case .systemFan: return 2
    case .systemHealth: return 3
    case .systemBattery: return 4
    case .systemDisconnected: return 7
    }
  }

  public var symbol: String {
    switch self {
    case .systemTemperature: return "thermometer.high"
    case .systemMemory: return "memorychip"
    case .systemFan: return "fanblades.fill"
    case .systemHealth: return "exclamationmark.triangle.fill"
    case .systemBattery: return "battery.25"
    case .systemDisconnected: return "bolt.slash.fill"
    }
  }

  public var recoveryTitle: String {
    switch self {
    case .systemTemperature: return "系统温度已恢复"
    case .systemMemory: return "内存压力已恢复"
    case .systemFan: return "风扇转速已恢复"
    case .systemHealth: return "系统状态已恢复"
    case .systemBattery: return "本机电量已恢复"
    case .systemDisconnected: return "系统读数已恢复"
    }
  }

  /// Peripheral reconnects notify once (banner/ceremony) when plugged back in.
  public var notifiesOnRecovery: Bool {
    false
  }
}

public struct IslandAlert: Identifiable, Equatable, Codable, Sendable {
  public var id: String { kind.rawValue }
  public let kind: IslandAlertKind
  public var severity: IslandAlertSeverity
  public var title: String
  public var detail: String
  public let startedAt: Date
  public var updatedAt: Date

  public var symbol: String { kind.symbol }

  public init(
    kind: IslandAlertKind,
    severity: IslandAlertSeverity,
    title: String,
    detail: String,
    startedAt: Date,
    updatedAt: Date
  ) {
    self.kind = kind
    self.severity = severity
    self.title = title
    self.detail = detail
    self.startedAt = startedAt
    self.updatedAt = updatedAt
  }
}

public struct IslandAlertRecovery: Identifiable, Equatable, Codable, Sendable {
  public let id: UUID
  public let kind: IslandAlertKind
  public let previousSeverity: IslandAlertSeverity
  public let title: String
  public let detail: String
  public let recoveredAt: Date

  public init(
    id: UUID = UUID(),
    kind: IslandAlertKind,
    previousSeverity: IslandAlertSeverity,
    title: String,
    detail: String,
    recoveredAt: Date
  ) {
    self.id = id
    self.kind = kind
    self.previousSeverity = previousSeverity
    self.title = title
    self.detail = detail
    self.recoveredAt = recoveredAt
  }
}

public struct IslandAlertPreferences: Equatable, Codable, Sendable {
  public var enabled: Bool
  public var muted: Bool
  public var focusMute: Bool
  public var bannerEnabled: Bool

  public init(
    enabled: Bool = true,
    muted: Bool = false,
    focusMute: Bool = false,
    bannerEnabled: Bool = true
  ) {
    self.enabled = enabled
    self.muted = muted
    self.focusMute = focusMute
    self.bannerEnabled = bannerEnabled
  }

  public var isSilenced: Bool {
    !enabled || muted || focusMute
  }

  public var allowsSystemBanner: Bool {
    enabled && bannerEnabled && !muted && !focusMute
  }
}

public enum IslandPowerSource: String, CaseIterable, Sendable {
  case mac
  var title: String {
    "本机"
  }
}

public struct IslandPowerNotice: Equatable, Sendable {
  public enum Kind: String, Sendable { case charging, full, powerConnected, powerDisconnected }
  public let source: IslandPowerSource
  public let kind: Kind
  public let percent: Int?
  public let observedAt: Date
  public var sourceKey: String { "power:" + source.rawValue + ":" + kind.rawValue }
  public var title: String {
    switch kind {
    case .charging: return source.title + "正在充电"
    case .full: return source.title + "充电完成"
    case .powerConnected: return source.title + "已接通电源"
    case .powerDisconnected: return source.title + "已断开电源"
    }
  }
  public var detail: String {
    percent.map { "当前电量 \($0)%" } ?? "电源状态已确认 · 电量暂无读数"
  }
}

public struct IslandAlertEvaluation: Equatable, Sendable {
  public let triggered: [IslandAlert]
  public let escalated: [IslandAlert]
  public let recovered: [IslandAlertRecovery]
  public let active: [IslandAlert]
  public let powerNotices: [IslandPowerNotice]

  public var newlyNotifiable: [IslandAlert] {
    triggered + escalated
  }

  public var systemBannerCandidates: [IslandAlert] {
    newlyNotifiable
  }
}

/// Shared by alert evaluation and dashboard presentation; no supplied percent
/// or severity can substitute for a real hardware maximum.
struct IslandFanScale {
  static func validRPM(_ value: Int?) -> Int? {
    value.flatMap { (0...20_000).contains($0) ? $0 : nil }
  }
  static func ratio(rpm: Int?, maximumRPM: Int?) -> Double? {
    guard let rpm = validRPM(rpm), let maximumRPM, (2...20_000).contains(maximumRPM),
          rpm <= maximumRPM else { return nil }
    return Double(rpm) / Double(maximumRPM)
  }
  static func level(rpm: Int?, maximumRPM: Int?) -> Int {
    guard let rpm = validRPM(rpm) else { return 3 }
    if rpm == 0 { return 0 }
    guard let ratio = ratio(rpm: rpm, maximumRPM: maximumRPM) else { return 3 }
    return ratio > 0.9 ? 2 : ratio >= 0.8 ? 1 : 0
  }
}

// MARK: - Pure State Machine

public struct IslandAlertEngine: Sendable {
  private enum Observation {
    case alert(severity: IslandAlertSeverity, title: String, detail: String)
    case normal(recoveryDetail: String)
    case unavailable
    case ignore
  }

  private enum RawSystemLevel: Int {
    case normal = 0
    case warning = 1
    case danger = 2
    case unavailable = 3
    case disconnected = 4
  }

  private struct PowerObservation: Sendable {
    let charging: Bool?
    let external: Bool?
    let full: Bool
    let percent: Int?
    let at: Date
  }
  private var powerStates: [IslandPowerSource: PowerObservation] = [:]

  /// A queued transition only displays while its corresponding fresh state
  /// remains true; unplugging or a new charge invalidates an older card.
  func isPowerNoticeCurrent(_ key: String, now: Date) -> Bool {
    let parts = key.split(separator: ":")
    guard parts.count == 3, parts[0] == "power",
          let source = IslandPowerSource(rawValue: String(parts[1])),
          let kind = IslandPowerNotice.Kind(rawValue: String(parts[2])),
          let state = powerStates[source], (0...120).contains(now.timeIntervalSince(state.at)) else { return false }
    switch kind {
    case .charging: return state.charging == true
    case .full: return state.full && state.charging == false
    case .powerConnected: return state.external == true
    case .powerDisconnected: return state.external == false
    }
  }

  private mutating func observePower(_ source: IslandPowerSource, _ state: PowerObservation) -> IslandPowerNotice? {
    if let previous = powerStates[source], state.at <= previous.at { return nil }
    let old = powerStates.updateValue(state, forKey: source)
    guard let old, (0...600).contains(state.at.timeIntervalSince(old.at)) else { return nil }
    let kind: IslandPowerNotice.Kind?
    if source == .mac, old.external == true, state.external == false {
      kind = .powerDisconnected
    } else if old.charging == true, state.charging == false, state.full,
              source != .mac || state.external == true {
      kind = .full
    } else if old.charging == false, state.charging == true {
      kind = .charging
    } else if source == .mac, old.external == false, state.external == true {
      kind = .powerConnected
    } else { kind = nil }
    return kind.map { IslandPowerNotice(source: source, kind: $0, percent: state.percent, observedAt: state.at) }
  }

  private mutating func powerNotices(_ data: [String: Any], now: Date) -> [IslandPowerNotice] {
    var notices: [IslandPowerNotice] = []
    if let system = data["system"] as? [String: Any],
       Self.parseBool(system["stale"]) != true, Self.parseBool(system["batteryStale"]) != true,
       !Self.containsAny(system["batteryStatus"] as? String ?? "", markers: ["过期", "上次", "未知", "不可读", "stale", "expired"]),
       let sampledAt = Self.sampleTime(system["batterySampledAt"], now: now, maxAge: 60) {
      let charging = Self.parseBool(system["charging"])
      let external = Self.parseBool(system["externalPowerConnected"])
      let percent = Self.parseBatteryPercent(system["batteryPercent"])
      if charging != nil || external != nil {
        let observation = PowerObservation(charging: charging, external: external,
          full: percent == 100 && external == true && charging == false, percent: percent, at: sampledAt)
        if let notice = observePower(.mac, observation) { notices.append(notice) }
      }
    }
    return notices
  }

  public private(set) var activeMap: [IslandAlertKind: IslandAlert] = [:]
  private var observationTimes: [IslandAlertKind: Date] = [:]

  public init() {}

  public var activeAlerts: [IslandAlert] {
    Self.sorted(Array(activeMap.values))
  }

  public mutating func reset() {
    activeMap.removeAll()
    powerStates.removeAll()
    observationTimes.removeAll()
  }

  public mutating func evaluate(_ data: [String: Any], now: Date = Date()) -> IslandAlertEvaluation {
    let power = powerNotices(data, now: now)
    var observations: [IslandAlertKind: Observation] = [:]
    var observedAt: [IslandAlertKind: Date] = [:]

    if let system = data["system"] as? [String: Any] {
      let sysObs = Self.parseSystem(system, now: now)
      for (kind, obs) in sysObs {
        let stamp: Any?
        switch kind {
        case .systemBattery: stamp = system["batterySampledAt"]
        case .systemTemperature, .systemFan: stamp = system["thermalSampledAt"] ?? system["systemSampledAt"]
        default: stamp = system["systemSampledAt"]
        }
        if let at = Self.sampleTime(stamp, now: now, maxAge: 60) {
          observations[kind] = obs
          observedAt[kind] = at
        }
      }
    }

    var triggered: [IslandAlert] = []
    var escalated: [IslandAlert] = []
    var recovered: [IslandAlertRecovery] = []

    for kind in IslandAlertKind.allCases {
      guard let observation = observations[kind], let sampleAt = observedAt[kind],
            observationTimes[kind].map({ sampleAt > $0 }) ?? true else { continue }
      if case .ignore = observation { continue }
      observationTimes[kind] = sampleAt
      switch observation {
      case .ignore:
        continue
      case .unavailable:
        // A confirmed disconnect invalidates battery evidence, but is not a recovery.
        activeMap.removeValue(forKey: kind)

      case .alert(let severity, let title, let detail):
        if var existing = activeMap[kind] {
          let previousSeverity = existing.severity
          existing.severity = severity
          existing.title = title
          existing.detail = detail
          existing.updatedAt = sampleAt
          activeMap[kind] = existing
          if severity > previousSeverity {
            escalated.append(existing)
          }
        } else {
          let alert = IslandAlert(
            kind: kind,
            severity: severity,
            title: title,
            detail: detail,
            startedAt: now,
            updatedAt: sampleAt
          )
          activeMap[kind] = alert
          triggered.append(alert)
        }

      case .normal(let recoveryDetail):
        if let existing = activeMap.removeValue(forKey: kind) {
          let rec = IslandAlertRecovery(
            kind: kind,
            previousSeverity: existing.severity,
            title: kind.recoveryTitle,
            detail: recoveryDetail,
            recoveredAt: now
          )
          // Ephemeral transition only; resolved alerts do not accumulate as history.
          recovered.append(rec)
        }
      }
    }

    return IslandAlertEvaluation(
      triggered: Self.sorted(triggered),
      escalated: Self.sorted(escalated),
      recovered: recovered,
      active: activeAlerts,
      powerNotices: power
    )
  }

  // MARK: - System Parsing (Aligned with SystemStatusResolver)

  private static func parseSystem(_ system: [String: Any], now: Date) -> [IslandAlertKind: Observation] {
    var result: [IslandAlertKind: Observation] = [:]

    let rawLevel = parseInt(system["level"]).flatMap(RawSystemLevel.init(rawValue:))
    let summary = (system["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let values = system["values"] as? [String: Any] ?? [:]

    result[.systemBattery] = parseSystemBattery(system, now: now)
    guard parseBool(system["stale"]) != true, parseBool(system["systemStale"]) != true,
          sampleTime(system["systemSampledAt"], now: now, maxAge: 60) != nil else { return result }

    // Disconnected handling (level == 4)
    if rawLevel == .disconnected {
      let detail = summary.isEmpty ? "系统传感器连接已断开" : summary
      result[.systemDisconnected] = .alert(severity: .warning, title: "系统传感器断连", detail: detail)
      return result
    }

    // The CPU/GPU trend samples are averages. Only the sensor peak drives alerts.
    let thermalFresh = parseBool(system["thermalStale"]) != true &&
      sampleTime(system["thermalSampledAt"] ?? system["systemSampledAt"], now: now, maxAge: 60) != nil
    let maxTemp = thermalFresh ? parsePositiveDouble(system["peakTemperature"]).flatMap { (10...120).contains($0) ? $0 : nil } : nil
    let memoryPercent = parsePercentDouble(values["memory"])

    // Only a hardware RPM + hardware maximum can support a threshold.
    let fanEvaluation = parseFans(system["fans"])
    var fanLevel = fanEvaluation.level
    if !thermalFresh || (fanLevel == .normal && parseBool(system["fansComplete"]) == false) {
      fanLevel = .unavailable
    }

    // If any valid system reading returned (level 0/1/2 or any valid metric), disconnect recovers
    let hasValidReading =
      rawLevel == .normal || rawLevel == .warning || rawLevel == .danger
      || maxTemp != nil || memoryPercent != nil || fanEvaluation.hasValidReading
    if hasValidReading {
      result[.systemDisconnected] = .normal(recoveryDetail: "系统传感器读数已恢复")
    }

    // activeMap deduplicates constant severity; missing samples do not rearm.
    if let peak = maxTemp {
      result[.systemTemperature] = peak >= 90
        ? .alert(severity: .danger, title: "系统温度过高",
                 detail: String(format: "最高温度 %.1f°C（≥90°C）", peak))
        : .normal(recoveryDetail: "最高温度已回落至 90°C 以下")
    }
    if let memory = memoryPercent {
      result[.systemMemory] = memory >= 90
        ? .alert(severity: .danger, title: "内存占用过高",
                 detail: String(format: "内存占用 %.1f%%（≥90%%）", memory))
        : .normal(recoveryDetail: "内存占用已回落至 90% 以下")
    }

    // Fan observation
    switch fanLevel {
    case .danger:
      let detail = fanEvaluation.detail ?? (summary.isEmpty ? "风扇转速过高" : summary)
      result[.systemFan] = .alert(severity: .danger, title: "风扇转速过高", detail: detail)
    case .warning:
      let detail = fanEvaluation.detail ?? (summary.isEmpty ? "风扇转速偏高" : summary)
      result[.systemFan] = .alert(severity: .warning, title: "风扇转速偏高", detail: detail)
    case .normal:
      let detail = fanEvaluation.recoveryDetail ?? "风扇转速恢复正常"
      result[.systemFan] = .normal(recoveryDetail: detail)
    case .unavailable, .disconnected:
      result[.systemFan] = .ignore
    }

    // healthLevel is derived from the same three metrics, not a fourth alert.
    // A legacy summary or pressure change must never bypass numeric thresholds.
    return result
  }

  private static func parseSystemBattery(_ system: [String: Any], now: Date) -> Observation {
    if parseBool(system["batteryStale"]) == true || parseBool(system["stale"]) == true {
      return .ignore
    }
    if sampleTime(system["batterySampledAt"], now: now, maxAge: 60) == nil {
      return .ignore
    }
    if let statusText = system["batteryStatus"] as? String,
       containsAny(statusText, markers: ["过期", "上次", "未知", "不可读", "stale", "expired"]) {
      return .ignore
    }

    let batteryPercent = parseBatteryPercent(system["batteryPercent"])
    let isCharging = parseBool(system["charging"])
    let isExternalPower = parseBool(system["externalPowerConnected"])

    if isCharging == true {
      let detail = batteryPercent.map { "本机正在充电（\($0)%）" } ?? "本机正在充电"
      return .normal(recoveryDetail: detail)
    }
    if isExternalPower == true {
      let detail = batteryPercent.map { "本机已接通电源（\($0)%）" } ?? "本机已接通电源"
      return .normal(recoveryDetail: detail)
    }

    guard let percent = batteryPercent else {
      return .ignore
    }

    // A low percent is not evidence that mains is disconnected.
    if percent <= 20 && isExternalPower != false { return .ignore }
    if percent <= 10 {
      return .alert(
        severity: .danger,
        title: "本机电量极低",
        detail: "当前电量 \(percent)%（≤10%），请尽快连接电源"
      )
    } else if percent <= 20 {
      return .alert(
        severity: .warning,
        title: "本机电量偏低",
        detail: "当前电量 \(percent)%（≤20%），建议连接电源"
      )
    } else {
      return .normal(recoveryDetail: "本机电量已回升至 \(percent)%")
    }
  }

  private static func parseFans(_ raw: Any?) -> (level: RawSystemLevel, detail: String?, recoveryDetail: String?, hasValidReading: Bool) {
    guard let fans = raw as? [[String: Any]], !fans.isEmpty else {
      return (.unavailable, nil, nil, false)
    }

    var worst: RawSystemLevel = .unavailable
    var worstRPM: Int?
    var worstPercent: Int?
    var maxRPM: Int?
    var hasValid = false
    var hasUnknown = false

    for fan in fans {
      let rpm = IslandFanScale.validRPM(parseInt(fan["rpm"]))
      let maximum = parseInt(fan["maximumRPM"])
      let percent = IslandFanScale.ratio(rpm: rpm, maximumRPM: maximum).map { Int(($0 * 100).rounded()) }
      let level = RawSystemLevel(rawValue: IslandFanScale.level(rpm: rpm, maximumRPM: maximum)) ?? .unavailable
      if rpm != nil { hasValid = true }
      if level == .unavailable { hasUnknown = true }

      if let rpm {
        maxRPM = max(maxRPM ?? 0, rpm)
      }

      if level == .danger || level == .warning {
        if worst == .unavailable || worst == .normal || level.rawValue > worst.rawValue {
          worst = level
          worstRPM = rpm
          worstPercent = percent
        }
      } else if level == .normal, worst == .unavailable {
        worst = .normal
      }
    }

    if worst == .normal && hasUnknown { worst = .unavailable }

    var detail: String?
    if worst == .danger || worst == .warning {
      var parts: [String] = []
      if let worstRPM { parts.append("\(worstRPM.formatted()) RPM") }
      if let worstPercent { parts.append("\(worstPercent)%") }
      if !parts.isEmpty { detail = parts.joined(separator: " · ") }
    }

    let recoveryDetail = maxRPM.map { $0 == 0 ? "风扇已停转" : "当前 \($0.formatted()) RPM" }
    return (worst, detail, recoveryDetail, hasValid)
  }

  // MARK: - Strict Parsing Helpers (Never Coerce Invalid Data to 0)

  private static func parseBatteryPercentage(from text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let percentIndex = trimmed.firstIndex(of: "%") else { return nil }

    // Walk backwards from '%' skipping optional spaces to collect ASCII digits
    var cursor = percentIndex
    while cursor > trimmed.startIndex {
      let prev = trimmed.index(before: cursor)
      if trimmed[prev] == " " { cursor = prev } else { break }
    }

    var digitStart = cursor
    while digitStart > trimmed.startIndex {
      let prev = trimmed.index(before: digitStart)
      let ch = trimmed[prev]
      if ch >= "0" && ch <= "9" {
        digitStart = prev
      } else {
        break
      }
    }

    guard digitStart < cursor else { return nil }

    // Reject negative numbers or decimals like "-5%" or "12.5%"
    if digitStart > trimmed.startIndex {
      let beforeDigit = trimmed[trimmed.index(before: digitStart)]
      if beforeDigit == "-" || beforeDigit == "." { return nil }
    }

    let numberStr = String(trimmed[digitStart..<cursor])
    guard let value = Int(numberStr), (0...100).contains(value) else { return nil }
    return value
  }

  private static func containsAny(_ text: String, markers: [String]) -> Bool {
    let lower = text.lowercased()
    return markers.contains { lower.contains($0.lowercased()) }
  }

  private static func extractStringArray(_ raw: Any?) -> [String]? {
    if let strings = raw as? [String] { return strings }
    if let anyArray = raw as? [Any] {
      let mapped = anyArray.compactMap { $0 as? String }
      return mapped.isEmpty ? nil : mapped
    }
    return nil
  }

  private static func isBoolean(_ raw: Any) -> Bool {
    if let num = raw as? NSNumber {
      return CFGetTypeID(num) == CFBooleanGetTypeID()
    }
    return raw is Bool
  }

  /// Legacy isolated callers may omit timestamps; production always supplies them.
  /// A present but invalid/missing/future timestamp never becomes a new sample.
  private static func sampleTime(_ raw: Any?, now: Date, maxAge: TimeInterval) -> Date? {
    guard let raw else { return nil }
    guard let stamp = parseFiniteDouble(raw), (0...maxAge).contains(now.timeIntervalSince1970 - stamp) else { return nil }
    return Date(timeIntervalSince1970: stamp)
  }

  private static func parseFiniteDouble(_ raw: Any?) -> Double? {
    guard let raw, !(raw is NSNull), !isBoolean(raw) else { return nil }
    if let value = raw as? Double { return value.isFinite ? value : nil }
    if let value = raw as? Float {
      let d = Double(value)
      return d.isFinite ? d : nil
    }
    if let value = raw as? Int { return Double(value) }
    if let value = raw as? Int64 { return Double(value) }
    if let value = raw as? UInt64 { return Double(value) }
    if let num = raw as? NSNumber {
      let d = num.doubleValue
      return d.isFinite ? d : nil
    }
    return nil
  }

  private static func parsePositiveDouble(_ raw: Any?) -> Double? {
    guard let value = parseFiniteDouble(raw), value > 0 else { return nil }
    return value
  }

  private static func parsePercentDouble(_ raw: Any?) -> Double? {
    guard let value = parseFiniteDouble(raw), value >= 0, value <= 100 else { return nil }
    return value
  }

  private static func parseBatteryPercent(_ raw: Any?) -> Int? {
    guard let value = parsePercentDouble(raw) else { return nil }
    let rounded = Int(value.rounded())
    return (0...100).contains(rounded) ? rounded : nil
  }

  private static func parseBool(_ raw: Any?) -> Bool? {
    guard let raw, !(raw is NSNull) else { return nil }
    if let num = raw as? NSNumber {
      return CFGetTypeID(num) == CFBooleanGetTypeID() ? num.boolValue : nil
    }
    return raw as? Bool
  }

  private static func parseInt(_ raw: Any?) -> Int? {
    guard let raw, !(raw is NSNull), !isBoolean(raw) else { return nil }
    if let value = raw as? Int { return value }
    if let value = raw as? Int64 { return Int(exactly: value) }
    if let value = raw as? UInt64 { return Int(exactly: value) }
    if let num = raw as? NSNumber {
      let d = num.doubleValue
      guard d.isFinite, d.rounded() == d else { return nil }
      return Int(exactly: d)
    }
    return nil
  }

  private static func sorted(_ alerts: [IslandAlert]) -> [IslandAlert] {
    alerts.sorted { lhs, rhs in
      if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
      if lhs.kind.priority != rhs.kind.priority { return lhs.kind.priority < rhs.kind.priority }
      return lhs.startedAt < rhs.startedAt
    }
  }
}

// MARK: - Observable Alert Center

public final class IslandAlertCenter: ObservableObject {
  public static let shared = IslandAlertCenter()

  private enum Keys {
    static let enabled = "island.alerts.enabled"
    static let muted = "island.alerts.muted"
    static let focusMute = "island.alerts.focusMute"
    static let bannerEnabled = "island.alerts.bannerEnabled"
  }

  @Published public private(set) var activeAlerts: [IslandAlert] = []
  @Published public private(set) var preferences: IslandAlertPreferences
  @Published public private(set) var lastUpdatedAt: Date?

  private var engine = IslandAlertEngine()
  // The current-state list remains immediate. Only interruptive Mac health
  // notifications are rate-limited, across recoveries and new threshold crossings.
  private var lastHealthDelivery: [IslandAlertKind: (at: Date, severity: IslandAlertSeverity)] = [:]
  private static let healthReminderInterval: TimeInterval = 600

  private func permitsHealthDelivery(_ alert: IslandAlert, now: Date) -> Bool {
    switch alert.kind {
    case .systemTemperature, .systemMemory, .systemFan, .systemHealth, .systemDisconnected:
      if let previous = lastHealthDelivery[alert.kind],
         now.timeIntervalSince(previous.at) < Self.healthReminderInterval,
         alert.severity <= previous.severity { return false }
      lastHealthDelivery[alert.kind] = (now, alert.severity)
      return true
    default:
      // Battery and physical connection events keep their own existing semantics.
      return true
    }
  }
  private let defaults: UserDefaults
  private let nowProvider: () -> Date
  private let bannerDeliverer: (IslandAlert) -> Void
  private let recoveryBannerDeliverer: (IslandAlertRecovery) -> Void
  private let powerBannerDeliverer: (IslandPowerNotice) -> Void
  // Global scene muting affects delivery, never observation or active alerts.
  var isBannerQuietSuppressed: () -> Bool = { false }
  public var onActiveAlertsChanged: (([IslandAlert]) -> Void)?
  public var onCeremonyAlert: ((IslandAlert) -> Void)?
  public var onCeremonyRecovery: ((IslandAlertRecovery) -> Void)?
  public var onPowerNotice: ((IslandPowerNotice) -> Void)?

  public init(
    defaults: UserDefaults = .standard,
    nowProvider: @escaping () -> Date = Date.init,
    bannerDeliverer: ((IslandAlert) -> Void)? = nil,
    recoveryBannerDeliverer: ((IslandAlertRecovery) -> Void)? = nil,
    powerBannerDeliverer: ((IslandPowerNotice) -> Void)? = nil
  ) {
    self.defaults = defaults
    self.nowProvider = nowProvider
    self.preferences = Self.loadPreferences(from: defaults)
    self.bannerDeliverer = bannerDeliverer ?? Self.postSystemBanner
    self.recoveryBannerDeliverer = recoveryBannerDeliverer ?? Self.postRecoveryBanner
    // Injected alert banner delivery identifies an isolated test center; never
    // send real power banners from a synthetic test unless explicitly provided.
    self.powerBannerDeliverer = powerBannerDeliverer ?? (bannerDeliverer == nil ? Self.postPowerBanner : { _ in })
  }

  public var primaryAlert: IslandAlert? {
    activeAlerts.first
  }

  /// Synchronous main-thread entry point receiving the host snapshot.
  public func ingest(_ data: [String: Any]) {
    let now = nowProvider()
    let evaluation = engine.evaluate(data, now: now)
    activeAlerts = evaluation.active
    lastUpdatedAt = now
    onActiveAlertsChanged?(activeAlerts)

    // First danger, or a true increase in severity, must not be delayed.
    // Suppressed notifications never suppress or delay the active status above.
    let notifiable = preferences.enabled
      ? evaluation.newlyNotifiable.filter { permitsHealthDelivery($0, now: now) }
      : []
    if preferences.enabled {
      for power in evaluation.powerNotices { onPowerNotice?(power) }
      for alert in notifiable {
        onCeremonyAlert?(alert)
      }
      for recovery in evaluation.recovered where recovery.kind.notifiesOnRecovery {
        onCeremonyRecovery?(recovery)
      }
    }

    guard preferences.allowsSystemBanner, !isBannerQuietSuppressed() else { return }
    for power in evaluation.powerNotices { powerBannerDeliverer(power) }
    for alert in notifiable {
      bannerDeliverer(alert)
    }
    for recovery in evaluation.recovered where recovery.kind.notifiesOnRecovery {
      recoveryBannerDeliverer(recovery)
    }
  }

  public func setEnabled(_ enabled: Bool) {
    preferences.enabled = enabled
    defaults.set(enabled, forKey: Keys.enabled)
  }

  public func setMuted(_ muted: Bool) {
    preferences.muted = muted
    defaults.set(muted, forKey: Keys.muted)
  }

  public func setFocusMute(_ focusMute: Bool) {
    preferences.focusMute = focusMute
    defaults.set(focusMute, forKey: Keys.focusMute)
  }

  public func setBannerEnabled(_ bannerEnabled: Bool) {
    preferences.bannerEnabled = bannerEnabled
    defaults.set(bannerEnabled, forKey: Keys.bannerEnabled)
  }

  public func reset() {
    engine.reset()
    lastHealthDelivery.removeAll()
    activeAlerts = []
    lastUpdatedAt = nil
  }

  private static func loadPreferences(from defaults: UserDefaults) -> IslandAlertPreferences {
    let enabled = defaults.object(forKey: Keys.enabled) == nil ? true : defaults.bool(forKey: Keys.enabled)
    let muted = defaults.bool(forKey: Keys.muted)
    let focusMute = defaults.bool(forKey: Keys.focusMute)
    let bannerEnabled = defaults.object(forKey: Keys.bannerEnabled) == nil ? true : defaults.bool(forKey: Keys.bannerEnabled)
    return IslandAlertPreferences(
      enabled: enabled,
      muted: muted,
      focusMute: focusMute,
      bannerEnabled: bannerEnabled
    )
  }

  func isPowerNoticeCurrent(_ key: String, now: Date = Date()) -> Bool {
    engine.isPowerNoticeCurrent(key, now: now)
  }

  private static func postPowerBanner(_ notice: IslandPowerNotice) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = notice.title
    content.body = notice.detail
    // The dedicated ceremony owns the audio; system banners are visual only.
    let request = UNNotificationRequest(identifier: "island-power-" + notice.source.rawValue + "-" + notice.kind.rawValue,
                                        content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }

  private static func postSystemBanner(_ alert: IslandAlert) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = alert.title
    content.body = alert.detail
    let identifier = "island-alert-\(alert.kind.rawValue)-\(alert.severity.rawValue)"
    let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }

  private static func postRecoveryBanner(_ recovery: IslandAlertRecovery) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = recovery.title
    content.body = recovery.detail
    let identifier = "island-recovery-\(recovery.kind.rawValue)"
    let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }
}

// MARK: - Expanded "More" Alert List (Notch Dark Style)

public struct IslandAlertList: View {
  @ObservedObject private var center: IslandAlertCenter
  private let showsPreferences: Bool
  private let normalStatusKnown: Bool

  public init(center: IslandAlertCenter = .shared, showsPreferences: Bool = true, normalStatusKnown: Bool = true) {
    self.center = center
    self.showsPreferences = showsPreferences
    self.normalStatusKnown = normalStatusKnown
  }

  private var timeFormatter: DateFormatter {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      header
      if showsPreferences { preferenceBar }

      if !center.preferences.enabled {
        HStack(spacing: 6) {
          Image(systemName: "bell.slash")
            .foregroundStyle(.secondary)
          Text("状态提醒已关闭")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
      } else {
        activeSection
      }
    }
    .padding(12)
    .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
    .overlay(
      RoundedRectangle(cornerRadius: 13)
        .stroke(Color.white.opacity(0.08), lineWidth: 1)
    )
    .environment(\.colorScheme, .dark)
    .foregroundStyle(.white)
  }

  private var header: some View {
    HStack(spacing: 6) {
      Image(systemName: center.activeAlerts.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(headerAccent)
      Text("状态提醒")
        .font(.system(size: 12, weight: .semibold))
      if !center.activeAlerts.isEmpty && center.preferences.enabled {
        Text("\(center.activeAlerts.count)")
          .font(.system(size: 10, weight: .bold))
          .monospacedDigit()
          .padding(.horizontal, 6)
          .padding(.vertical, 1)
          .background(headerAccent.opacity(0.22), in: Capsule())
          .foregroundStyle(headerAccent)
      }
      Spacer()
      if center.preferences.focusMute {
        statusTag("专注静音", color: .indigo)
      } else if center.preferences.muted {
        statusTag("已静音", color: .secondary)
      }
    }
  }

  private var headerAccent: Color {
    guard center.preferences.enabled else { return .secondary }
    if center.activeAlerts.contains(where: { $0.severity == .danger }) { return .red }
    if !center.activeAlerts.isEmpty { return .orange }
    return .green
  }

  private var preferenceBar: some View {
    HStack(spacing: 6) {
      toggleChip(
        title: center.preferences.enabled ? "提醒开" : "提醒关",
        symbol: center.preferences.enabled ? "bell.fill" : "bell.slash.fill",
        active: center.preferences.enabled,
        tint: .cyan
      ) {
        center.setEnabled(!center.preferences.enabled)
      }
      toggleChip(
        title: "静音",
        symbol: center.preferences.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
        active: center.preferences.muted,
        tint: .orange
      ) {
        center.setMuted(!center.preferences.muted)
      }
      toggleChip(
        title: "专注静音",
        symbol: center.preferences.focusMute ? "moon.fill" : "moon",
        active: center.preferences.focusMute,
        tint: .indigo
      ) {
        center.setFocusMute(!center.preferences.focusMute)
      }
      Spacer(minLength: 0)
    }
  }

  private var activeSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      if center.activeAlerts.isEmpty {
        HStack(spacing: 6) {
          Image(systemName: normalStatusKnown ? "checkmark.circle.fill" : "ellipsis.circle")
            .font(.system(size: 11))
            .foregroundStyle(normalStatusKnown ? Color.green : Color.secondary)
          Text(normalStatusKnown ? "系统当前无异常" : "等待有效状态读数")
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.76))
        }
        .padding(.vertical, 4)
      } else {
        ForEach(center.activeAlerts) { alert in
          alertRow(alert)
        }
      }
    }
  }

  private func alertRow(_ alert: IslandAlert) -> some View {
    let tint: Color = alert.severity == .danger ? .red : .orange
    return HStack(alignment: .top, spacing: 8) {
      Image(systemName: alert.symbol)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(tint)
        .frame(width: 16, height: 16)
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(alert.title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
          Text(alert.severity.label)
            .font(.system(size: 9.5, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.2), in: Capsule())
            .foregroundStyle(tint)
          Spacer()
          Text(timeFormatter.string(from: alert.updatedAt))
            .font(.system(size: 9.5))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.45))
        }
        Text(alert.detail)
          .font(.system(size: 10.5))
          .foregroundStyle(.white.opacity(0.75))
          .lineLimit(2)
      }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 7)
    .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .stroke(tint.opacity(0.32), lineWidth: 1)
    )
  }

  private func toggleChip(
    title: String,
    symbol: String,
    active: Bool,
    tint: Color,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .font(.system(size: 9.5, weight: .semibold))
        Text(title)
          .font(.system(size: 10, weight: .medium))
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(
        active ? tint.opacity(0.22) : Color.white.opacity(0.06),
        in: Capsule()
      )
      .overlay(
        Capsule().stroke(active ? tint.opacity(0.45) : Color.white.opacity(0.1), lineWidth: 1)
      )
      .foregroundStyle(active ? .white : .white.opacity(0.68))
    }
    .buttonStyle(.plain)
  }

  private func statusTag(_ text: String, color: Color) -> some View {
    Text(text)
      .font(.system(size: 9.5, weight: .medium))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.2), in: Capsule())
      .foregroundStyle(.white.opacity(0.85))
  }
}
