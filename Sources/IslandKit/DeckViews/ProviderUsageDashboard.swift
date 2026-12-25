import Foundation
import SwiftUI

// Provider detail selection is independent of the collapsed session bar's lead.
enum UsageProviderID: String, CaseIterable, Identifiable {
  case codex = "Codex", antigravity = "Antigravity", deepseek = "DSH"
  var id: String { rawValue }
  var title: String { self == .deepseek ? "DeepSeek" : rawValue }
  var tint: Color {
    switch self {
    case .codex: return Color(red: 97/255, green: 193/255, blue: 210/255)
    case .antigravity: return Color(red: 165/255, green: 139/255, blue: 250/255)
    case .deepseek: return Color(red: 64/255, green: 156/255, blue: 255/255)
    }
  }
  static var available: [Self] {
    allCases.filter { enabled($0.rawValue) && flag("usage." + $0.rawValue) }
  }
}

// Only actual session identities, phases and observed idle/active edges qualify.
// A snapshot timestamp, updated quota and synthetic activeTasks index do not.
struct UsageSessionPhaseEvidence: Equatable {
  let provider: UsageProviderID
  let date: Date
  let active: Bool
}

struct UsageProviderObservation: Equatable {
  var countActive: Set<UsageProviderID>
  var evidence: [String: UsageSessionPhaseEvidence]
  var active: Set<UsageProviderID> { countActive.union(sessionKeys.keys) }
  var sessionKeys: [UsageProviderID: Set<String>] {
    grouped(active: true)
  }
  var knownIdleKeys: [UsageProviderID: Set<String>] {
    grouped(active: false)
  }
  private func grouped(active: Bool) -> [UsageProviderID: Set<String>] {
    evidence.reduce(into: [:]) { result, pair in
      if pair.value.active == active {
        result[pair.value.provider, default: []].insert(pair.key)
      }
    }
  }

  init(items: [Item], snapshot: UnifiedUsageSnapshot) {
    evidence = [:]
    for item in items where item.subagent != true && item.parentID == nil {
      guard let provider = UsageProviderID(rawValue: item.agent) else { continue }
      let old = evidence[item.sessionKey]
      if let old, old.date > item.date { continue }
      evidence[item.sessionKey] = UsageSessionPhaseEvidence(provider: provider,
        date: item.date, active: item.phase == .busy || item.phase.waiting)
    }
    var running = Set<UsageProviderID>()
    if snapshot.codex.activeCount > 0 { running.insert(.codex) }
    if snapshot.antigravity.activeCount > 0 { running.insert(.antigravity) }
    if snapshot.deepseek.isRunning { running.insert(.deepseek) }
    countActive = running
  }
}

struct UsageProviderSelection: Equatable {
  var selected: UsageProviderID?
  private(set) var manuallySelected = false
  private var last: UsageProviderObservation?
  private var latestEvidence: [String: UsageSessionPhaseEvidence] = [:]

  init(preferred: UsageProviderID? = nil) { selected = preferred }

  mutating func observe(_ observation: UsageProviderObservation, available: [UsageProviderID]) {
    var next = observation
    for (key, event) in observation.evidence {
      // The feed's event date establishes replay ordering only; it never
      // ranks provider task starts. Keep a newer observed phase on stale reads.
      if let old = latestEvidence[key], event.date < old.date {
        next.evidence[key] = old
      } else {
        latestEvidence[key] = event
      }
    }
    if latestEvidence.count > 1024 {
      latestEvidence = Dictionary(uniqueKeysWithValues:
        latestEvidence.sorted { $0.value.date > $1.value.date }.prefix(768).map { ($0.key, $0.value) })
    }
    let legal = Set(available)
    if let selected, !legal.contains(selected) {
      self.selected = available.first
      manuallySelected = false
    } else if selected == nil { selected = available.first }
    guard !available.isEmpty else {
      selected = nil
      last = next
      return
    }
    let candidates: Set<UsageProviderID>
    if let previous = last {
      var changes = next.active.subtracting(previous.active)
      for provider in next.active.intersection(previous.active) {
        let oldKeys = previous.sessionKeys[provider] ?? []
        let newKeys = next.sessionKeys[provider] ?? []
        let added = newKeys.subtracting(oldKeys)
        // Initial identity arriving late after a count-only observation is
        // ambiguous; known idle→busy or an additional stable session is evidence.
        if !added.isEmpty &&
          (!oldKeys.isEmpty || !added.isDisjoint(with: previous.knownIdleKeys[provider] ?? [])) {
          changes.insert(provider)
        }
      }
      candidates = changes.intersection(legal)
    } else {
      candidates = next.active.intersection(legal)
    }
    last = next
    // If multiple starts appear together and have no reliable order, retain
    // the current display. There is no invented "latest" timestamp.
    if candidates.count == 1, let provider = candidates.first {
      selected = provider
      manuallySelected = false
    }
  }

  mutating func cycle(available: [UsageProviderID]) {
    guard !available.isEmpty else { return }
    if let selected, let i = available.firstIndex(of: selected) {
      self.selected = available[(i + 1) % available.count]
    } else { selected = available.first }
    manuallySelected = true
  }

}

extension UnifiedUsageFormat {
  static func planLabel(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed.lowercased().capitalized
  }

  /// Dedicated badge format: retain exact zero and one decimal, promote rounded
  /// units at the boundary. Full provider totals keep the established formatter.
  static func dailyBadge(_ amount: Int64?) -> String {
    guard let amount, amount >= 0 else { return "—" }
    if amount < 100 { return String(amount) }
    let units: [(Double, String)] = [(100,"百"),(1_000,"千"),(10_000,"万"),(100_000_000,"亿")]
    let raw = Double(amount)
    var i = units.lastIndex(where: { raw >= $0.0 }) ?? 0
    var scaled = (raw / units[i].0 * 10).rounded() / 10
    if i + 1 < units.count, scaled >= units[i + 1].0 / units[i].0 {
      i += 1
      scaled = (raw / units[i].0 * 10).rounded() / 10
    }
    return String(format: scaled == scaled.rounded() ? "%.0f" : "%.1f", scaled) + units[i].1
  }
}

struct DailyUsageTokenBadge: View {
  var today: UnifiedTodayAggregate
  var tint: Color
  var narrow = false
  var body: some View {
    HStack(spacing: narrow ? 3 : 5) {
      Text(today.collectionLimited ? "已采集 Token" : "今日 Token").font(.system(size: 9)).foregroundStyle(ProviderUsageTheme.muted)
        .fixedSize(horizontal: true, vertical: false)
      Text(UnifiedUsageFormat.dailyBadge(today.available ? today.totalTokens : nil))
        .font(.system(size: narrow ? 10 : 12, weight: .medium)).monospacedDigit().foregroundStyle(tint)
        .lineLimit(1).minimumScaleFactor(0.65)
    }
    .padding(.horizontal, narrow ? 5 : 7).padding(.vertical, 4)
    .background(ProviderUsageTheme.card, in: Capsule())
    .layoutPriority(1)
    .accessibilityElement(children: .combine)
    .help(today.collectionLimited
      ? (today.available ? "今日已采集：\(UnifiedUsageFormat.exactTokens(today.totalTokens)) Token；关闭或恢复后的未采集范围不计入，也不是零。" : "今日已采集用量未知；未采集范围不是零。")
      : (today.available ? "今日全部来源：\(UnifiedUsageFormat.exactTokens(today.totalTokens)) Token" : "今日 Token 尚未同步"))
  }
}

enum ProviderUsageTheme {
  static let card = Color(red: 21/255, green: 26/255, blue: 33/255)
  static let smallCard = Color(red: 16/255, green: 16/255, blue: 18/255)
  static let muted = Color(red: 168/255, green: 180/255, blue: 198/255)
  static let text = Color(red: 245/255, green: 245/255, blue: 247/255)
  static let trend = Color(red: 70/255, green: 178/255, blue: 190/255)
}

struct ProviderUsageDashboard: View {
  let provider: UsageProviderID
  let snapshot: UnifiedUsageSnapshot
  @ObservedObject var s: Store
  let onCycle: () -> Void
  private let theme = ProviderUsageTheme.self
  private var now: Date { Date() }

  var body: some View {
    GeometryReader { geo in
      let compact = geo.size.height < (provider == .antigravity ? 195 : 230)
      let narrow = geo.size.width < 410
      let minimumHeight: CGFloat = provider == .codex ? 166 : 184
      if geo.size.height < minimumHeight {
        ScrollView {
          content(compact: true, narrow: narrow, width: geo.size.width, tightHeight: true)
            .frame(height: minimumHeight)
        }.scrollIndicators(.visible)
      } else {
        content(compact: compact, narrow: narrow, width: geo.size.width, tightHeight: geo.size.height < 180)
      }
    }
    .clipped()
    .id(provider)
  }

  private func content(compact: Bool, narrow: Bool, width: CGFloat, tightHeight: Bool) -> some View {
    VStack(alignment: .leading, spacing: compact ? 5 : 7) {
      header(narrow: narrow)
      switch provider {
      case .codex: codexBody(compact: compact)
      case .antigravity: antigravityBody(compact: compact, width: width - 4)
      case .deepseek: deepseekBody(compact: compact, width: width - 4, tightHeight: tightHeight)
      }
    }
    .padding(.horizontal, 2)
    .padding(.vertical, 2)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .foregroundStyle(theme.text)
  }

  private func control(_ symbol: String, _ hint: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 11, weight: .medium))
        .frame(width: 21, height: 20)
        .background(theme.smallCard, in: Circle())
    }.buttonStyle(.plain).help(hint).accessibilityLabel(hint)
  }

  private func header(narrow: Bool) -> some View {
    HStack(spacing: narrow ? 3 : 7) {
      icon(provider.rawValue).resizable().scaledToFit().frame(width: 14, height: 14)
      Text(provider.title).font(.system(size: 16, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
      if provider == .codex, let plan = UnifiedUsageFormat.planLabel(snapshot.codex.plan) {
        Text(plan).font(.system(size: 9, weight: .semibold)).padding(.horizontal, 6).padding(.vertical, 3)
          .background(theme.card, in: Capsule()).lineLimit(1)
      }
      if provider == .antigravity {
        let a = snapshot.antigravity
        status(a.stale, updated: a.updatedAt, active: a.activeCount > 0,
               override: a.stale ? (a.refreshing ? "同步中" : a.refreshFailed ? "同步失败" : nil) : nil)
          .layoutPriority(1)
      } else if provider == .deepseek {
        let ds = snapshot.deepseek
        // This dashboard's right pane is the website snapshot. Its status
        // must not inherit API/Harness errors, even if API balance is absent.
        deepSeekSnapshotStatus(ds).layoutPriority(1)
      }
      Spacer(minLength: 6)
      if provider == .codex {
        Button {
          IslandDeck.shared.sendDevice(.openUsage)
        } label: {
          HStack(spacing: 3) {
            if !narrow { Text("官方用量页").font(.system(size: 9)) }
            Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .medium))
          }
          .foregroundStyle(provider.tint).padding(.horizontal, 6).padding(.vertical, 4)
          .background(theme.card, in: Capsule())
        }.buttonStyle(.plain).help("打开 Codex 官方用量页").accessibilityLabel("打开 Codex 官方用量页")
      }
      control("arrow.clockwise", provider == .deepseek ? "刷新官方 API 余额" : "刷新额度") {
        if provider == .deepseek { IslandDeck.shared.sendDevice(.refreshOfficial) }
        else { Usage.shared.onHostRefresh?() }
      }
      control("arrow.left.arrow.right", "切换用量服务商", action: onCycle)
    }.frame(height: 21)
  }

  private func metric(_ label: String, _ number: Int64?, size: CGFloat = 20, detail: String? = nil, lowerBound: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(label).font(.system(size: 9)).foregroundStyle(theme.muted).lineLimit(1)
      Text(UnifiedUsageFormat.compactTokens(number) + (lowerBound && number != nil ? "+" : "")).font(.system(size: size, weight: .semibold))
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
      if let detail { Text(detail).font(.system(size: 8)).foregroundStyle(theme.muted).lineLimit(1).minimumScaleFactor(0.7) }
    }.frame(maxWidth: .infinity, alignment: .leading)
      .help("\(label)：\(UnifiedUsageFormat.exactTokens(number))")
  }

  @ViewBuilder private func deepSeekSnapshotStatus(_ ds: UnifiedDeepSeekSection) -> some View {
    status(ds.apiBalanceStale, updated: ds.updatedAt, active: ds.isRunning,
           override: ds.apiBalanceStale ? "API 余额待更新" : (ds.rawBalance == nil ? "API 余额未同步" : nil), prefix: "API ")
  }

  private func status(_ stale: Bool, updated: String?, active: Bool = false,
                      override: String? = nil, prefix: String = "") -> some View {
    HStack(spacing: 4) {
      Circle().fill(stale ? Color.orange : (updated == nil ? .gray : provider.tint)).frame(width: 4, height: 4)
      Text(override ?? (stale ? "快照过期" : (UnifiedUsageFormat.relativeAgo(updated, now: now).map { prefix + $0 + "更新" } ?? "未同步")))
        .font(.system(size: 8)).foregroundStyle(theme.muted)
      if active { Text("运行中").font(.system(size: 8)).foregroundStyle(.green) }
    }.lineLimit(1).help(updated ?? "未同步")
  }

  private func cumulative(_ analytics: UnifiedUsageAnalytics) -> UnifiedUsageMetric? {
    analytics.displayMetrics.first { $0.label.contains("累计") && $0.tokens != nil }
  }

  private func cumulativeText(_ analytics: UnifiedUsageAnalytics) -> String {
    let value = cumulative(analytics)
    return UnifiedUsageFormat.compactTokens(value?.tokens) + (value?.lowerBound == true ? "+" : "")
  }

  private func fallback(_ values: [String: Double], resets: [String: Date], group: String? = nil) -> [UnifiedQuotaWindow] {
    values.keys.sorted().compactMap { key in
      guard let rem = values[key], rem.isFinite, (0...100).contains(rem) else { return nil }
      let kind = key.contains("每周") ? "weekly" : key.contains("5 小时") ? "session" : key
      return UnifiedQuotaWindow(kind: kind, label: key, remainingPercent: rem,
        usedPercent: 100 - rem, resetsAt: nil, resetsAtDate: resets[key], group: group)
    }
  }

  private func validRemaining(_ window: UnifiedQuotaWindow?) -> Double? {
    guard let window else { return nil }
    let value = window.remainingPercent ?? window.usedPercent.map { 100 - $0 }
    guard let value, value.isFinite, (0...100).contains(value) else { return nil }
    return value
  }

  private func percent(_ value: Double?) -> String {
    guard let value, value.isFinite, (0...100).contains(value) else { return "—" }
    return "\(Int(value.rounded()))%"
  }

  private func quotaBar(_ title: String, window: UnifiedQuotaWindow?) -> some View {
    let value = validRemaining(window)
    return VStack(alignment: .leading, spacing: 1) {
      HStack {
        Text(title).font(.system(size: 9)).foregroundStyle(theme.muted)
        Spacer()
        Text(percent(value)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
          .foregroundStyle(value == nil || value == 0 ? theme.text : provider.tint)
      }
      GeometryReader { geo in
        ModuleReveal { revealed, animate in
          ZStack(alignment: .leading) {
            Capsule().fill(Color(red: 36/255, green: 62/255, blue: 72/255))
            if let value, value > 0 {
              Capsule().fill(provider.tint)
                .frame(width: geo.size.width * (revealed ? value / 100 : 0))
                .animation(ModuleMotion.reveal(index: title == "5 小时剩余" ? 0 : 1, enabled: animate), value: revealed)
            }
            if value == nil { Capsule().strokeBorder(theme.muted.opacity(0.4), style: StrokeStyle(lineWidth: 0.8, dash: [2,2])) }
          }
        }
      }.frame(height: 4)
      Text(UnifiedUsageFormat.resetCountdown(window?.resetsAtDate, now: now) ?? (value == nil ? "未返回" : "重置时间未知"))
        .font(.system(size: 8)).foregroundStyle(theme.muted).lineLimit(1)
    }.help(window?.resetsAt ?? "无重置时间")
  }

  private func codexBody(compact: Bool) -> some View {
    let c = snapshot.codex
    let windows = c.windows.isEmpty ? fallback(s.limits, resets: s.reset) : c.windows
    let bars = UnifiedUsageFormat.weekBars(end: snapshot.weekEnd ?? c.analytics.todayKey, days: c.analytics.days)
    let reset = c.extras.availableCards(at: now)
    return VStack(alignment: .leading, spacing: compact ? 4 : 8) {
      HStack(alignment: .top, spacing: 7) {
        VStack(alignment: .leading, spacing: compact ? 3 : 7) {
          HStack {
            Text(c.collectionLimited ? "本地 Token · 已采集" : "本地 Token 用量").font(.system(size: 10)).foregroundStyle(theme.muted)
            Spacer(minLength: 0)
            status(c.stale, updated: c.updatedAt, active: c.activeCount > 0)
          }
          HStack(alignment: .top, spacing: 8) {
            metric("本月", c.analytics.month, size: compact ? 21 : 26)
            metric("累计", cumulative(c.analytics)?.tokens, size: compact ? 18 : 21, lowerBound: cumulative(c.analytics)?.lowerBound == true)
            metric("今日", c.today, size: compact ? 18 : 21)
          }
        }.padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .moduleGlassSurface()
        VStack(spacing: compact ? 3 : 6) {
          quotaBar("5 小时剩余", window: windows.first { $0.kind == "session" })
          quotaBar("周额度剩余", window: windows.first { $0.kind == "weekly" })
        }.padding(.horizontal, 6).padding(.vertical, 4).frame(width: compact ? 137 : 157).frame(maxHeight: .infinity)
          .moduleGlassSurface()
      }.frame(height: compact ? 70 : 82)
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
          if compact {
            Text("近 7 天累计").font(.system(size: 10, weight: .medium))
            Text(weekTotal(bars?.bars)).font(.system(size: 16, weight: .semibold)).monospacedDigit()
              .foregroundStyle(provider.tint).lineLimit(1).minimumScaleFactor(0.7)
          } else {
            Text("近 7 天").font(.system(size: 11, weight: .medium))
            Text("累计用量").font(.system(size: 8)).foregroundStyle(theme.muted)
            Text(weekTotal(bars?.bars)).font(.system(size: 23, weight: .semibold)).monospacedDigit()
              .foregroundStyle(provider.tint).lineLimit(1).minimumScaleFactor(0.7)
          }
          Spacer(minLength: 0)
          if flag("resetCard") {
            line("限额重置", c.extras.resetCount == nil && c.extras.resets.isEmpty ? "—" : "\(reset.count) 次")
               .help(c.extras.resets.isEmpty ? "无重置卡到期信息" : c.extras.resets.map {
                "\($0.label)：\(UnifiedUsageFormat.beijingTime($0.expiresAtDate))" + ($0.isExpired(at: now) ? "（已过期）" : "")
              }.joined(separator: "\n"))
          }
          line("剩余积分", c.extras.unlimited ? "不限" : c.extras.balance.map { UnifiedUsageFormat.rate($0) } ?? "—")
        }.frame(width: compact ? 112 : 128, alignment: .leading)
        Rectangle().fill(theme.muted.opacity(0.14)).frame(width: 1)
        UsageWeekChart(week: bars, tint: theme.trend)
      }.padding(7).moduleGlassSurface()
    }
  }

  private func groupWindows(_ name: String, section: UnifiedAntigravitySection) -> [UnifiedQuotaWindow] {
    let projected = section.windows.filter {
      if name == "Claude/GPT" { return $0.group == "Claude/GPT" || $0.group == "Claude 与 GPT" }
      return $0.group == name
    }
    if !projected.isEmpty { return projected }
    let group = name == "Claude/GPT" ? "Claude 与 GPT" : "Gemini"
    let prefix = group + " · "
    let known = Usage.shared.values.reduce(into: [String:Double]()) { out, pair in
      if pair.key.hasPrefix(prefix) { out[String(pair.key.dropFirst(prefix.count))] = pair.value }
    }
    let resets = s.geminiReset.reduce(into: [String:Date]()) { out, pair in
      if pair.key.hasPrefix(prefix) { out[String(pair.key.dropFirst(prefix.count))] = pair.value }
    }
    // Never assign ungrouped limits to both groups.
    return fallback(known, resets: resets, group: name)
  }

  private func quotaRing(_ title: String, window: UnifiedQuotaWindow?, compact: Bool, narrow: Bool = false, disabled: Bool = false, disabledHistorical: Bool = false) -> some View {
    let value: Double? = disabled ? nil : validRemaining(window)
    let historical = disabled ? disabledHistorical : value != nil && window?.isFreshOfficial(at: now) != true
    let size: CGFloat = narrow ? 24 : (compact ? 29 : 35)
    let tint: Color = historical ? theme.muted : (value == 0 ? Color(red: 1, green: 69/255, blue: 58/255) : provider.tint)
    return HStack(spacing: 4) {
      ZStack {
        Circle().stroke(value == 0 && !historical ? Color(red: 66/255, green: 25/255, blue: 26/255) : theme.muted.opacity(0.24),
          style: StrokeStyle(lineWidth: 3.5, dash: value == nil ? [4,3] : []))
        ModuleReveal { revealed, animate in
          if let value, value > 0 {
            Circle().trim(from: 0, to: revealed ? value / 100 : 0)
              .stroke(tint, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
              .rotationEffect(.degrees(-90))
              .animation(ModuleMotion.reveal(index: title == "5 小时" ? 0 : 1, enabled: animate), value: revealed)
          }
        }
        Text(disabled ? "—" : percent(value)).font(.system(size: 8, weight: .medium)).monospacedDigit()
          .foregroundStyle(value == nil || historical ? theme.muted : tint).lineLimit(1).minimumScaleFactor(0.65)
      }.frame(width: size, height: size)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.system(size: narrow ? 7 : 8)).foregroundStyle(theme.muted).lineLimit(1).minimumScaleFactor(0.7)
        Text(disabled ? (historical ? "上次停用" : "已停用") : (historical ? "上次读数" : (UnifiedUsageFormat.resetCountdown(window?.resetsAtDate, now: now) ?? (value == nil ? "未返回" : "未知"))))
          .font(.system(size: 7)).foregroundStyle(theme.muted).lineLimit(2).minimumScaleFactor(0.65)
      }.frame(maxWidth: .infinity, alignment: .leading)
    }.accessibilityElement(children: .combine)
  }

  private func groupCard(_ name: String, section: UnifiedAntigravitySection, compact: Bool, narrow: Bool = false) -> some View {
    let windows = groupWindows(name, section: section)
    let session = windows.first { $0.kind == "session" }
    let weekly = windows.first { $0.kind == "weekly" }
    let disabled = session == nil && weekly?.hasRecordedDisabledSession(at: now) == true
    let disabledHistorical = disabled && weekly?.confirmsDisabledSession(at: now) != true
    return VStack(alignment: .leading, spacing: 4) {
      Text(name == "Claude/GPT" ? "Claude / GPT" : name).font(.system(size: 11, weight: .medium))
      HStack(spacing: 4) {
        quotaRing("5 小时", window: session, compact: compact, narrow: narrow, disabled: disabled, disabledHistorical: disabledHistorical)
        quotaRing("周剩余", window: weekly, compact: compact, narrow: narrow)
      }
    }.padding(compact ? 6 : 8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .moduleGlassSurface()
  }

  private func antigravityBody(compact: Bool, width: CGFloat) -> some View {
    let a = snapshot.antigravity
    let week = UnifiedUsageFormat.weekBars(end: snapshot.weekEnd ?? a.analytics.todayKey, days: a.analytics.days)
    return GeometryReader { geo in
      let rowHeight = max(1, (geo.size.height - 5) / 2)
      let leadingWidth = max(135, width * 0.43)
      VStack(spacing: 5) {
        HStack(alignment: .top, spacing: 8) {
          groupCard("Gemini", section: a, compact: compact, narrow: width < 410)
            .frame(width: leadingWidth)
          VStack(alignment: .leading, spacing: 4) {
            Text(a.collectionLimited ? "本地 Token · 已采集" : "本地 Token 用量").font(.system(size: 9)).foregroundStyle(theme.muted)
            HStack { metric("今日", a.today, size: compact ? 20 : 25); metric("本月", a.analytics.month, size: compact ? 20 : 25) }
            line("累计 Token", cumulativeText(a.analytics))
          }.padding(6).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .moduleGlassSurface()
        }.frame(height: rowHeight)
        HStack(alignment: .top, spacing: 8) {
          groupCard("Claude/GPT", section: a, compact: compact, narrow: width < 410)
            .frame(width: leadingWidth)
          VStack(alignment: .leading, spacing: 3) {
            HStack {
              Text("近 7 天").font(.system(size: 10, weight: .medium))
              Spacer()
              Text(week?.summary ?? "未同步").font(.system(size: 8)).foregroundStyle(theme.muted)
            }
            UsageWeekChart(week: week, tint: provider.tint)
          }.padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .moduleGlassSurface()
        }.frame(height: rowHeight)
      }
    }
  }

  private func weekTotal(_ bars: [UnifiedWeekDayBar]?) -> String {
    guard let values = bars?.compactMap(\.tokens), !values.isEmpty else { return "—" }
    var total: Int64 = 0
    for value in values {
      let next = total.addingReportingOverflow(value)
      guard !next.overflow else { return "—" }
      total = next.partialValue
    }
    return UnifiedUsageFormat.compactTokens(total) + (values.count < 7 ? " · \(values.count)/7天" : "")
  }

  private func line(_ label: String, _ value: String, preserveLabel: Bool = false) -> some View {
    HStack(spacing: 3) {
      Text(label).font(.system(size: 8.5)).foregroundStyle(theme.muted).lineLimit(1).minimumScaleFactor(0.65)
        .layoutPriority(preserveLabel ? 2 : 0)
      Spacer(minLength: 1)
      Text(value).font(.system(size: 9, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65).layoutPriority(1)
    }.help(label + "：" + value)
  }

  private func spend(_ raw: String?, _ value: Double?, currency: String?) -> String {
    if let value { return UnifiedUsageFormat.money(value, currency: currency) }
    return raw ?? "—"
  }

  private func cost(_ number: Double?, currency: String?) -> String {
    guard let n = number, n.isFinite, n >= 0 else { return "— / 百万" }
    let symbol: String
    switch currency?.uppercased() {
    case "CNY", "RMB": symbol = "¥"
    case "USD": symbol = "$"
    case "EUR": symbol = "€"
    case let code?: symbol = code + " "
    default: symbol = ""
    }
    return "≈ " + symbol + String(format: "%.4f", n) + " / 百万"
  }



  private func deepseekBody(compact: Bool, width: CGFloat, tightHeight: Bool) -> some View {
    let ds = snapshot.deepseek
    let balance = UnifiedUsageFormat.money(ds.rawBalance, currency:ds.rawCurrency)
    return VStack(alignment:.leading,spacing:7) {
      HStack(alignment:.center,spacing:8) {
        VStack(alignment:.leading,spacing:3) {
          Text("官方 API 余额").font(.system(size:10)).foregroundStyle(theme.muted)
          Text(balance).font(.system(size:compact ? 20 : 24,weight:.semibold)).monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
          Text(ds.apiBalanceStale ? "上次有效读数" : (ds.rawBalance == nil ? "在设置中配置 API Key" : "DeepSeek 官方余额接口"))
            .font(.system(size:8)).foregroundStyle(theme.muted).lineLimit(1)
        }.frame(maxWidth:.infinity,alignment:.leading)
        Link(destination:URL(string:"https://platform.deepseek.com/usage")!) {
          HStack(spacing:3) { Text("官方用量"); Image(systemName:"arrow.up.right") }.font(.system(size:9))
        }.buttonStyle(.plain).foregroundStyle(provider.tint)
      }.padding(8).moduleGlassSurface()
      VStack(alignment:.leading,spacing:6) {
        HStack {
          Text("DeepSeek Harness · 云端用量").font(.system(size:10,weight:.medium))
          Spacer()
          Text(ds.collectionLimited ? "授权后记录" : "本机记录").foregroundStyle(theme.muted).font(.system(size:8))
        }
        HStack(spacing:12) {
          metric("今日 Token",ds.today,size:compact ? 17 : 21,detail:nil)
          metric("累计 Token",ds.total,size:compact ? 17 : 21,detail:nil)
        }
        Text("云端会话记录独立于官网消费统计。").font(.system(size:8)).foregroundStyle(theme.muted)
      }.padding(8).frame(maxWidth:.infinity,alignment:.leading).moduleGlassSurface()
      Text("官网消费与请求统计请通过官方用量页查看。").font(.system(size:8)).foregroundStyle(theme.muted)
      Spacer(minLength:0)
    }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
  }

}

/// Exact number in the hover and accessibility projection; never the rounded
/// tick caption. Real zero and an absent observation remain distinct.
enum UsageWeekHover {
  static func value(_ bar: UnifiedWeekDayBar) -> String {
    guard let value = bar.tokens, value >= 0 else { return "未同步" }
    return UnifiedUsageFormat.exactTokens(value) + " Token"
  }

  static func detail(_ bar: UnifiedWeekDayBar) -> String {
    bar.date + " · " + value(bar)
  }
}

#if ISLAND_TEST
private struct UsageHoverAuditDateKey: EnvironmentKey {
  static let defaultValue: String? = nil
}
private struct UsageHoverAuditRoleKey: EnvironmentKey {
  static let defaultValue = "provider"
}
extension EnvironmentValues {
  var usageHoverAuditRole: String {
    get { self[UsageHoverAuditRoleKey.self] }
    set { self[UsageHoverAuditRoleKey.self] = newValue }
  }
  var usageHoverAuditDate: String? {
    get { self[UsageHoverAuditDateKey.self] }
    set { self[UsageHoverAuditDateKey.self] = newValue }
  }
}
#endif

private struct UsageWeekChart: View {
  var week: (bars: [UnifiedWeekDayBar], summary: String)?
  var tint: Color
  var auditRole = "provider"
  @State private var hoveredDate: String?
  #if ISLAND_TEST
  @Environment(\.usageHoverAuditDate) private var auditHoverDate
  @Environment(\.usageHoverAuditRole) private var auditHoverRole
  #endif
  private var activeHoverDate: String? {
    #if ISLAND_TEST
    return hoveredDate ?? (auditHoverRole == auditRole ? auditHoverDate : nil)
    #else
    return hoveredDate
    #endif
  }

  var body: some View {
    ModuleReveal { revealed, animate in
      if let bars = week?.bars {
        let maximum = max(1, bars.compactMap(\.tokens).max() ?? 1)
        HStack(alignment: .bottom, spacing: 5) {
          ForEach(Array(bars.enumerated()), id: \.element.id) { index, bar in
            let hovered = activeHoverDate == bar.date
            VStack(spacing: 3) {
              GeometryReader { geo in
                ZStack(alignment: .bottom) {
                  if let value = bar.tokens {
                    RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(hovered ? 0.18 : 0.10))
                    if value > 0 {
                      RoundedRectangle(cornerRadius: 3).fill(tint)
                        .frame(height: revealed ? max(1, geo.size.height * Double(value)/Double(maximum)) : 0)
                        .animation(ModuleMotion.reveal(index: index, enabled: animate), value: revealed)
                    } else {
                      Rectangle().fill(tint.opacity(0.55)).frame(height: 1)
                    }
                  } else {
                    RoundedRectangle(cornerRadius: 3).strokeBorder(Color.white.opacity(hovered ? 0.42 : 0.16),
                      style: StrokeStyle(lineWidth: 0.7, dash:[2,2]))
                    Text("—").font(.system(size: 8)).foregroundStyle(.secondary).frame(maxHeight: .infinity)
                  }
                }
                .overlay {
                  if hovered {
                    RoundedRectangle(cornerRadius: 3).strokeBorder(tint.opacity(0.82), lineWidth: 1)
                      .allowsHitTesting(false)
                  }
                }
              }.frame(minHeight: 8)
              Text(bar.shortLabel).font(.system(size: 7)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                .frame(height: 9)
                .foregroundStyle(hovered ? tint : (bar.isToday ? .white : ProviderUsageTheme.muted))
            }.frame(maxWidth: .infinity)
              .contentShape(Rectangle())
              .onHover { inside in
                if inside { hoveredDate = bar.date }
                else if hoveredDate == bar.date { hoveredDate = nil }
              }
              .help(UsageWeekHover.detail(bar))
              .accessibilityElement(children: .ignore)
              .accessibilityLabel(UsageWeekHover.detail(bar))
          }
        }.frame(maxHeight: .infinity)
      // Anchored entirely inside the chart, never across an adjacent data group.
      // Short charts retain the date row and do not reflow on hover.
      .overlay(alignment: .top) {
        if let hoveredDate = activeHoverDate, let bar = bars.first(where: { $0.date == hoveredDate }) {
          ViewThatFits(in: .horizontal) {
            Text(UsageWeekHover.detail(bar)).lineLimit(1).fixedSize()
            VStack(spacing: 1) {
              Text(bar.date).foregroundStyle(ProviderUsageTheme.muted)
              Text(UsageWeekHover.value(bar)).lineLimit(1).minimumScaleFactor(0.7)
            }
          }
          .font(.system(size: 8, weight: .medium)).monospacedDigit()
          .padding(.horizontal, 5).padding(.vertical, 3)
          .background(Color(red: 0.09, green: 0.11, blue: 0.13),
            in: RoundedRectangle(cornerRadius: 5))
          .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(tint.opacity(0.5), lineWidth: 0.7))
          .allowsHitTesting(false)
          .accessibilityHidden(true)
        }
      }
      .onDisappear { hoveredDate = nil }
      } else {
        Text("暂无趋势").font(.system(size: 9)).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }
}
