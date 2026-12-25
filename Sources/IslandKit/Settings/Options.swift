import AppKit
import SwiftUI

func resource<T: Decodable>(_ name: String, _ fallback: T) -> T {
  guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
    let data = try? Data(contentsOf: url),
    let result = try? JSONDecoder().decode(T.self, from: data)
  else { return fallback }
  return result
}
let options = resource("Options", [String: [String]]())
let langs = ["", "de", "en", "es-419", "fr", "he", "ja", "ko", "pt-BR", "ru", "zh-Hans", "zh-Hant"]
private enum LabelCache {
  private static let lock = NSLock()
  private static var cachedLang: String?
  private static var table: [String: String] = [:]

  static func lookup(_ title: String, lang: String) -> String {
    lock.lock()
    defer { lock.unlock() }
    if cachedLang != lang {
      cachedLang = lang
      table = autoreleasepool {
        guard let url = Bundle.main.url(forResource: "Labels", withExtension: "json"),
          let data = try? Data(contentsOf: url),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let dict = root[lang] as? [String: String]
        else { return [:] }
        return dict
      }
    }
    return table[title] ?? title
  }
}
func tr(_ title: String) -> String {
  let i = options["language"]?.firstIndex(of: str("language")) ?? 0
  let lang = i > 0 && langs.indices.contains(i)
    ? langs[i] : Bundle.preferredLocalizations(from: Array(langs.dropFirst())).first ?? "zh-Hans"
  let translated = LabelCache.lookup(title,lang:lang)
  return translated == title ? SettingsNavigationLabels.lookup(title,language:lang) ?? title:translated
}
func lead(_ key: String) -> TimeInterval {
  let text = str(key)
  return (Double(text.prefix(while: { $0.isNumber })) ?? 0) * (text.contains("天") ? 86400 : 3600)
}
func usageNumber(_ remaining: Double) -> Int {
  Int((str("ratio") == "剩余量" ? remaining : 100 - remaining).rounded())
}
extension SettingsView {
  func option(_ key: String, _ title: String, choices: [String]? = nil) -> some View {
    let opts = choices ?? options[key] ?? []
    let pick = Binding<String>(
      get: { opts.contains(str(key)) ? str(key) : opts.first ?? "" },
      set: { value in
        guard opts.contains(value) else { return }
        prefs.set(value, forKey: key)
        refresh()
      })
    return HStack {
      label(title)
      Spacer()
      Picker(title, selection: pick) {
        ForEach(opts, id: \.self) { item in
          if key == "screen" && item == opts.dropFirst(2).first { Divider() }
          Text(
            key == "language"
                ? item
                : item == "Built-in Retina Display" && str("language") == "简体中文"
                  ? "内建视网膜显示器" : tr(item)
          ).tag(item)
        }
      }.labelsHidden().fixedSize().pickerStyle(.menu).buttonStyle(.borderless)
    }.frame(minHeight: 37)
  }
  var screenMenu: some View {
    option(
      "screen", "显示器",
      choices: ["主显示器", "跟随焦点"]
        + Array(NSOrderedSet(array: NSScreen.screens.map { $0.localizedName })).compactMap {
          $0 as? String
        })
  }
  func panelSizeSlider(_ axis: ExpandedPanelSize.Axis) -> some View {
    let size = ExpandedPanelSize.read(prefs)
    let selected = axis == .width ? size.width : size.height
    let applied = Int((axis == .width ? s.effectiveExpandedSize.width : s.effectiveExpandedSize.height).rounded())
    let value = Binding<Double>(
      get: {
        let current = ExpandedPanelSize.read(prefs)
        return Double(axis == .width ? current.width : current.height)
      },
      set: {
        ExpandedPanelSize.set(Int($0.rounded()), axis: axis, defaults: prefs)
        refresh()
      })
    return HStack(spacing:10) {
      label(axis.title)
      Spacer(minLength:8)
      Slider(value:value,in:Double(axis.range.lowerBound)...Double(axis.range.upperBound))
        .controlSize(.small).frame(width:145).accessibilityLabel(axis.title)
        .accessibilityValue("\(selected) 点")
      Text(applied == selected ? "\(selected)pt" : "\(selected)pt（当前 \(applied)pt）")
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .accessibilityLabel("\(axis.title) \(selected) 点，当前 \(applied) 点")
        .frame(minWidth:62,alignment:.trailing)
    }.frame(minHeight:39)
  }
  var cardOptions: some View {
    NotchTuningCard { s.onUpdate?() }
  }
  var notificationOptions: some View {
    Group {
      Card("静默场景") {
        focusOption
        Divider()
        toggle("quietLock", "锁屏或屏幕睡眠")
        Divider()
        toggle("quietScreen", "屏幕镜像时静默", "仅检测 macOS 显示器镜像；不检测一般录屏或屏幕共享。")

      }
    }
  }
  var providerOptions: some View {
    Group {
      Card("DeepSeek 开放平台") {
        DeepSeekAccountRow().disabled(!enabled("DSH"))
        Divider()
        HStack {
          label("API Key", "验证后查询账户余额，不调用模型")
          Spacer()
          Button("配置 API Key") { NotificationCenter.default.post(name: .init("App.DeepSeek.Key"), object: nil) }
            .disabled(!enabled("DSH"))
        }
        if !enabled("DSH") {
          Text("DeepSeek 已关闭，暂停官方同步和余额查询，保留历史与现有授权。")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }
  
  var usageOptions: some View {
    Group {
      Card("刘海显示") {
        toggle("compactUsage","收起态显示用量")
      }.id("usage")
      Card("来源与统计") {
        ForEach(agents,id:\.self) { agent in
          HStack {
            icon(agent).resizable().scaledToFit().frame(width:18,height:18)
            toggle("usage." + agent,agentName(agent),"显示此来源的用量明细页，不改变今日总用量。")
              .disabled(!enabled(agent))
          }
          if agent != agents.last { Divider() }
        }
        Divider()
        toggle("resetCard","显示重置卡信息","仅在数据源提供重置卡时显示。")
      }.id("sources")
      menuGlanceOptions.id("menubar")
    }
  }
  func windows(_ key: String) -> some View {
    HStack {
      label("窗口")
      Spacer()
      Toggle("5 小时", isOn: bind(key + "5", true))
      Toggle("7 天及更长", isOn: bind(key + "7", true))
    }.frame(minHeight: 37)
  }
}

extension Store {
  var antigravityMenuGroup: AntigravityReminderWindow.Group? {
    let candidates = items.filter { $0.agent == "Antigravity" }
    let session = CompactPresentation.lead(in: candidates, previous: compactLeadKey, now: Date()) ?? candidates.first
    return session.flatMap { AntigravityReminderWindow.Group.modelGroup($0.model) }
  }
  func limitsFor(_ provider: String) -> [String: Double] {
    if provider == "Antigravity", let group = antigravityMenuGroup {
      return group.select(Usage.shared.values)
    }
    return provider == "Codex" ? limits : [:]
  }
  func resetDatesFor(_ provider: String) -> [String: Date] {
    if provider == "Antigravity", let group = antigravityMenuGroup {
      return group.select(geminiReset)
    }
    return provider == "Codex" ? reset : [:]
  }
  func summary(_ provider: String) -> String {
    if provider == "DSH" {
      let rows = items.filter { $0.agent == "DSH" }
      let route = (CompactPresentation.lead(in: rows, previous: compactLeadKey, now: Date()) ?? all.first(where: { $0.agent == "DSH" }))?.route
      guard let route else { return "待同步" }
      let n = cloudUsage.today
      return route.rawValue + " " + (n.map { $0.formatted(.number.notation(.compactName)) + " tokens" } ?? "—")
    }
    return limitsFor(provider)["5 小时"].map { " \(usageNumber($0))%" } ?? "—"
  }
}
struct NotchTuningCard: View {
  @AppStorage("notchWidthOffset") private var width = 0
  @AppStorage("notchHeightOffset") private var height = 0
  var changed: () -> Void

  var body: some View {
    Card("微调") {
      row("刘海宽度", $width, -20...20)
      Divider()
      row("刘海高度", $height, -3...12)
      Divider()
      Text("如果你的机器贴合不完美，可在此微调刘海尺寸。0 表示使用 macOS API 检测的物理值。")
        .font(.caption).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10)
    }
  }

  private func row(_ title: String, _ value: Binding<Int>, _ range: ClosedRange<Double>) -> some View {
    let slider = Binding<Double>(
      get: { min(range.upperBound, max(range.lowerBound, Double(value.wrappedValue))) },
      set: { number in
        let point = Int(number.rounded())
        guard point != value.wrappedValue else { return }
        value.wrappedValue = point
        changed()
      })
    return VStack(spacing: 12) {
      HStack {
        Text(title).font(.system(size: 13, weight: .medium))
        Spacer()
        if value.wrappedValue != 0 {
          Button { slider.wrappedValue = 0 } label: {
            Image(systemName: "arrow.counterclockwise")
          }.buttonStyle(.plain).help("恢复默认").accessibilityLabel(title + "恢复默认")
        }
        Text(String(value.wrappedValue) + "pt")
          .font(.system(size: 12, design: .monospaced))
          .padding(.horizontal, 8).frame(minWidth: title == "刘海宽度" ? 54 : 46, minHeight: 23, alignment: .trailing)
          .overlay(Capsule().stroke(.primary.opacity(0.15)))
      }
      Slider(value: slider, in: range, step: 1) { Text(title) }
        .labelsHidden().controlSize(.regular)
        .accessibilityValue(String(value.wrappedValue) + "pt")
    }.padding(.vertical, 10)
  }
}

// Process-only: a saved snapshot, API key or sync preference is not proof of login.
private struct DeepSeekAccountRow: View {
  var body: some View {
    let info: (String, Color, String, String) = ("官网查看", .secondary, "官方网页用量请在浏览器查看；应用仅使用公开余额 API。", "打开官网")
    HStack {
      VStack(alignment:.leading,spacing:3) {
        HStack(spacing:8) {
          Text("官网账号").font(.system(size:13))
          HStack(spacing:4) {
            Rectangle().frame(width:5,height:5)
            Text(info.0).font(.system(size:10,weight:.semibold))
          }.foregroundStyle(info.1).padding(.horizontal,6).padding(.vertical,2)
           .background(info.1.opacity(0.12),in:PixelOutline())
        }
        Text(info.2).font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
      }.padding(.vertical,9)
      Spacer()
      Button(info.3) { NotificationCenter.default.post(name:.init("App.DeepSeek.Web"),object:nil) }
    }
  }
}
