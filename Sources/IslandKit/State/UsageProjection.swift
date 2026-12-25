import Foundation
import SwiftUI

// MARK: - Strict Snapshot Projection (Aligned with nexus-host.cjs + dock.js + deepseek-usage.cjs)

enum UnifiedUsageProjection: SnapshotFields {
  static let unattributedKey = "__unattributed"
  static func checkedSum<S: Sequence>(_ values: S) -> Int64? where S.Element == Int64 {
    var total: Int64 = 0
    for value in values {
      guard value >= 0 else { return nil }
      let (next, overflow) = total.addingReportingOverflow(value)
      guard !overflow else { return nil }
      total = next
    }
    return total
  }

  // Strict scalar readers (never coerce Bool/NSNull/NaN/negative to 0)

  private static func double(_ dict: [String: Any]?, _ key: String) -> Double? {
    number(dict, key, trim: true)
  }

  private static func nonNegativeDouble(_ dict: [String: Any]?, _ key: String) -> Double? {
    guard let d = double(dict, key), d >= 0 else { return nil }
    return d
  }

  private static func int(_ dict: [String: Any]?, _ key: String) -> Int? {
    guard let val = dict?[key], !(val is NSNull) else { return nil }
    if let n = val as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
    if let i = val as? Int { return i }
    if let i = val as? Int64 { return Int(i) }
    if let n = val as? NSNumber {
      let d = n.doubleValue
      return Int(exactly: d)
    }
    return nil
  }

  private static func nonNegativeInt64(_ dict: [String: Any]?, _ key: String) -> Int64? {
    nonNegativeCount(dict?[key])
  }

  private static func nonNegativeCount(_ value: Any?) -> Int64? {
    guard let val = value else { return nil }
    if let n = val as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
    if let i = val as? Int64 { return i >= 0 ? i : nil }
    if let i = val as? Int { return i >= 0 ? Int64(i) : nil }
    if let n = val as? NSNumber {
      guard let count = Int64(exactly: n.doubleValue), count >= 0 else { return nil }
      return count
    }
    return nil
  }

  private static func nonNegativeInt64Map(_ dict: [String: Any]?, _ key: String) -> [String: Int64] {
    guard let raw = dict?[key] as? [String: Any] else { return [:] }
    var out: [String: Int64] = [:]
    for (key, value) in raw where !key.isEmpty {
      out[key] = nonNegativeCount(value)
    }
    return out
  }

  /// Exact 60-second sliding-window sum matching `nexus-host.cjs` `recentRate(samples)`.
  static func recentRate(_ samples: Any?, nowSeconds: TimeInterval) -> Double {
    guard let rows = samples as? [[Any]] else { return 0 }
    var total: Double = 0
    for row in rows where row.count >= 2 {
      guard let tsNum = row[0] as? NSNumber, CFGetTypeID(tsNum) != CFBooleanGetTypeID(),
        let tokNum = row[1] as? NSNumber, CFGetTypeID(tokNum) != CFBooleanGetTypeID()
      else { continue }
      let ts = tsNum.doubleValue
      let tokens = tokNum.doubleValue
      guard ts.isFinite, tokens.isFinite, tokens >= 0 else { continue }
      if ts > nowSeconds - 60.0 && ts <= nowSeconds {
        total += tokens
      }
    }
    return total
  }

  /// Latest valid source timestamp, including a real zero-output sample.
  private static func rateSampleBounds(_ raw: Any?, now: TimeInterval) -> (Date?, Date?) {
    guard let rows = raw as? [[Any]] else { return (nil,nil) }
    let times: [Double] = rows.compactMap { row in
      guard row.count >= 2, let ts = row[0] as? NSNumber, let value = row[1] as? NSNumber,
        CFGetTypeID(ts) != CFBooleanGetTypeID(), CFGetTypeID(value) != CFBooleanGetTypeID(),
        ts.doubleValue.isFinite, value.doubleValue.isFinite, value.doubleValue >= 0,
        ts.doubleValue <= now, ts.doubleValue > now - 60 else { return nil }
      return ts.doubleValue
    }
    return (times.min().map { Date(timeIntervalSince1970: $0) }, times.max().map { Date(timeIntervalSince1970: $0) })
  }

  private static func parseWindows(_ raw: Any?) -> [UnifiedQuotaWindow] {
    guard let rows = raw as? [[String: Any]] else { return [] }
    return rows.compactMap { row in
      guard let kind = str(row, "kind") else { return nil }
      let rem = double(row, "remainingPercent").flatMap { (0...100).contains($0) ? $0 : nil }
      let used = double(row, "usedPercent").flatMap { (0...100).contains($0) ? $0 : nil }
        ?? rem.map { max(0, min(100, 100 - $0)) }
      let resetsAt = str(row, "resetsAt")
      return UnifiedQuotaWindow(
        kind: kind,
        label: str(row, "label") ?? kind,
        remainingPercent: rem,
        usedPercent: used,
        resetsAt: resetsAt,
        resetsAtDate: UnifiedUsageFormat.parseISO8601(resetsAt),
        group: str(row, "group"),
        readAt: UnifiedUsageFormat.parseISO8601(str(row, "readAt")),
        compactVerified: bool(row, "compactVerified") == true,
        sessionDisabled: kind == "weekly" && bool(row, "sessionDisabled") == true
      )
    }
  }

  private static func parseAnalytics(_ dict: [String: Any]?) -> UnifiedUsageAnalytics {
    guard let dict else { return UnifiedUsageAnalytics() }
    var a = UnifiedUsageAnalytics()
    a.days = nonNegativeInt64Map(dict, "days")
    a.month = nonNegativeInt64(dict, "month")
    a.todayKey = str(dict, "today")
    a.model = str(dict, "model")
    if let rows = dict["metrics"] as? [[String: Any]] {
      a.metrics = rows.compactMap { m in
        guard let label = str(m, "label") else { return nil }
        return UnifiedUsageMetric(
          label: label,
          tokens: nonNegativeInt64(m, "tokens"),
          lowerBound: bool(m, "lowerBound") ?? false
        )
      }
    }
    return a
  }

  private static func parseTasks(
    reading: [String: Any]?, client: String, label: String
  ) -> (count: Int, tasks: [UnifiedActiveTask]) {
    let active = max(0, min(99, int(reading, "active") ?? 0))
    let rawTasks = reading?["tasks"] as? [Any] ?? []
    var tasks: [UnifiedActiveTask] = []
    for index in 0..<active {
      var tok: Int64?
      if index < rawTasks.count {
        let item = rawTasks[index]
        tok = nonNegativeCount(item)
      }
      tasks.append(UnifiedActiveTask(
        id: "\(client):active:\(index)",
        client: client,
        title: "\(label) 任务 \(index + 1)",
        totalTokens: tok
      ))
    }
    return (active, tasks)
  }


  static func project(_ data: [String: Any], now: Date = Date()) -> UnifiedUsageSnapshot {
    guard !data.isEmpty else { return .empty }
    var snap = UnifiedUsageSnapshot()
    snap.hasData = true
    snap.capturedAt = now
    snap.weekEnd = str(data, "weekEnd")

    let nowSeconds = now.timeIntervalSince1970
    let nowMs = nowSeconds * 1_000.0

    let codexDict = data["codex"] as? [String: Any]
    let geminiDict = data["gemini"] as? [String: Any]
    let deepseekDict = data["deepseek"] as? [String: Any]

    let codexRate = nonNegativeDouble(data, "rate")
    let codexOutputRate = nonNegativeDouble(data, "outputRate")

    // 1. Codex
    if let codexDict {
      snap.codex.collectionLimited = bool(codexDict, "collectionLimited") == true
      snap.codex.today = nonNegativeInt64(codexDict, "today")
      let parsedTasks = parseTasks(reading: codexDict, client: "codex", label: "Codex")
      snap.codex.activeCount = parsedTasks.count
      snap.codex.activeTasks = parsedTasks.tasks
      snap.codex.stale = bool(codexDict, "stale") ?? false
      snap.codex.compactQuotaVerified = bool(codexDict, "compactQuotaVerified") == true
      snap.codex.updatedAt = str(codexDict, "updatedAt")
      snap.codex.plan = str(codexDict, "plan")
      snap.codex.windows = parseWindows(codexDict["windows"])
      snap.codex.models = nonNegativeInt64Map(codexDict, "models")
      snap.codex.analytics = parseAnalytics(codexDict["analytics"] as? [String: Any])
      snap.codex.ratePerMinute = codexRate
      snap.codex.outputRatePerMinute = codexOutputRate
      snap.codex.outputRateObservedAt = UnifiedUsageFormat.parseISO8601(str(data, "outputRateSampledAt"))
      if let extras = codexDict["extras"] as? [String: Any] {
        snap.codex.extras.resetCount = int(extras, "resetCount").flatMap { $0 >= 0 ? $0 : nil }
        snap.codex.extras.balance = double(extras, "balance")
        snap.codex.extras.unlimited = bool(extras, "unlimited") ?? false
        if let rawResets = extras["resets"] as? [[String: Any]] {
          snap.codex.extras.resets = rawResets.enumerated().map { idx, r in
            let type = str(r, "type") ?? "reset"
            let exp = str(r, "expiresAt")
            return UnifiedResetCard(
              id: "\(type):\(exp ?? "unknown"):\(idx)",
              type: type,
              expiresAt: exp,
              expiresAtDate: UnifiedUsageFormat.parseISO8601(exp)
            )
          }
        }
      }
    }

    // 2. Antigravity (Gemini)
    let geminiRate = recentRate(geminiDict?["recentRateSamples"], nowSeconds: nowSeconds)
    let geminiOutputRate = recentRate(geminiDict?["recentOutputRateSamples"], nowSeconds: nowSeconds)
    if let geminiDict {
      snap.antigravity.collectionLimited = bool(geminiDict, "collectionLimited") == true
      snap.antigravity.today = nonNegativeInt64(geminiDict, "today")
      let parsedTasks = parseTasks(reading: geminiDict, client: "antigravity", label: "Gemini")
      snap.antigravity.activeCount = parsedTasks.count
      snap.antigravity.activeTasks = parsedTasks.tasks
      snap.antigravity.stale = bool(geminiDict, "stale") ?? false
      snap.antigravity.refreshFailed = bool(geminiDict, "refreshFailed") == true
      snap.antigravity.refreshing = bool(geminiDict, "refreshing") == true
      snap.antigravity.compactQuotaVerified = bool(geminiDict, "compactQuotaVerified") == true
      snap.antigravity.updatedAt = str(geminiDict, "updatedAt")
      snap.antigravity.windows = parseWindows(geminiDict["windows"])
      snap.antigravity.models = nonNegativeInt64Map(geminiDict, "models")
      snap.antigravity.analytics = parseAnalytics(geminiDict["analytics"] as? [String: Any])
      snap.antigravity.ratePerMinute = geminiRate > 0 ? geminiRate : nil
      (snap.antigravity.outputRateOldestAt, snap.antigravity.outputRateObservedAt) = rateSampleBounds(geminiDict["recentOutputRateSamples"], now: nowSeconds)
      snap.antigravity.outputRatePerMinute = snap.antigravity.outputRateObservedAt != nil ? geminiOutputRate : nil
    }

    // 4. DeepSeek Harness
    let harnessRate = recentRate(deepseekDict?["recentRateSamples"], nowSeconds: nowSeconds)
    let harnessOutputRate = recentRate(deepseekDict?["recentOutputRateSamples"], nowSeconds: nowSeconds)
    if let deepseekDict {
      snap.deepseek.collectionLimited = bool(deepseekDict, "collectionLimited") == true
      snap.deepseek.present = true
      snap.deepseek.today = nonNegativeInt64(deepseekDict, "today")
      snap.deepseek.total = nonNegativeInt64(deepseekDict, "total")
      snap.deepseek.models = nonNegativeInt64Map(deepseekDict, "models")
      snap.deepseek.activeAt = str(deepseekDict, "activeAt")
      snap.deepseek.rawBalance = double(deepseekDict, "balance")
      snap.deepseek.rawCurrency = str(deepseekDict, "currency")?.uppercased()
      snap.deepseek.stale = bool(deepseekDict, "stale") ?? false
      snap.deepseek.updatedAt = str(deepseekDict, "updatedAt")

      // Cloud activity is independent of any local model activity.
      var cloudRunningUntilMs: Double = 0
      if let activeDate = UnifiedUsageFormat.parseISO8601(snap.deepseek.activeAt) {
        let activeMs = activeDate.timeIntervalSince1970 * 1_000.0
        if activeMs <= nowMs {
          cloudRunningUntilMs = activeMs + 60_000.0
        }
      }
      snap.deepseek.runningUntilMs = cloudRunningUntilMs > 0 ? cloudRunningUntilMs : nil
      snap.deepseek.isRunning = cloudRunningUntilMs > nowMs

      let apiAvailable = snap.deepseek.rawBalance?.isFinite == true
        && ["CNY","USD"].contains(snap.deepseek.rawCurrency ?? "")
      snap.deepseek.apiBalanceStale = apiAvailable && (snap.deepseek.stale
        || !UnifiedUsageFormat.deepSeekTimestampIsFresh(snap.deepseek.updatedAt, now: now))
      if apiAvailable {
        snap.deepseek.balanceAmount = snap.deepseek.rawBalance
        snap.deepseek.balanceCurrency = snap.deepseek.rawCurrency
        snap.deepseek.balanceStale = snap.deepseek.apiBalanceStale
        snap.deepseek.balanceUpdatedAt = snap.deepseek.updatedAt
      }

      if harnessRate > 0 || (snap.deepseek.total ?? 0) > 0 {
        snap.deepseek.ratePerMinute = harnessRate
      }
      (snap.deepseek.outputRateOldestAt, snap.deepseek.outputRateObservedAt) = rateSampleBounds(deepseekDict["recentOutputRateSamples"], now: nowSeconds)
      if snap.deepseek.outputRateObservedAt != nil {
        snap.deepseek.outputRatePerMinute = harnessOutputRate
      }
    }

    // 5. Today Aggregate (stat:today) matching nexus-host.cjs lines 142-172
    let sourceEntries: [(id: String, label: String, today: Int64?, models: [String: Int64])] = [
      ("codex", "Codex", snap.codex.today, snap.codex.models),
      ("antigravity", "Antigravity", snap.antigravity.today, snap.antigravity.models),
      ("deepseek", "DeepSeek Harness", snap.deepseek.today, snap.deepseek.models),
    ]
    let validSources = sourceEntries.compactMap { entry -> (id: String, label: String, today: Int64, models: [String: Int64])? in
      guard let t = entry.today, t >= 0 else { return nil }
      return (entry.id, entry.label, t, entry.models)
    }

    let checkedToday = checkedSum(validSources.map(\.today))
    snap.today.collectionLimited = snap.codex.collectionLimited || snap.antigravity.collectionLimited ||
      snap.deepseek.collectionLimited
    snap.today.available = !validSources.isEmpty && checkedToday != nil
    let totalToday = checkedToday ?? 0
    snap.today.totalTokens = totalToday
    let totalDenom = max(1.0, Double(totalToday))

    let aggregateSources = checkedToday == nil ? [] : validSources
    snap.today.clients = aggregateSources
      .filter { $0.today > 0 }
      .sorted { $0.today == $1.today ? $0.id < $1.id : $0.today > $1.today }
      .map { src in
        UnifiedBreakdownRow(
          id: src.id,
          name: src.label,
          tokens: src.today,
          share: Double(src.today) / totalDenom,
          unattributed: false,
          tintKey: src.id
        )
      }

    // Model attribution matching nexus-host.cjs lines 152-167
    var modelTotals: [String: Int64] = [:]
    for src in aggregateSources {
      var remaining = src.today
      let sortedModels = src.models.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
      for (model, tokens) in sortedModels {
        guard !model.isEmpty, tokens > 0, remaining > 0 else { continue }
        let attributed = min(tokens, remaining)
        modelTotals[model, default: 0] += attributed
        remaining -= attributed
      }
      if remaining > 0 {
        let fallbackKey = src.id == "deepseek" ? "DeepSeek Harness" : unattributedKey
        modelTotals[fallbackKey, default: 0] += remaining
      }
    }

    snap.today.models = modelTotals
      .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
      .map { key, tokens in
        let isUnattr = key == unattributedKey
        return UnifiedBreakdownRow(
          id: key,
          name: isUnattr ? "未归类" : key,
          tokens: tokens,
          share: Double(tokens) / totalDenom,
          unattributed: isUnattr,
          tintKey: isUnattr ? "default" : inferModelTintKey(key)
        )
      }

    // 6. Live Rate (stat:liveRate) matching nexus-host.cjs lines 110-129 & 203-214
    let deepseekRate = snap.deepseek.ratePerMinute
    let deepseekOutputRate = snap.deepseek.outputRatePerMinute
    let measuredRates: [Double] = [
      codexRate,
      deepseekRate,
      geminiRate > 0 ? geminiRate : nil,
    ].compactMap { $0 }

    let measuredOutputRates: [Double] = [
      codexOutputRate,
      deepseekOutputRate,
      snap.antigravity.outputRatePerMinute,
    ].compactMap { $0 }

    let totalRate = measuredRates.isEmpty ? nil : measuredRates.reduce(0, +)
    let totalOutputRate = measuredOutputRates.isEmpty ? nil : measuredOutputRates.reduce(0, +)

    snap.liveRate.burn = totalRate
    snap.liveRate.outputRate = totalOutputRate
    snap.liveRate.speed = totalOutputRate.map { $0 / 60.0 }
    snap.liveRate.idle = totalRate == nil || totalRate == 0
    snap.liveRate.waitingForUsage = snap.deepseek.isRunning || snap.antigravity.activeCount > 0
    snap.liveRate.deviceCount = totalRate == nil ? 0 : 1

    var rateSources: [UnifiedRateSource] = []
    if let codexRate, codexRate > 0 {
      rateSources.append(UnifiedRateSource(
        id: "codex", label: "Codex", burnTPM: codexRate, outputTPM: codexOutputRate
      ))
    }
    if geminiRate > 0 {
      rateSources.append(UnifiedRateSource(
        id: "antigravity", label: "反重力", burnTPM: geminiRate, outputTPM: geminiOutputRate
      ))
    }
    if harnessRate > 0 {
      rateSources.append(UnifiedRateSource(
        id: "deepseek", label: "DeepSeek Harness", burnTPM: harnessRate, outputTPM: harnessOutputRate
      ))
    }
    snap.liveRate.sources = rateSources

    return snap
  }

  private static func inferModelTintKey(_ model: String) -> String {
    let lower = model.lowercased()
    if lower.contains("gpt") || lower.contains("codex") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") {
      return "codex"
    }
    if lower.contains("gemini") || lower.contains("antigravity") {
      return "antigravity"
    }
    if lower.contains("deepseek") {
      return "deepseek"
    }
    return "default"
  }
}
