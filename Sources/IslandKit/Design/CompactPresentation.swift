import SwiftUI

/// Compact-only projection. Do not collapse Phase, SessionWork or approvals in the store.
enum CompactBrand: String, Equatable {
  case codex, antigravity, dsh
  var label: String {
    switch self {
    case .codex: return "Codex"
    case .antigravity: return "Antigravity"
    case .dsh: return "DeepSeek 云端"
    }
  }
  static func resolve(_ item: Item) -> Self? {
    switch item.agent {
    case "Codex": return .codex
    case "Antigravity": return .antigravity
    case "DSH":
      switch item.route {
      case .cloud: return .dsh
      case nil: return nil
      }
    default: return nil
    }
  }
  var rateSource: String { rawValue }
}

struct CompactPresentation: Equatable {
  static let recentTerminal: TimeInterval = 20
  static let maxActiveAge: TimeInterval = 1800
  static let rateLifetime: TimeInterval = 60
  let item: Item?
  let visual: PixelVisualState
  let brand: CompactBrand?
  let quota: Double?
  let rate: Double?
  let title: String?

  static func age(_ date: Date, at now: Date, limit: TimeInterval) -> Bool {
    let elapsed = now.timeIntervalSince(date)
    return elapsed >= -2 && elapsed <= limit
  }
  static func currentPending(_ row: Item, now: Date) -> Bool {
    guard row.phase.waiting else { return false }
    // Passive transcript/hook observations have no callback lifetime; age out
    // unconfirmed waiting on the same bounded freshness as active work.
    return age(row.date, at: now, limit: maxActiveAge)
  }
  private static func active(_ row: Item, now: Date) -> Bool {
    row.phase == .busy && age(row.date, at: now, limit: maxActiveAge)
  }
  // Memory recovery must not interrupt work hidden by presentation filters.
  // Counts come from provider telemetry, not quota availability; live local and
  // cloud inference have their own bounded expiry.
  static func hasActiveWork(rows: [Item], snapshot: UnifiedUsageSnapshot, now: Date) -> Bool {
    if rows.contains(where: { active($0, now: now) || currentPending($0, now: now) }) { return true }
    guard age(snapshot.capturedAt, at: now, limit: maxActiveAge) else { return false }
    if snapshot.codex.activeCount > 0 || snapshot.antigravity.activeCount > 0 { return true }
    let nowMs = now.timeIntervalSince1970 * 1_000.0
    return [snapshot.deepseek.runningUntilMs]
      .contains { ($0 ?? 0) > nowMs }
  }
  private static func risk(_ row: Item) -> Bool {
    row.phase == .approve && ApprovalRiskAnalyzer.isHighRisk(row)
  }

  /// Keep an actual prior active lead when metadata-only refreshes reorder it.
  /// A newer reliable transition can choose a new lead.
  static func lead(in rows: [Item], previous: String? = nil, now: Date) -> Item? {
    let waiting = rows.filter { currentPending($0, now: now) }.sorted {
      let a = risk($0), b = risk($1)
      if a != b { return a }
      if $0.date != $1.date { return $0.date < $1.date }
      return $0.key < $1.key
    }
    if let first = waiting.first { return first }
    let running = rows.filter { active($0, now: now) }
    let reliable = running.filter { $0.workObservedAt.map { age($0, at: now, limit: maxActiveAge) } == true }
      .sorted {
        if $0.workObservedAt != $1.workObservedAt { return $0.workObservedAt! > $1.workObservedAt! }
        if ($0.work == .tool) != ($1.work == .tool) { return $0.work == .tool }
        if $0.key == previous { return true }
        if $1.key == previous { return false }
        return $0.key < $1.key
      }
    if let old = running.first(where: { $0.key == previous }) {
      if let newest = reliable.first, let seen = newest.workObservedAt,
         old.workObservedAt.map({ seen > $0.addingTimeInterval(1) }) ?? true { return newest }
      return old
    }
    if let newest = reliable.first { return newest }
    if let first = running.sorted(by: {
      if ($0.work == .tool) != ($1.work == .tool) { return $0.work == .tool }
      return $0.key < $1.key
    }).first { return first }
    // Old historical failures/completions may never displace actual work.
    return rows.filter { ($0.phase == .done || $0.phase == .failed) && age($0.date, at: now, limit: recentTerminal) }
      .sorted { $0.date == $1.date ? $0.key < $1.key : $0.date > $1.date }.first
  }

  static func quota(_ item: Item, snapshot: UnifiedUsageSnapshot, now: Date) -> Double? {
    func value(_ window: UnifiedQuotaWindow) -> Double? {
      guard window.kind == "session", let percent = window.remainingPercent,
            percent.isFinite, (0...100).contains(percent),
            let reset = window.resetsAtDate, reset > now else { return nil }
      return percent
    }
    switch item.agent {
    case "Codex":
      guard snapshot.codex.compactQuotaVerified, let updated = UnifiedUsageFormat.parseISO8601(snapshot.codex.updatedAt),
            age(updated, at: now, limit: 120) else { return nil }
      return snapshot.codex.windows.first(where: { $0.kind == "session" }).flatMap(value)
    case "Antigravity":
      let model = item.model.lowercased()
      guard snapshot.antigravity.compactQuotaVerified else { return nil }
      let group: [String]
      if model.range(of: #"^(?:google/)?gemini(?:[-_ .0-9]|$)"#, options: .regularExpression) != nil {
        group = ["Gemini"]
      } else if model.range(of: #"^(?:(?:anthropic|openai)/)?(?:claude|gpt)(?:[-_ .0-9]|$)"#, options: .regularExpression) != nil {
        group = ["Claude/GPT", "Claude 与 GPT"]
      } else { return nil }
      let candidates = snapshot.antigravity.windows.filter {
        $0.kind == "session" && $0.compactVerified && group.contains($0.group ?? "")
          && $0.readAt.map { age($0, at: now, limit: 600) } == true
      }.sorted { ($0.readAt ?? .distantPast) > ($1.readAt ?? .distantPast) }
      return candidates.first.flatMap(value)
    default: return nil
    }
  }

  static func rate(_ item: Item, brand: CompactBrand?, rows: [Item], snapshot: UnifiedUsageSnapshot, now: Date) -> Double? {
    guard item.phase == .busy, let brand else { return nil }
    if let sample = item.speed, sample.isFinite, sample >= 0,
       let observed = item.speedObservedAt, age(observed, at: now, limit: rateLifetime),
       observed >= (item.turnBoundaryAt ?? .distantPast) { return sample }
    guard snapshot.hasData, age(snapshot.capturedAt, at: now, limit: 15) else { return nil }
    // A provider aggregate cannot safely be attributed to one of several
    // simultaneous sessions on that route. Do not show a fabricated per-task rate.
    let sameSource = Set(rows.filter {
      active($0, now: now) && CompactBrand.resolve($0)?.rateSource == brand.rateSource
    }.map(\.sessionKey))
    guard sameSource.count == 1, sameSource.contains(item.sessionKey) else { return nil }
    let sample: Double?, observed: Date?, oldest: Date?
    switch brand {
    case .codex:
      guard snapshot.codex.activeCount == 1 else { return nil }
      (sample, observed) = (snapshot.codex.outputRatePerMinute, snapshot.codex.outputRateObservedAt)
      oldest = observed?.addingTimeInterval(-30)
    case .antigravity:
      guard snapshot.antigravity.activeCount == 1 else { return nil }
      (sample, observed) = (snapshot.antigravity.outputRatePerMinute, snapshot.antigravity.outputRateObservedAt)
      oldest = snapshot.antigravity.outputRateOldestAt
    case .dsh:
      (sample, observed) = (snapshot.deepseek.outputRatePerMinute, snapshot.deepseek.outputRateObservedAt)
      oldest = snapshot.deepseek.outputRateOldestAt
    }
    guard let sample, sample.isFinite, sample >= 0,
          let observed, age(observed, at: now, limit: rateLifetime),
          item.turnBoundaryAt == nil || (oldest.map { $0 >= item.turnBoundaryAt! } ?? false) else { return nil }
    return sample / 60
  }

  static func quotaText(_ remaining: Double) -> String {
    if remaining > 0 && remaining < 1 { return "<1%" }
    return "\(Int(remaining.rounded(.down)))%"
  }

  static func shortRate(_ rate: Double) -> String {
    guard rate.isFinite, rate >= 0 else { return "" }
    if rate == 0 { return "0" }
    if rate < 0.1 { return "<0.1" }
    if rate < 100 { return String(format: rate < 10 ? "%.1f" : "%.0f", rate) }
    if rate < 1000 { return String(format: "%.0f", rate) }
    for (value, symbol) in [(1e9, "G"), (1e6, "M"), (1e3, "K")] where rate >= value && rate < value * 999.5 {
      let scaled = rate / value
      return String(format: scaled < 10 ? "%.1f%@" : "%.0f%@", scaled, symbol)
    }
    return String(format: "%.0e", rate).replacingOccurrences(of: "e+", with: "e")
  }

  static func stall(_ item: Item, now: Date) -> TimeInterval? {
    // Missing provider data or a generic file mtime alone is not proof of
    // stalled execution. Only real work transition timestamps qualify.
    guard let observed = item.workObservedAt, age(observed, at: now, limit: maxActiveAge) else { return nil }
    var sample = item
    sample.date = max(item.date, observed)
    if item.speedObservedAt.map({ age($0, at: now, limit: rateLifetime) }) != true { sample.speed = nil }
    return SessionHealthAnalyzer.stallDuration(for: sample, now: now)
  }

  /// Only fixed public labels. Unknown tool data is never displayed verbatim.
  private static func safeTool(_ item: Item) -> String {
    switch item.tool {
    case "exec", "Run", "执行命令": return "执行命令"
    case "web_search": return "搜索网页"
    case "read", "read_file": return "读取文件"
    case "edit", "edit_file": return "编辑文件"
    default: return "执行工具"
    }
  }

  static func resolve(rows: [Item], previous: String? = nil,
                      allRows: [Item]? = nil, snapshot: UnifiedUsageSnapshot, now: Date = Date(), privacy: Bool = false,
                      showUsage: Bool = true) -> Self {
    guard let item = lead(in: rows, previous: previous, now: now) else {
      return Self(item: nil, visual: .empty, brand: nil, quota: nil, rate: nil, title: nil)
    }
    let brand = CompactBrand.resolve(item)
    let output = rate(item, brand: brand, rows: allRows ?? rows, snapshot: snapshot, now: now)
    let visual: PixelVisualState, title: String
    switch item.phase {
    case .ready: visual = .empty; title = ""
    case .approve: visual = .approve(highRisk: risk(item)); title = item.tool.isEmpty ? "需要审批" : safeTool(item)
    case .ask: visual = .ask; title = "需要回答"
    case .done: visual = .done(recent: true); title = "已完成"
    case .failed: visual = .failed; title = "出错"
    case .busy:
      if (output ?? 0) <= 0, let idle = stall(item, now: now) {
        visual = .stalled; title = "卡住 " + SessionHealthAnalyzer.formatIdleMinutes(idle)
      } else if item.work == .tool,
                item.workObservedAt.map({ age($0, at: now, limit: maxActiveAge) }) == true {
        visual = .tool; title = safeTool(item)
      } else {
        visual = .busy
        title = "工作中"
      }
    }
    return Self(item: item, visual: visual, brand: brand,
                quota: showUsage ? quota(item, snapshot: snapshot, now: now) : nil,
                rate: showUsage && visual != .stalled ? output : nil,
                title: privacy ? nil : title)
  }
}
