import SwiftUI

struct ReminderSchedule {
  static let levels = Array(stride(from: 10, through: 95, by: 5)).map { "\($0)%" }
  static let times = (1...30).reversed().map { "\($0) 天" } + ["12 小时", "6 小时", "3 小时", "1 小时"]
  static func interval(_ text: String) -> TimeInterval {
    (Double(text.prefix(while: { $0.isNumber })) ?? 0) * (text.contains("天") ? 86400 : 3600)
  }
  static func values(_ warning: Bool, in settings: UserDefaults = prefs) -> [String] {
    let keys = warning ? levels : times
    let legacy = warning ? ["\(settings.integer(forKey:"threshold"))%"] :
      ["early","second"].prefix(settings.bool(forKey:"secondEnabled") ? 2 : 1)
        .compactMap { settings.string(forKey:$0) }
    let saved = settings.stringArray(forKey: warning ? "warningLevels" : "expiryTimes") ?? legacy
    return keys.filter(saved.contains)
  }
  static func store(_ entries: [String], warning: Bool, in settings: UserDefaults = prefs) {
    let keys = warning ? levels : times
    settings.set(keys.filter(entries.contains), forKey: warning ? "warningLevels" : "expiryTimes")
  }
}

extension SettingsView {
  func quotaToggle(_ key: String, _ title: String, hasPreview: Bool = true) -> some View {
    let mute = "muteQuota." + key
    return HStack(spacing: 10) {
      label(title)
      Spacer()
      if hasPreview {
        Button {
          CeremonyCoordinator.shared.preview(kind: key)
        } label: { Image(systemName:"play.circle") }
        .accessibilityLabel("预览").help("预览").buttonStyle(.plain)
      }
      Button {
        prefs.set(!flag(mute), forKey:mute)
        refresh()
      } label: { Image(systemName:flag(mute) ? "speaker.slash.fill" : "speaker.wave.2") }
      .accessibilityLabel(title + (flag(mute) ? "、开启提示音" : "、静音提示音"))
      .help(flag(mute) ? "开启提示音" : "静音提示音").buttonStyle(.plain)
      Toggle(title,isOn:bind(key,true)).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }
  }
  func reminderRows(_ warning: Bool) -> some View {
    let choices = warning ? ReminderSchedule.levels : ReminderSchedule.times
    let entries = ReminderSchedule.values(warning)
    let title = warning ? "预警线" : "提前"
    let available = choices.filter { !entries.contains($0) }
    func save(_ values: [String]) {
      ReminderSchedule.store(values, warning:warning)
      refresh()
    }
    return VStack(spacing:0) {
      ForEach(entries,id: \.self) { value in
        HStack {
          label(title)
          Spacer()
          Picker(title,selection:Binding(get:{ value },set:{ v in save(entries.map { $0 == value ? v : $0 }) })) {
            ForEach(choices.filter { $0 == value || available.contains($0) },id: \.self) { choice in
              Text(tr(choice)).tag(choice)
            }
          }.labelsHidden().fixedSize().pickerStyle(.menu)
          Button { save(entries.filter { $0 != value }) } label: { Image(systemName:"minus.circle") }
            .accessibilityLabel(warning ? "删除预警线" : "删除提醒时间").buttonStyle(.plain)
        }.frame(minHeight:37)
      }
      HStack {
        Menu(warning ? "添加预警线…" : "添加提醒时间…") {
          ForEach(available,id: \.self) { value in Button(tr(value)) { save(entries + [value]) } }
        }.fixedSize().disabled(available.isEmpty)
        Spacer()
      }.padding(.vertical,7)
    }
  }
}
