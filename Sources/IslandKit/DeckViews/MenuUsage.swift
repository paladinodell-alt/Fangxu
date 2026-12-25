import AppKit
import SwiftUI

/// Menu-bar visibility is independent of collapsed and expanded detail display.
enum MenuUsageVisibility {
  static var visibleAgents: [String] {
    guard flag("menuUsage") else { return [] }
    return agents.filter { enabled($0) && flag("glanceVisible." + $0) }
  }
}

enum GlanceLayout: String, CaseIterable {
  case tight = "最紧的那个额度"
  case countdown = "最紧的额度 + 剩多久"
  case stacked = "两个额度，上下叠放"
  case side = "两个额度，左右并排"

  static func mode(_ name: String) -> Self {
    Self(rawValue: str("glance." + name)) ?? .tight
  }
}

struct MenuReading: Equatable {
  let title: String
  let detail: String
  let stacked: Bool

  static func quota(_ values: [String: Double], dates: [String: Date], mode: GlanceLayout,
                    now: Date = Date()) -> Self {
    let windows = ["5 小时", "每周"].compactMap { key -> (String, Double, Date?)? in
      guard let value = values[key], (0...100).contains(value),
            dates[key].map({ $0 > now }) ?? true else { return nil }
      return (key, value, dates[key])
    }
    guard let tight = windows.min(by: { $0.1 < $1.1 }) else {
      return Self(title: "—", detail: "暂无有效额度", stacked: false)
    }
    func countdown(_ reset: Date?) -> String {
      guard let reset else { return "" }
      let mins = Int(reset.timeIntervalSince(now) / 60)
      if mins >= 1440 { return " \(mins / 1440)d\(mins % 1440 / 60)h" }
      if mins >= 60 { return " \(mins / 60)h\(mins % 60)m" }
      return mins < 1 ? " <1m" : " \(mins)m"
    }
    let detail = windows.map { "\($0.0) \(str("ratio")) \(usageNumber($0.1))%\(countdown($0.2))" }
      .joined(separator: " · ")
    let dual = windows.count > 1 && (mode == .side || mode == .stacked)
    let title = dual
      ? windows.map { "\(usageNumber($0.1))%" }.joined(separator: mode == .side ? " · " : "\n")
      : "\(usageNumber(tight.1))%" + (mode == .countdown ? countdown(tight.2) : "")
    return Self(title: title, detail: detail, stacked: dual && mode == .stacked)
  }

  // NSStatusBarButton uses a single-line title baseline, even for multiline attributed titles.
  func stackedImage(icon: NSImage?) -> NSImage {
    let rows = title.components(separatedBy: "\n")
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold),
      .foregroundColor: NSColor.black
    ]
    let width = ceil(rows.map { ($0 as NSString).size(withAttributes: attrs).width }.max() ?? 0)
    let inset: CGFloat = icon == nil ? 0 : 18
    let image = NSImage(size: NSSize(width: inset + width, height: 20), flipped: false) { _ in
      icon?.draw(in: NSRect(x: 0, y: 2, width: 15, height: 15))
      for (i,row) in rows.enumerated() {
        let size = (row as NSString).size(withAttributes: attrs)
        let x = inset + (width - size.width) / 2
        let y = CGFloat(15 - 10 * i) - size.height / 2
        (row as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
      }
      return true
    }
    image.isTemplate = true
    return image
  }
}

extension SettingsView {
  var menuGlanceOptions: some View {
    Card("菜单栏") {
      toggle("menuUsage", "在菜单栏显示用量", "点图标打开用量，右键可设置或隐藏。")
      Divider()
      option("ratio","菜单栏百分比口径")
      if flag("menuUsage") {
        ForEach(agents, id: \.self) { name in
          Divider()
          let available = enabled(name)
          HStack {
            Toggle(agentName(name), isOn: bind("glanceVisible." + name, true))
              .toggleStyle(.checkbox).disabled(!available)
            Spacer()
            if !available {
              Text("请先开启智能体集成").foregroundStyle(.secondary).font(.caption)
            } else if name != "DSH" {
              Picker("显示", selection: bind("glance." + name, GlanceLayout.tight.rawValue)) {
                ForEach(GlanceLayout.allCases, id: \.self) { mode in
                  Text(mode.rawValue).tag(mode.rawValue)
                }
              }.labelsHidden().fixedSize().disabled(!flag("glanceVisible." + name))
            } else {
              Text("当前模型来源 · 今日用量").font(.caption).foregroundStyle(.secondary)
            }
          }.frame(minHeight: 38)
        }
      }
    }
  }
}
