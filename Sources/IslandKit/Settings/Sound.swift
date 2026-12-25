import AppKit
import SwiftUI
import UniformTypeIdentifiers

let soundKeys = [
  "startSound", "doneSound", "errorSound", "askSound", "contextSound", "idleSound",
  "warnSound", "refreshedSound", "cardSound", "burstSound",
]

/// Stable legacy values in existing preferences, not product display names.
enum BuiltInChimeIdentity {
  static let defaultSelection = "方序默认"
  static let resourcePrefix = "fangxu:"
}

struct BuiltInChimeOption: Identifiable {
  let id: String
  let title: String
  let resource: String
}

let builtInChimeOptions: [BuiltInChimeOption] = [
  .init(id: "fangxu:startSound", title: "会话开始", resource: "startSound"),
  .init(id: "fangxu:doneSound", title: "任务完成", resource: "doneSound"),
  .init(id: "fangxu:errorSound", title: "任务错误", resource: "errorSound"),
  .init(id: "fangxu:askSound", title: "需要审批", resource: "askSound"),
  .init(id: "fangxu:confirmSound", title: "简短确认音", resource: "confirmSound"),
  .init(id: "fangxu:contextSound", title: "上下文限制", resource: "contextSound"),
  .init(id: "fangxu:idleSound", title: "闲置提醒", resource: "idleSound"),
  .init(id: "fangxu:warnSound", title: "额度即将用完", resource: "warnSound"),
  .init(id: "fangxu:refreshedSound", title: "额度已刷新", resource: "refreshedSound"),
  .init(id: "fangxu:cardSound", title: "重置卡到账", resource: "cardSound"),
  .init(id: "fangxu:burstSound", title: "连续提交检测", resource: "burstSound"),
  .init(id: "fangxu:onboarding-ceremony", title: "开场演示", resource: "onboarding-ceremony"),
  .init(id: "fangxu:quota-card-arrival", title: "重置卡到账 · 仪式音", resource: "quota-card-arrival"),
  .init(id: "fangxu:quota-card-expiry", title: "重置卡即将过期 · 仪式音", resource: "quota-card-expiry"),
  .init(id: "fangxu:quota-refill", title: "额度恢复 · 仪式音", resource: "quota-refill"),
]

/// Dedicated, approved reminder clips. Selection depends on the typed
/// event kind and canonical source key, never the translated title/detail.
enum ReminderTone: String, CaseIterable, Identifiable {
  case warning = "reminder-system-warning"
  case danger = "reminder-system-danger"
  case lowBattery = "reminder-low-battery"
  case charging = "reminder-power-charging"
  case full = "reminder-charge-complete"
  case disconnected = "reminder-disconnected"
  case reconnected = "reminder-reconnected"
  case note = "reminder-note"

  var id: String { rawValue }
  var title: String {
    switch self {
    case .warning: return "系统预警"
    case .danger: return "系统危险"
    case .lowBattery: return "本机低电量"
    case .charging: return "接电及开始充电"
    case .full: return "充满提示"
    case .disconnected: return "断连及拔掉电源"
    case .reconnected: return "重新连接"
    case .note: return "便签提醒"
    }
  }

  static func resolve(kind: String, sourceKey: String?) -> Self? {
    let parts = sourceKey?.split(separator: ":", omittingEmptySubsequences: false).map(String.init) ?? []
    let alertKind = parts.count == 2 && parts[0] == "system" ? IslandAlertKind(rawValue: parts[1]) : nil
    switch kind {
    case "systemDanger":
      // Danger always wins, including a critically low battery.
      return .danger
    case "systemWarning":
      switch alertKind {
      case .systemBattery?: return .lowBattery
      default: return .warning
      }
    case "systemRecovery":
      // Only these real disconnect recoveries produce reconnect ceremonies.
      return alertKind?.notifiesOnRecovery == true ? .reconnected : nil
    case "systemInfo":
      guard parts.count == 3, parts[0] == "power",
            let source = IslandPowerSource(rawValue: parts[1]),
            let power = IslandPowerNotice.Kind(rawValue: parts[2]) else { return nil }
      switch power {
      case .charging: return .charging
      case .full: return .full
      case .powerConnected: return source == .mac ? .charging : nil
      case .powerDisconnected: return source == .mac ? .disconnected : nil
      }
    case "noteReminder":
      return sourceKey == "note:daily" ? .note : nil
    default: return nil
    }
  }
}

let builtInChimeResources: Set<String> = Set(
  soundKeys + ["confirmSound", "onboarding-ceremony", "quota-card-arrival", "quota-card-expiry", "quota-refill"]
    + ReminderTone.allCases.map(\.rawValue)
)
/// Only one audible session change per merge; a start/idle chime must never
/// immediately stop an approval/error chime from the same observation batch.
enum SessionSoundPolicy {
  static func bestEvent(rows: [Item], mode: String, front: String?,
                        enabled: (String) -> Bool) -> String? {
    var chosen: (priority: Int, event: String)?
    for row in rows {
      guard row.silent != true || row.phase.waiting else { continue }
      let candidate: (priority: Int, event: String)
      switch row.phase {
      case .approve, .ask, .failed:
        guard ApprovalPolicy.shouldNotify(agent:row.agent, phase:row.phase, mode:mode,
          front:front, locked:false, quietLock:false, quietMirror:false, mirrored:false) else { continue }
        candidate = row.phase.waiting ? (3, "askSound") : (2, "errorSound")
      case .busy:
        guard row.cue != "compact" else { continue }
        candidate = (1, "startSound")
      case .ready:
        candidate = (0, "idleSound")
      case .done:
        continue  // Deliberately silent; its audio clip remains selectable.
      }
      if enabled(candidate.event), chosen.map({ candidate.priority > $0.priority }) ?? true {
        chosen = candidate
      }
    }
    return chosen?.event
  }
}
enum SoundBank {
  static var ceremony: NSSound?
  static func stopCeremony() {
    ceremony?.stop()
    ceremony = nil
  }
  static func chime(_ event: String) {
    guard builtInChimeResources.contains(event) else { return }
    guard let url = Bundle.main.url(forResource: event, withExtension: "wav"),
      let sound = NSSound(contentsOf: url, byReference: false)
    else { return }
    sound.volume = currentVolume
    if event == "onboarding-ceremony" {
      stopCeremony()
      ceremony = sound
    } else {
      player?.stop()
      player = sound
    }
    sound.play()
  }
  static func ceremonySpec(for kind: String, sourceKey: String? = nil) -> (prefKey: String?, muteKey: String?, resource: String)? {
    switch kind {
    case "refill": return ("refreshedSound", "muteQuota.refill", "quota-refill")
    case "cardArrival": return ("cardSound", "muteQuota.cardArrival", "quota-card-arrival")
    case "cardExpiry": return ("warnSound", "muteQuota.cardExpiry", "quota-card-expiry")
    case "warn": return ("warnSound", "muteQuota.warn", "quota-card-expiry")
    default: return ReminderTone.resolve(kind: kind, sourceKey: sourceKey).map { (nil, nil, $0.rawValue) }
    }
  }
  /// Resolve the same saved built-in selection in regular and ceremony paths.
  /// The legacy selection IDs are storage keys, not filenames supplied by a user.
  static func resourceForSelection(_ name:String, defaultResource:String) -> String? {
    let resource: String
    if name == BuiltInChimeIdentity.defaultSelection { resource = defaultResource }
    else if name.hasPrefix(BuiltInChimeIdentity.resourcePrefix) {
      resource = String(name.dropFirst(BuiltInChimeIdentity.resourcePrefix.count))
    } else { return nil }
    return builtInChimeResources.contains(resource) ? resource : nil
  }
  static func defaultPreviewResource(for event:String) -> String {
    switch event {
    case "warnSound": return "quota-card-expiry"
    case "refreshedSound": return "quota-refill"
    case "cardSound": return "quota-card-arrival"
    default: return event
    }
  }
  static func ceremonySoundAllowed(preview: Bool, muted: @autoclosure () -> Bool,
                                   focused: @autoclosure () -> Bool, eventMuted: @autoclosure () -> Bool) -> Bool {
    !eventMuted() && (preview || (!muted() && !focused()))
  }
  static func playCeremony(_ kind: String, sourceKey: String? = nil, preview: Bool = false) {
    stopCeremony()
    guard let spec = ceremonySpec(for: kind, sourceKey: sourceKey),
          ceremonySoundAllowed(preview: preview, muted: muted, focused: QuietScene.focus,
            eventMuted: spec.muteKey.map { flag($0) } ?? false) else { return }
    let name = spec.prefKey.map { prefs.string(forKey: $0) ?? BuiltInChimeIdentity.defaultSelection } ?? BuiltInChimeIdentity.defaultSelection
    guard !name.isEmpty, name != "关闭" else { return }
    let snd: NSSound?
    if let resource = resourceForSelection(name,defaultResource:spec.resource) {
      snd = Bundle.main.url(forResource:resource, withExtension: "wav")
        .flatMap { NSSound(contentsOf: $0, byReference: false) }
    } else {
      snd = loadSound(named: name)
    }
    guard let snd else { return }
    snd.volume = currentVolume
    ceremony = snd
    snd.play()
  }
  private static var currentVolume: Float {
    let vol = prefs.object(forKey: "volume") == nil ? 0.3 : prefs.double(forKey: "volume")
    return Float(vol.isFinite ? min(max(vol, 0), 1) : 0.3)
  }
  private static func loadSound(named name: String) -> NSSound? {
    if builtIn.contains(name) {
      guard let named = NSSound(named:NSSound.Name(name)) else { return nil }
      return (named.copy() as? NSSound) ?? named
    }
    guard imported().contains(name) else { return nil }
    guard let audio = try? PublicSourceSafety.readRegular(dir.appendingPathComponent(name), maxBytes:8 * 1024 * 1024),
          let sound = NSSound(data:audio), sound.duration.isFinite, (0...30).contains(sound.duration) else { return nil }
    return sound
  }
  static let dir = base.appendingPathComponent("Sounds", isDirectory: true)
  static let builtIn = [
    "Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse", "Ping", "Pop", "Purr",
    "Sosumi", "Submarine", "Tink",
  ]
  private static let exts: Set<String> = ["aif", "aiff", "caf", "m4a", "mp3", "wav"]
  private static var player: NSSound?

  static var muted: Bool {
    if prefs.object(forKey: "audio") != nil, !flag("audio") { return true }
    guard flag("quietOn") else { return false }
    let h = Calendar.current.component(.hour, from: Date())
    let s = prefs.object(forKey: "quietStart") == nil ? 22 : num("quietStart")
    let e = prefs.object(forKey: "quietEnd") == nil ? 8 : num("quietEnd")
    return isQuiet(hour: h, start: s, end: e)
  }

  static func isQuiet(hour h: Int, start s: Int, end e: Int) -> Bool {
    s != e && (s < e ? (h >= s && h < e) : (h >= s || h < e))
  }

  static func imported(in directory: URL = dir) -> [String] {
    (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]))?
      .filter {
        guard exts.contains($0.pathExtension.lowercased()),
          let info = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return info.isRegularFile == true && info.isSymbolicLink != true
      }
      .map(\.lastPathComponent).sorted() ?? []
  }

  static func add(_ src: URL, to directory: URL = dir) throws -> String {
    guard exts.contains(src.pathExtension.lowercased()) else { throw CocoaError(.fileReadUnsupportedScheme) }
    let data = try PublicSourceSafety.readRegular(src,maxBytes:8 * 1024 * 1024)
    guard let audio = NSSound(data:data), audio.duration.isFinite, audio.duration > 0, audio.duration <= 30 else {
      throw CocoaError(.fileReadCorruptFile)
    }
    try fm.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    let stem = "音效-" + UUID().uuidString
    let dst = directory.appendingPathComponent(stem+"."+src.pathExtension.lowercased())
    try PublicSourceSafety.writeRegular(data,to:dst)
    return dst.lastPathComponent
  }

  @discardableResult
  static func importFiles() -> [String] {
    let p = NSOpenPanel()
    p.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
    p.allowsMultipleSelection = true
    p.canChooseDirectories = false
    p.prompt = "导入"
    guard p.runModal() == .OK else { return [] }
    var imported: [String] = []
    for src in p.urls {
      do { imported.append(try add(src)) } catch { NSApp.presentError(error) }
    }
    return imported
  }

  static func remove(_ name: String, in directory: URL = dir, settings: UserDefaults = prefs) throws {
    guard imported(in: directory).contains(name) else { return }
    try fm.trashItem(at: directory.appendingPathComponent(name), resultingItemURL: nil)
    for key in soundKeys where settings.string(forKey: key) == name {
      settings.removeObject(forKey: key)
    }
  }

  static func verify() throws {
    for start in 0..<24 {
      for end in 0..<24 {
        for hour in 0..<24 {
          let expected = (hour - start + 24) % 24 < (end - start + 24) % 24
          precondition(isQuiet(hour: hour, start: start, end: end) == expected)
        }
      }
    }
    let id = "island-sound-test-" + UUID().uuidString
    let directory = fm.temporaryDirectory.appendingPathComponent(id)
    let settings = UserDefaults(suiteName: id)!
    defer { settings.removePersistentDomain(forName: id); try? fm.removeItem(at: directory) }
    let source = Bundle.main.url(forResource: "askSound", withExtension: "wav")!
    let first = try add(source, to: directory)
    let second = try add(source, to: directory)
    precondition(first == "askSound.wav" && second == "askSound-1.wav")
    precondition(Set(imported(in: directory)) == [first, second])
    let corrupt = directory.appendingPathComponent("broken.wav")
    try Data("not audio".utf8).write(to: corrupt)
    precondition((try? add(corrupt, to: directory)) == nil)
    settings.set(first, forKey: "askSound")
    settings.set(first, forKey: "doneSound")
    settings.set(second, forKey: "errorSound")
    try remove(first, in: directory, settings: settings)
    precondition(!imported(in: directory).contains(first))
    precondition(settings.string(forKey: "askSound") != first && settings.string(forKey: "doneSound") != first)
    precondition(settings.string(forKey: "errorSound") == second && fm.fileExists(atPath: source.path))
    print("13824 quiet-hour cases, import, collision, bad audio, trash and selection reset passed")
  }

  static func play(_ event: String, preview: Bool = false, customFile: Bool = false) {
    let name = customFile ? event : str(event)
    guard !name.isEmpty, name != "关闭", preview || !muted else { return }
    if let resource = resourceForSelection(name,defaultResource:preview ? defaultPreviewResource(for:event):event) {
      chime(resource)
      return
    }
    guard let snd = loadSound(named: name) else { return }
    player?.stop()
    snd.volume = currentVolume
    player = snd
    snd.play()
  }
}

struct SoundOptions: View {
  enum Page { case events, management }
  let page: Page
  let auditMode: Bool
  init(page: Page = .events,auditMode: Bool = false) {
    self.page = page; self.auditMode = auditMode
    _custom = State(initialValue: auditMode ? [] : SoundBank.imported())
  }
  @AppStorage("audio") private var audio = true
  @AppStorage("volume") private var volume = 0.3
  @AppStorage("quietOn") private var quietOn = false
  @AppStorage("quietStart") private var quietStart = 22
  @AppStorage("quietEnd") private var quietEnd = 8
  @State private var custom: [String]
  @State private var rev = 0

  var body: some View {
    VStack(spacing:14) {
      if page == .events {
      Card("声音") {
        toggleRow("启用音效", $audio)
        Divider()
        HStack(spacing: 12) {
          Text("音量")
          Slider(value: Binding(get: { SettingsVolumePolicy.normalized(volume) },
                                set: { volume = SettingsVolumePolicy.normalized($0) }), in: 0...1).disabled(!audio)
          Text("\(SettingsVolumePolicy.percent(volume))%").monospacedDigit().foregroundStyle(.secondary).frame(
            width: 38, alignment: .trailing)
        }.frame(height: 45)
      }.id("audio")
      soundCard(
        "会话事件音效",
        [
          ("会话开始", "startSound", "Pop"),
          ("任务错误", "errorSound", "Basso"),
          ("审批或提问", "askSound", BuiltInChimeIdentity.defaultSelection),
          ("上下文限制", "contextSound", "Tink"),
          ("闲置提醒", "idleSound", "Purr"),
        ]).id("events")
      soundCard(
        "用量与额度音效",
        [
          ("额度即将用完", "warnSound", "Sosumi"), ("额度已刷新", "refreshedSound", "Submarine"),
          ("重置卡到账", "cardSound", BuiltInChimeIdentity.defaultSelection),
        ]).id("quota")
      Card("系统与便签提醒音") {
        Text("按真实事件自动匹配，跟随全局音量和静默设置。以下仅试听，不触发事件。")
          .font(.caption).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 8) {
          ForEach(ReminderTone.allCases) { tone in
            Button {
              if !auditMode { SoundBank.chime(tone.rawValue) }
            } label: {
              HStack(spacing: 8) {
                Image(systemName: "play.fill").font(.system(size: 10, weight: .semibold))
                  .frame(width: 24, height: 24).background(Circle().fill(.quaternary))
                Text(tone.title).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
              }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("试听" + tone.title).accessibilityLabel("试听" + tone.title)
          }
        }
        .padding(.vertical, 4)
      }.id("reminderTones")
      } else {
      Card("自定义音效") {
        HStack {
          Text("已导入 \(custom.count) 个音频").foregroundStyle(.secondary)
          Spacer()
          Button("导入音频…") {
            SoundBank.importFiles()
            custom = SoundBank.imported()
          }
        }.frame(height: 45)
        Divider()
        HStack {
          Text("音效文件目录")
          Spacer()
          Button("在访达中打开") {
            try? fm.createDirectory(at: SoundBank.dir,withIntermediateDirectories:true)
            NSWorkspace.shared.open(SoundBank.dir)
          }
        }.frame(height:42)
        ForEach(custom, id: \.self) { name in
          Divider()
          HStack(spacing: 8) {
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer()
            previewButton(name, customFile: true)
            Button(role: .destructive) {
              do { try SoundBank.remove(name) } catch { NSApp.presentError(error) }
              rev += 1
              custom = SoundBank.imported()
            } label: {
              Image(systemName: "trash").font(.caption)
            }.buttonStyle(.plain).foregroundStyle(.secondary).help("删除")
          }.frame(height: 45)
        }
      }.id("custom")
      Card("静音") {
        toggleRow("在指定时段内静音", $quietOn)
        Divider()
        HStack(spacing: 10) {
          Text(quietStart > quietEnd ? "静音时段（跨午夜）" : "静音时段")
          Spacer()
          hourPicker($quietStart)
          Text("至").foregroundStyle(.secondary)
          hourPicker($quietEnd)
        }.frame(height: 45).disabled(!quietOn).opacity(quietOn ? 1 : 0.5)
      }.id("schedule")
      }
    }
  }

  private func soundCard(_ title: String, _ items: [(String, String, String)]) -> some View {
    Card(title) {
      ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
        if idx > 0 { Divider() }
        soundRow(item.0, item.1, item.2)
      }
    }
  }

  private func toggleRow(_ title: String, _ on: Binding<Bool>) -> some View {
    HStack {
      Text(tr(title))
      Spacer()
      Toggle("", isOn: on).labelsHidden().toggleStyle(.switch)
    }.frame(height: 45)
  }

  private func soundRow(_ title: String, _ key: String, _ fallback: String) -> some View {
    let sel = Binding(
      get: {
        _ = rev
        let v = str(key)
        return v.isEmpty ? fallback : v
      },
      set: { value in
        if value == "__import" {
          let added = SoundBank.importFiles()
          custom = SoundBank.imported()
          if let first = added.first { prefs.set(first, forKey: key) }
        } else {
          prefs.set(value, forKey: key)
        }
        rev += 1
      }
    )
    return HStack(spacing: 10) {
      Text(tr(title))
      Spacer()
      Picker("", selection: sel) {
        Text(verbatim: ProductPresentation.displayName + " 内置音效").tag(BuiltInChimeIdentity.defaultSelection)
        Text(tr("关闭")).tag("关闭")
        Divider()
        ForEach(builtInChimeOptions) { option in
          Text(option.title).tag(option.id)
        }
        Divider()
        ForEach(SoundBank.builtIn, id: \.self) { Text("Apple · " + $0).tag($0) }
        if ![BuiltInChimeIdentity.defaultSelection, "关闭"].contains(sel.wrappedValue),
          !SoundBank.builtIn.contains(sel.wrappedValue), !custom.contains(sel.wrappedValue),
          !builtInChimeOptions.contains(where:{$0.id == sel.wrappedValue}) {
          Text("自定义 —（文件缺失）").tag(sel.wrappedValue).disabled(true)
        }
        if !custom.isEmpty {
          Divider()
          ForEach(custom, id: \.self) { Text($0).tag($0) }
        }
        Divider()
        Text("导入音效…").tag("__import")
      }.labelsHidden().fixedSize().pickerStyle(.menu)
      previewButton(key)
    }.frame(height: 45)
  }

  private func previewButton(_ name: String, customFile: Bool = false) -> some View {
    Button {
      SoundBank.play(name, preview: true, customFile: customFile)
    } label: {
      Image(systemName: "play.fill").font(.system(size: 10, weight: .semibold))
        .frame(width: 24, height: 24).background(Circle().fill(.quaternary))
    }.buttonStyle(.plain).disabled(!customFile && str(name) == "关闭").help("试听")
  }

  private func hourPicker(_ selection: Binding<Int>) -> some View {
    Picker("", selection: selection) {
      ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
    }.labelsHidden().frame(width: 82)
  }
}
