import Foundation
import SwiftUI

struct UnifiedWorkCountdownCard: View {
  @ObservedObject var deck = IslandDeck.shared
  @State private var hoveredDay: String?

  init(initialHoverDay: String? = nil) {
    _hoveredDay = State(initialValue: initialHoverDay)
  }

  nonisolated static func chartDetail(_ day: DeckWorkDay) -> String {
    let detail: String
    if let seconds = day.seconds, seconds.isFinite, seconds >= 0, seconds < Double(Int.max) {
      let whole = Int(seconds)
      detail = String(format: "%dh %02dm %02ds", whole / 3600, (whole / 60) % 60, whole % 60)
    } else {
      detail = day.duration.flatMap { $0.isEmpty || $0 == "—" || $0 == "--" ? nil : $0 } ?? "暂无数据"
    }
    return "\(day.date) · \(detail)"
  }

  var body: some View {
    let work = deck.snapshot.work
    let countdown = deck.snapshot.capsule.countdown
    ModuleReveal { revealed, animate in
      OpenDashboardColumns(leading: { workColumn(work, revealed: revealed, animate: animate) },
        trailing: { countdownColumn(countdown, revealed: revealed, animate: animate) })
    }
  }

  private func workColumn(_ work: DeckWorkSnapshot, revealed: Bool, animate: Bool) -> some View {
    let comparison = work.comparison.first
    let comparisonColor = comparison?.hasPrefix("−") == true || comparison?.hasPrefix("-") == true
      ? OpenDashboardStyle.amber : OpenDashboardStyle.green
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 5) {
        Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(OpenDashboardStyle.green)
        Text(work.collectionLimited ? "今日已记录工时" : "今日工时").font(.system(size: 11, weight: .medium)).foregroundStyle(OpenDashboardStyle.secondary)
        Spacer(minLength: 0)
      }
      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Text(OpenDashboardStyle.duration(work.seconds, fallback: work.today))
          .font(.system(size: 27, weight: .semibold))
          .foregroundStyle(OpenDashboardStyle.primary)
          .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
          .layoutPriority(1)
        if let comparison, comparison != "--" {
          Text(comparison).foregroundStyle(comparisonColor)
            .font(.system(size: 11, weight: .medium)).minimumScaleFactor(0.7).lineLimit(1)
        }
        Text("较昨日同期").font(.system(size: 8.5)).foregroundStyle(OpenDashboardStyle.secondary)
          .lineLimit(1).minimumScaleFactor(0.7)
        Spacer(minLength: 0)
      }
      HStack(spacing: 6) {
        Text("本周 \(work.week ?? "—")").foregroundStyle(OpenDashboardStyle.secondary)
        Spacer(minLength: 5)
        Text("本月 \(work.month ?? "—")").foregroundStyle(OpenDashboardStyle.primary)
      }
      .font(.system(size: 10)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
      workChart(work, revealed: revealed, animate: animate)
    }
    .help(work.issue ?? (work.collectionLimited ? "仅显示已记录工时，智能体未采集期间不算零或持续工作。" : "工时统计 · 按自然日"))
  }

  private func workChart(_ work: DeckWorkSnapshot, revealed: Bool, animate: Bool) -> some View {
    let days = Array(work.recentDays.sorted { $0.date < $1.date }.suffix(7))
    let scale = max(1, days.compactMap(\.seconds).filter { $0.isFinite && $0 >= 0 }.max() ?? 1)
    let todayID = work.weekEnd ?? days.last?.id
    return VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: 3) {
        Text("近 7 天 · 工时").font(.system(size: 10, weight: .medium))
          .foregroundStyle(OpenDashboardStyle.primary).lineLimit(1)
        Spacer(minLength: 1)
        if let day = days.first(where: { $0.id == hoveredDay }) {
          Text(Self.chartDetail(day)).font(.system(size: 8.5, weight: .medium)).monospacedDigit()
            .foregroundStyle(OpenDashboardStyle.primary).lineLimit(1).minimumScaleFactor(0.65)
        }
      }
      if days.isEmpty {
        Text(work.issue ?? "暂无工时记录").font(.system(size: 9)).foregroundStyle(OpenDashboardStyle.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        GeometryReader { geo in
          let barArea = max(1, geo.size.height - 35)
          ZStack(alignment: .bottom) {
            VStack {
              Rectangle().fill(OpenDashboardStyle.separator).frame(height: 0.5)
              Spacer(minLength: 0)
              Rectangle().fill(OpenDashboardStyle.separator).frame(height: 0.5)
              Spacer(minLength: 0)
              Rectangle().fill(OpenDashboardStyle.separator).frame(height: 0.5)
            }.padding(.bottom, 11)
            HStack(alignment: .bottom, spacing: 5) {
              ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                let isToday = day.id == todayID
                let hovered = day.id == hoveredDay
                let valid = day.seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                VStack(spacing: 2) {
                  Spacer(minLength: 0)
                  durationLabel(OpenDashboardStyle.duration(valid, fallback: day.duration))
                    .font(.system(size: 7.5)).monospacedDigit()
                    .foregroundStyle(isToday ? OpenDashboardStyle.primary : OpenDashboardStyle.secondary)
                  if let valid {
                    let height = valid == 0 ? 1 : max(1, barArea * CGFloat(valid / scale))
                    RoundedRectangle(cornerRadius: 3)
                      .fill(isToday || hovered ? OpenDashboardStyle.green : OpenDashboardStyle.mutedGreen)
                      .frame(height: height)
                      .animation(ModuleMotion.update(enabled: animate), value: height)
                      .scaleEffect(x: 1, y: valid == 0 || revealed ? 1 : 0, anchor: .bottom)
                      .animation(ModuleMotion.reveal(index: index, enabled: animate), value: revealed)
                  } else {
                    Rectangle().strokeBorder(OpenDashboardStyle.secondary.opacity(hovered ? 1 : 0.6), style: StrokeStyle(lineWidth: 0.6, dash: [2]))
                      .frame(height: 2)
                  }
                  Text(OpenDashboardStyle.shortDate(day.date)).font(.system(size: 7.5))
                    .foregroundStyle(isToday ? OpenDashboardStyle.primary : OpenDashboardStyle.secondary)
                    .lineLimit(1).minimumScaleFactor(0.65)
                }
                .frame(maxWidth: .infinity)
                .background(hovered ? Color.white.opacity(0.035) : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
                .onHover { inside in
                  if inside { hoveredDay = day.id }
                  else if hoveredDay == day.id { hoveredDay = nil }
                }
                .help(Self.chartDetail(day))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.chartDetail(day))
              }
            }
          }
        }
      }
    }
    .openDashboardGlassSurface(padding: 6)
  }

  private func durationLabel(_ full: String) -> some View {
    let parts = full.split(separator: " ", maxSplits: 1).map(String.init)
    return ViewThatFits(in: .horizontal) {
      Text(full).lineLimit(1).fixedSize(horizontal: true, vertical: false)
      VStack(spacing: 0) {
        ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
          Text(part).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        }
      }.accessibilityLabel(full)
    }
  }

  private func readingRow(_ label: String, _ value: String?, color: Color = OpenDashboardStyle.primary) -> some View {
    HStack(spacing: 4) {
      Text(label).font(.system(size: 9.5)).foregroundStyle(OpenDashboardStyle.secondary).lineLimit(1)
      Spacer(minLength: 2)
      Text(value ?? "—").font(.system(size: 9.5, weight: .medium)).foregroundStyle(color)
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
    }
  }

  private func countdownColumn(_ countdown: DeckCountdownSnapshot, revealed: Bool, animate: Bool) -> some View {
    let fraction = OpenDashboardStyle.countdownFraction(countdown)
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 4) {
        Text("目标倒计时").font(.system(size: 11, weight: .medium)).foregroundStyle(OpenDashboardStyle.secondary)
        Spacer(minLength: 2)
        Button {
          OpenDashboardAction.perform(.editCountdown, enabled: true, send: deck.sendDevice)
        } label: {
          Label("编辑日期", systemImage: "calendar")
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(OpenDashboardStyle.purple)
            .padding(.horizontal, 6).frame(minHeight: 20)
            .background(OpenDashboardStyle.purple.opacity(0.10), in: Capsule())
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
          .help("修改目标日期")
          .accessibilityIdentifier("dashboard-action-calendar")
      }
      GeometryReader { geometry in
        let size = max(1, min(geometry.size.width, geometry.size.height, 88) - 5)
        ZStack {
          Circle().stroke(OpenDashboardStyle.track, lineWidth: 6)
          if let fraction, fraction > 0 {
            Circle().trim(from: 0, to: CGFloat(revealed ? fraction : 0))
              .stroke(OpenDashboardStyle.purple, style: StrokeStyle(lineWidth: 6, lineCap: .round))
              .rotationEffect(.degrees(-90))
              .animation(ModuleMotion.update(enabled: animate), value: fraction)
              .animation(ModuleMotion.reveal(enabled: animate), value: revealed)
          }
          VStack(spacing: 2) {
            Text(countdown.days.map { "\($0) 天" } ?? "—")
              .font(.system(size: min(23, size * 0.26), weight: .bold)).monospacedDigit()
              .foregroundStyle(OpenDashboardStyle.primary).lineLimit(1).minimumScaleFactor(0.6)
            Text(countdown.cycleDays.map { "剩余 / \($0) 天" } ?? "尚无周期")
              .font(.system(size: 8)).foregroundStyle(OpenDashboardStyle.secondary).lineLimit(1)
              .minimumScaleFactor(0.7)
          }.padding(5)
        }
        .frame(width: size, height: size)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .frame(minHeight: 50)
      VStack(spacing: 6) {
        readingRow("目标日期", countdown.target.map { String($0.prefix(10)) })
        readingRow("已运行", countdown.elapsed.map { "\($0) 天" })
        readingRow("圆环剩余", {
          guard let days = countdown.days, let cycle = countdown.cycleDays else { return nil }
          return "\(days) / \(cycle) 天"
        }(), color: OpenDashboardStyle.purple)
      }
      .openDashboardGlassSurface(padding: 6)
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}
