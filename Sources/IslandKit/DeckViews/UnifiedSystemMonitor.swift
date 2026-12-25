import SwiftUI

struct UnifiedSystemMonitorCard: View {
  @ObservedObject var deck = IslandDeck.shared
  @ObservedObject private var alertCenter = IslandAlertCenter.shared
  @State private var showAlertDetails = false
  @Environment(\.deckCardMinHeight) private var viewportHeight
  private let theme = OpenDashboardStyle.self

  init(deck: IslandDeck = .shared, alertCenter: IslandAlertCenter = .shared) {
    self.deck = deck
    self.alertCenter = alertCenter
  }

  var body: some View {
    let sys = deck.snapshot.system
    VStack(spacing: 7) {
      alertSummary(sys)
      if showAlertDetails {
        IslandAlertList(center: alertCenter, normalStatusKnown: sys.healthReadingFresh && sys.level == 0)
      }
      monitor(sys)
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
  }

  private func alertSummary(_ sys: DeckSystemSnapshot) -> some View {
    let active = alertCenter.activeAlerts
    let primary = active.first(where: { $0.severity == .danger }) ?? active.first
    let enabled = alertCenter.preferences.enabled
    let hasReading = sys.hasValues && sys.healthReadingFresh && sys.level == 0
    let tint: Color = !enabled ? theme.secondary : primary?.severity == .danger ? theme.red : primary == nil ? (hasReading ? theme.green : theme.secondary) : theme.amber
    let title = !enabled ? "状态提醒已关闭" : primary.map { $0.severity.label + " · " + $0.title } ?? (hasReading ? "系统状态正常" : "等待有效状态读数")
    let mute = alertCenter.preferences.focusMute ? "专注静音" : alertCenter.preferences.muted ? "已静音" : nil
    return Button {
      showAlertDetails.toggle()
    } label: {
      HStack(spacing: 6) {
        Image(systemName: !enabled ? "bell.slash" : primary?.symbol ?? (hasReading ? "checkmark.shield" : "ellipsis.circle"))
          .foregroundStyle(tint)
        Text(title).font(.system(size: 10, weight: .semibold))
          .foregroundStyle(tint).lineLimit(1).layoutPriority(1)
        if enabled && !active.isEmpty {
          Text("\(active.count) 项").font(.system(size: 9)).foregroundStyle(theme.secondary)
            .monospacedDigit().fixedSize()
        }
        if let mute {
          Label(mute, systemImage: "bell.slash").font(.system(size: 9))
            .foregroundStyle(theme.secondary).lineLimit(1).fixedSize()
        }
        Spacer(minLength: 3)
        Text(showAlertDetails ? "收起" : "详情").font(.system(size: 9, weight: .medium))
          .foregroundStyle(theme.secondary).fixedSize()
        Image(systemName: showAlertDetails ? "chevron.up" : "chevron.down")
          .font(.system(size: 8, weight: .medium)).foregroundStyle(theme.secondary)
      }
      .padding(.horizontal, 8).frame(minHeight: 23)
      .background(tint.opacity(0.075), in: RoundedRectangle(cornerRadius: 7))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(primary.map { $0.title + " · " + $0.detail } ?? "展开状态详情")
    .accessibilityLabel(title + (mute.map { " · " + $0 } ?? ""))
    .accessibilityIdentifier("system-alert-summary")
  }

  private func monitor(_ sys: DeckSystemSnapshot) -> some View {
    GeometryReader { geo in
      let available = max(0, geo.size.width - 8)
      let bottomHeight = max(78, geo.size.height * 0.48 - 9)
      let topHeight = max(74, geo.size.height - bottomHeight - 9)
      VStack(spacing: 9) {
        HStack(alignment: .top, spacing: 8) {
          processor(sys)
            .frame(height: max(1, topHeight - 6), alignment: .topLeading)
            .openDashboardGlassSurface(padding: 3)
            .frame(width: available * 0.5, height: topHeight, alignment: .topLeading)
          VStack(spacing: 3) {
            memory(sys)
            Rectangle().fill(theme.separator).frame(height: 0.5)
            storage(sys)
          }
          .frame(height: max(1, topHeight - 6), alignment: .topLeading)
          .openDashboardGlassSurface(padding: 3)
          .frame(width: available * 0.5, height: topHeight, alignment: .topLeading)
        }
        HStack(alignment: .top, spacing: 8) {
          bottomCard(battery(sys), height: bottomHeight)
          bottomCard(power(sys, compact: bottomHeight < 85), height: bottomHeight)
          bottomCard(fans(sys), height: bottomHeight)
        }.frame(height: bottomHeight)
      }
    }
    .frame(height: max(161, viewportHeight > 0 ? viewportHeight - 33 : 190))
    .help([sys.title, sys.summary].compactMap { $0 }.joined(separator: " · "))
  }

  private func bottomCard<V: View>(_ content: V, height: CGFloat) -> some View {
    content.frame(height: max(1, height - 12), alignment: .topLeading)
      .openDashboardGlassSurface(padding: 6)
      .frame(height: height)
  }

  private func processor(_ sys: DeckSystemSnapshot) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text("处理器").font(.system(size: 11, weight: .medium)).foregroundStyle(theme.secondary)
        Spacer(minLength: 2)
        Text("°C · W").font(.system(size: 8.5)).foregroundStyle(theme.secondary)
      }
      GeometryReader { geo in
        let size = min(50, max(28, (geo.size.width - 1 - 12) * 0.24), max(28, geo.size.height - 4))
        HStack(spacing: 6) {
          processorColumn(name: "CPU", usage: sys.cpuUsage, color: theme.blue, temperature: sys.cpuTemp, power: sys.cpuPower, size: size)
          Rectangle().fill(theme.separator).frame(width: 0.5).padding(.vertical, 3)
          processorColumn(name: "GPU", usage: sys.gpuUsage, color: theme.purple, temperature: sys.gpuTemp, power: sys.gpuPower, size: size)
        }.frame(maxHeight: .infinity)
      }
    }
  }

  private func processorColumn(name: String, usage: Double?, color: Color, temperature: Double?, power: Double?, size: CGFloat) -> some View {
    HStack(spacing: 5) {
      SystemArcGauge(value: usage, label: name, color: color, size: size)
      VStack(alignment: .leading, spacing: 4) {
        VStack(alignment: .leading, spacing: 1) {
          Text("温度").font(.system(size: 8.5)).foregroundStyle(theme.secondary)
          Text(temperature.flatMap { $0.isFinite ? String(format: "%.0f°C", $0) : nil } ?? "—")
            .font(.system(size: 11, weight: .medium)).foregroundStyle(tempColor(temperature))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
        }
        VStack(alignment: .leading, spacing: 1) {
          Text("功耗").font(.system(size: 8.5)).foregroundStyle(theme.secondary)
          Text(watts(power, units: true)).font(.system(size: 11, weight: .medium))
            .foregroundStyle(power == nil ? theme.secondary : theme.green)
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func memory(_ sys: DeckSystemSnapshot) -> some View {
    let normal = sys.memoryPressure == "正常"
    let pressureColor = sys.memoryPressure == nil ? theme.secondary : normal ? theme.green : theme.amber
    return VStack(spacing: 2) {
      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Text("内存").font(.system(size: 11, weight: .medium)).foregroundStyle(theme.secondary)
        Circle().fill(pressureColor).frame(width: 5, height: 5)
        Text("压力" + (sys.memoryPressure ?? "—")).font(.system(size: 8.5)).foregroundStyle(pressureColor).lineLimit(1)
        Spacer(minLength: 2)
        Text(percentText(sys.memoryPercent)).font(.system(size: 21, weight: .semibold))
          .foregroundStyle(theme.primary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
      }
      OpenDashboardProgress(fraction: fraction(sys.memoryPercent), color: pressureColor, height: 5)
    }
  }

  private func storage(_ sys: DeckSystemSnapshot) -> some View {
    let storageRatio = OpenDashboardStyle.ratio(sys.storageUsed.map(Double.init), sys.storageTotal.map(Double.init))
    let used = DeckStatFormatter.bytesUnit(sys.storageUsed, scale: 1e9, digits: 0, unit: " GB")
    let total = DeckStatFormatter.bytesUnit(sys.storageTotal, scale: 1e9, digits: 0, unit: " GB")
    let read = DeckStatFormatter.bytesUnit(sys.diskRead, scale: 1e12, digits: 1, unit: " TB")
    let write = DeckStatFormatter.bytesUnit(sys.diskWritten, scale: 1e12, digits: 1, unit: " TB")
    return VStack(spacing: 2) {
      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Text("存储").font(.system(size: 11, weight: .medium)).foregroundStyle(theme.secondary)
        Text("读 \(read) · 写 \(write)").font(.system(size: 8)).foregroundStyle(theme.secondary)
          .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
        Spacer(minLength: 1)
        Text(percentText(storageRatio.map { $0 * 100 })).font(.system(size: 21, weight: .semibold))
          .foregroundStyle(theme.primary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
      }
      OpenDashboardProgress(fraction: storageRatio, color: theme.cyan, height: 5)
      HStack {
        Text("已用").foregroundStyle(theme.secondary)
        Spacer(minLength: 1)
        Text("\(used) / \(total)").foregroundStyle(theme.primary).monospacedDigit()
      }.font(.system(size: 8.5)).lineLimit(1).minimumScaleFactor(0.65)
    }
  }

  private func battery(_ sys: DeckSystemSnapshot) -> some View {
    let chargingState = sys.charging.map { $0 ? "充电中" : "未充电" } ?? "—"
    let externalState = sys.externalPowerConnected.map { $0 ? "已连接" : "未连接" } ?? "—"
    let tint = sys.charging == nil ? theme.secondary : sys.charging == true ? theme.amber : theme.green
    return VStack(alignment: .leading, spacing: 3) {
      title("电池", trailing: sys.batteryCycles.map { "循环 \($0) 次" } ?? "循环 —")
      Spacer(minLength: 1)
      HStack(spacing: 6) {
        Image(systemName: sys.charging == true ? "bolt.circle.fill" : "bolt.circle")
          .font(.system(size: 19, weight: .light)).foregroundStyle(tint)
        Text(chargingState)
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.65)
      }
      .frame(maxWidth: .infinity, alignment: .center)
      Spacer(minLength: 1)
      Rectangle().fill(theme.separator).frame(height: 0.5)
      kvRow("外部电源", externalState, color: sys.externalPowerConnected == true ? theme.primary : theme.secondary)
    }
    .help(sys.batteryPercent.map { "电池电量 \($0)%" } ?? "电量暂无读数")
  }

  private func power(_ sys: DeckSystemSnapshot, compact: Bool) -> some View {
    VStack(alignment: .leading, spacing: compact ? 2 : 3) {
      title("电源", trailing: "W")
      Spacer(minLength: 1)
      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Text(sys.systemPowerSource == "derivedBatteryFlow" ? "整机估算" : "整机")
          .font(.system(size: 9)).foregroundStyle(theme.secondary).lineLimit(1).minimumScaleFactor(0.65)
        Spacer(minLength: 1)
        Text(watts(sys.systemPower))
          .font(.system(size: compact ? 18 : 21, weight: .semibold))
          .foregroundStyle(sys.systemPower == nil ? theme.secondary : theme.amber)
          .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
      }
      Spacer(minLength: 1)
      Rectangle().fill(theme.separator).frame(height: 0.5)
      HStack(spacing: 4) {
        powerMetric("充电", sys.chargingPower, color: theme.green)
        Rectangle().fill(theme.separator).frame(width: 0.5, height: 23)
        powerMetric("电源输入", sys.adapterPower, color: theme.blue)
      }
    }
    .help(sys.previousSystemPowerWatts.map { "上一笔整机采样：\(watts($0, units: true)) · \(sys.previousSystemPowerTime ?? "—")" } ?? "实时功耗")
  }

  private func powerMetric(_ label: String, _ value: Double?, color: Color) -> some View {
    VStack(alignment: .center, spacing: 2) {
      Text(label).font(.system(size: 8)).foregroundStyle(theme.secondary).lineLimit(1).minimumScaleFactor(0.65)
      Text(watts(value)).font(.system(size: 12, weight: .semibold))
        .foregroundStyle(value == nil ? theme.secondary : color)
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
    }.frame(maxWidth: .infinity)
  }

  private func fans(_ sys: DeckSystemSnapshot) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      title("风扇", trailing: "RPM")
      if sys.fans.isEmpty {
        Text("暂无读数").font(.system(size: 10)).foregroundStyle(theme.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Spacer(minLength: 1)
        ForEach(Array(sys.fans.prefix(2))) { fan in
          fanRow(fan)
          if fan.index == sys.fans.first?.index && sys.fans.count > 1 {
            Spacer(minLength: 2)
          }
        }
        Spacer(minLength: 1)
      }
    }
  }

  private func fanRow(_ fan: DeckFanSnapshot) -> some View {
    let name = fan.index == 0 ? "左风扇" : fan.index == 1 ? "右风扇" : "风扇 \(fan.index + 1)"
    let color = fan.level == 1 || fan.level == 2 ? DeckFormat.levelColor(fan.level) : theme.cyan
    return VStack(alignment: .leading, spacing: 3) {
      HStack(alignment: .firstTextBaseline, spacing: 3) {
        Text(name).font(.system(size: 8)).foregroundStyle(theme.secondary).lineLimit(1).minimumScaleFactor(0.72)
        Spacer(minLength: 1)
        Text(fan.rpm.map { DeckStatFormatter.groupedInt($0) } ?? "—")
          .font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.primary)
          .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
        if let percent = fan.percent {
          Text("\(percent)%")
            .font(.system(size: 8)).foregroundStyle(theme.secondary)
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
      }
      if let percent = fan.percent {
        OpenDashboardProgress(fraction: Double(percent) / 100, color: color, height: 4)
      } else {
        Color.clear.frame(height: 4).help("最大转速未知，仅显示实测 RPM")
      }
    }
  }

  private func title(_ title: String, trailing: String) -> some View {
    HStack(spacing: 3) {
      Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(theme.primary)
      Spacer(minLength: 1)
      Text(trailing).font(.system(size: 8)).foregroundStyle(theme.secondary).monospacedDigit()
    }.lineLimit(1).minimumScaleFactor(0.7)
  }

  private func kvRow(_ label: String, _ value: String, color: Color) -> some View {
    HStack(spacing: 2) {
      Text(label).font(.system(size: 8.5)).foregroundStyle(theme.secondary).lineLimit(1)
      Spacer(minLength: 1)
      Text(value).font(.system(size: 9, weight: .medium)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.65)
    }
  }

  private func tempColor(_ temp: Double?) -> Color {
    guard let temp, temp.isFinite else { return theme.secondary }
    if temp >= 85 { return theme.red }
    if temp >= 70 { return theme.amber }
    return theme.cyan
  }
  private func watts(_ value: Double?, units: Bool = false) -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: "%.1f", value) + (units ? " W" : "")
  }
  private func percentText(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: "%.0f%%", value)
  }
  private func fraction(_ percent: Double?) -> Double? {
    guard let percent, percent.isFinite else { return nil }
    return percent / 100
  }
}

private struct SystemArcGauge: View {
  let value: Double?
  let label: String
  let color: Color
  let size: CGFloat

  var body: some View {
    let fraction = value.flatMap { $0.isFinite ? min(1, max(0, $0 / 100)) : nil }
    ZStack {
      Circle().stroke(OpenDashboardStyle.track, lineWidth: 5)
      ModuleReveal { revealed, animate in
        if let fraction, fraction > 0 {
          Circle().trim(from: 0, to: revealed ? CGFloat(fraction) : 0)
            .stroke(color, style: StrokeStyle(lineWidth: 5, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .animation(ModuleMotion.reveal(index: label == "GPU" ? 1 : 0, enabled: animate), value: revealed)
            .animation(ModuleMotion.update(enabled: animate), value: fraction)
        }
      }
      VStack(spacing: 2) {
        Text(value.flatMap { $0.isFinite ? String(format: "%.0f%%", $0) : nil } ?? "—")
          .font(.system(size: size * 0.28, weight: .semibold)).foregroundStyle(OpenDashboardStyle.primary)
          .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
        Text(label).font(.system(size: 8)).foregroundStyle(OpenDashboardStyle.secondary)
      }
    }
    .frame(width: size, height: size)
  }
}
