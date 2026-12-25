import ServiceManagement
import SwiftUI
import UserNotifications

// Preserve numeric route compatibility for legacy callers; obsolete business tabs resolve to General.
func activeSettingsTab(_ tab: Int) -> Int { SettingsDestination.resolve(tab).rawValue }

/// Only the retired side panel's own persisted flags are removed. Provider
/// visibility, notifications, device settings, privacy and notes stay independent.
func retireLegacySidebarPreferences(in defaults: UserDefaults) {
    // Public profile starts independently; no retired private settings are migrated.
}

enum SettingsPalette {
  // Keep the native overlay scroller outside the trailing control column.
  static let scrollGutter: CGFloat = 20
  static let background = Color.black
  static let sidebar = Color(red:14/255,green:16/255,blue:19/255)
  static let control = Color(red:21/255,green:26/255,blue:33/255)
  static let selected = Color(red:37/255,green:44/255,blue:52/255)
  static let border = Color(red:41/255,green:47/255,blue:56/255)
  static let headingRule = Color(red:51/255,green:58/255,blue:68/255)
  static let accent = Color(red:97/255,green:193/255,blue:210/255)
  static let previewSurface = Color.white.opacity(0.05)
  static let previewEdge = Color.white.opacity(0.08)
}
private let settingsBackground = SettingsPalette.background
private let settingsSidebarBackground = SettingsPalette.sidebar
private let settingsCardBackground = SettingsPalette.control
private let settingsBorder = SettingsPalette.border
private let settingsAccent = SettingsPalette.accent
struct Card<Content: View>: View {
  let title: String
  let content: Content
  init(_ title: String = "", @ViewBuilder _ content: () -> Content) {
    self.title = title
    self.content = content()
  }
  var body: some View {
    VStack(alignment: .leading, spacing: IslandDesign.Space.md) {
      if !title.isEmpty {
        Text(tr(title)).font(.system(size:12,weight:.semibold)).foregroundStyle(.primary)
        Rectangle().fill(SettingsPalette.headingRule).frame(height:0.5)
      }
      VStack(alignment:.leading,spacing:0) { content }
        .frame(maxWidth:.infinity,alignment:.leading)
        .padding(.vertical,IslandDesign.Space.xs)
    }
  }
}
struct SettingsView: View {
  static let explicitNavigation = Notification.Name(ProductIdentity.bundleIdentifier + ".settings.explicitNavigation")
  @ObservedObject var s: Store
  @State var message = ""
  @State var start = false
  @State var revision = 0
  @State private var localDestination: SettingsDestination?
  @State private var searchText: String
  @State private var targetAnchor: String?
  @State private var navigationRevision = 0
  @FocusState private var searchFocused: Bool
  let auditMode: Bool
  init(s: Store, initialDestination: SettingsDestination? = nil, auditMode: Bool = false,
       initialSearchQuery: String = "", initialAnchor: String? = nil) {
    self.s = s; self.auditMode = auditMode
    _localDestination = State(initialValue: initialDestination)
    _searchText = State(initialValue: initialSearchQuery)
    _targetAnchor = State(initialValue: initialAnchor)
  }
  var destination: SettingsDestination {
    if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .search }
    return localDestination ?? SettingsDestination.resolve(s.tab)
  }
  func navigate(_ page: SettingsDestination, anchor: String? = nil) {
    searchText = ""; searchFocused = false; message = ""
    if auditMode || localDestination != nil { localDestination = page } else { s.tab = page.rawValue }
    targetAnchor = anchor
    navigationRevision &+= 1
  }
  func refresh() {
    revision += 1
    s.settingsChanged?()
  }
  func bind<T>(_ key: String, _ fallback: T) -> Binding<T> {
    Binding(
      get: { prefs.object(forKey: key) as? T ?? fallback },
      set: { v in
        prefs.set(v, forKey: key)
        refresh()
      })
  }
  func label(_ text: String, _ detail: String = "") -> some View {
    VStack(alignment: .leading, spacing: IslandDesign.Space.xs) {
      Text(tr(text)).font(.system(size: 12))
      if !detail.isEmpty {
        Text(tr(detail)).foregroundStyle(.secondary).font(.system(size: 11)).fixedSize(
          horizontal: false, vertical: true)
      }
    }.padding(.vertical, IslandDesign.Space.md)
  }
  func toggle(_ key: String, _ text: String, _ detail: String = "") -> some View {
    HStack {
      label(text, detail)
      Spacer()
      Toggle(text, isOn: bind(key, false)).labelsHidden().toggleStyle(.switch).controlSize(.small)
        .accessibilityLabel(text)
    }.frame(minHeight: 37)
  }
  func slider(_ key: String, _ title: String, _ range: ClosedRange<Double>, _ step: Double) -> some View {
    let v = bind(key,0.0)
    return HStack(spacing:10) {
      label(title)
      Spacer(minLength:10)
      Slider(value:v,in:range,step:step).controlSize(.small).frame(width:128)
      Text(String(format:"%.2fs",v.wrappedValue))
        .font(.system(size:11,design:.monospaced)).foregroundStyle(.secondary).frame(width:47,alignment:.trailing)
    }.frame(minHeight:37)
  }
  var sidebar: some View {
    GeometryReader { geo in
      let short = geo.size.height < 600
      VStack(alignment:.leading,spacing:short ? 7:12) {
      VStack(alignment: .leading,spacing:3) {
        HStack(spacing:7) {
          FangxuBrandMark()
            .frame(width:18,height:18)
          Text(verbatim: ProductPresentation.displayName).font(.system(size:20,weight:.semibold))
        }
        Text(tr("设置")).font(.system(size:11)).foregroundStyle(.secondary)
      }.padding(.horizontal,6)
      HStack(spacing:6) {
        Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
        TextField(tr("搜索设置"),text:$searchText).textFieldStyle(.plain).font(.system(size:12))
          .focused($searchFocused).accessibilityIdentifier("settings-search")
        if searchText.isEmpty { Text("⌘F").font(.system(size:10)).foregroundStyle(.tertiary) }
        else { Button { searchText = ""; searchFocused = false } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary) }
      }.padding(8).background(settingsCardBackground,in:RoundedRectangle(cornerRadius:11))
      ScrollView {
        VStack(alignment:.leading,spacing:short ? 4:7) {
          ForEach(SettingsDestination.categories) { page in sidebarButton(page,short:short) }
        }
      }.scrollIndicators(.hidden)
      Divider()
      sidebarButton(.about,short:short)
      Text(verbatim: ProductPresentation.displayName + " · " + tr("本地设置")).font(.system(size:10)).foregroundStyle(.tertiary).padding(.leading,6)
      }.padding(.top,short ? 37:49).padding(.horizontal,12).padding(.bottom,short ? 8:13)
      .frame(maxHeight:.infinity,alignment:.topLeading)
    }.frame(width:184)
      .background(settingsSidebarBackground)
      .overlay(alignment:.trailing){ Rectangle().fill(settingsBorder).frame(width:1) }
  }
  func sidebarButton(_ page: SettingsDestination, short:Bool = false) -> some View {
    let selected = destination.category == page
    return Button { navigate(page) } label: {
      HStack(spacing:9) {
        SettingsPixelGlyph(pattern:page.pixelPattern,tint:selected ? settingsAccent:Color.secondary)
          .frame(width:13,height:13).frame(width:20,height:18)
        Text(tr(page.title)).font(.system(size:12.5,weight:selected ? .semibold:.regular)).lineLimit(1).minimumScaleFactor(0.7)
        Spacer(minLength:0)
      }.foregroundStyle(selected ? Color.primary : Color.secondary)
        .padding(.horizontal,8).frame(height:short ? 28:32)
        .background(selected ? SettingsPalette.selected:.clear,in:RoundedRectangle(cornerRadius:10))
        .contentShape(Rectangle())
    }.buttonStyle(.plain).help(tr(page.title)).accessibilityIdentifier("tab-\(page.rawValue)")
      .accessibilityAddTraits(selected ? .isSelected:[])
  }
  var general: some View {
    Group {
      Card("系统与语言") {
        HStack {
          label("登录时打开")
          Spacer()
          Toggle(
            "",
            isOn: Binding(
              get: { start },
              set: { v in
                do {
                  if v {
                    try SMAppService.mainApp.register()
                  } else {
                    try SMAppService.mainApp.unregister()
                  }
                  start = SMAppService.mainApp.status == .enabled
                  message = start == v ? "" : "请在系统设置的登录项中确认"
                } catch { message = error.localizedDescription }
              })
          ).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        Divider()
        option("language", "App 语言")
      }.id("startup")
      Card("展开方式") {
        toggle("hover", "悬停时展开面板")
        Divider()
        slider("delay", "悬停延迟", 0...0.75, 0.05)
        Divider()
        toggle("smart", "拖动时抑制展开","按住鼠标按钮时，不因悬停而展开。")
      }.id("interaction")
      Card("显隐与收起") {
        toggle("hideFull", "全屏时隐藏")
        Divider()
        toggle("idle", "空闲时自动隐藏")
        Divider()
        toggle("leave", "鼠标离开时自动收起")
      }.id("visibility")
    }
  }
  var integrations: some View {
    Group {
      Card("Agent 接入") {
        Text("识别本机可读的工作状态、工具执行、审批等待及用量，供刘海与用量明细显示。关闭后暂停该来源的日志读取与额度查询，保留历史和授权；重新启用默认只采集新会话。不读取隐藏推理。")
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal:false,vertical:true).padding(.vertical,6)
        Divider()
        ForEach(agents, id: \.self) { a in
          HStack(spacing: 10) {
            icon(a).resizable().scaledToFit().frame(width: 18, height: 18)
            let n = s.all.filter { $0.agent == a }.count
            label(
              agentName(a),
              !enabled(a)
                ? "已关闭 · 保留历史与授权"
                : AgentCollectionSource(rawValue:a).flatMap({ AgentCollectionPolicy.shared.permit($0)?.earliestNewFile }) != nil
                  ? "仅接入启用后新会话，不补读旧记录"
                : s.loading.contains(a) ? "正在识别，请留意系统权限提示" : n > 0 ? "已识别 \(n) 个会话" : "等待本地会话")
            Spacer()
            Toggle(
              agentName(a),
              isOn: Binding(
                get: { enabled(a) },
                set: { v in
                  if let source = AgentCollectionSource(rawValue: a) {
                    AgentCollectionPolicy.shared.setEnabled(v, source: source)
                  } else { prefs.set(!v, forKey: "off." + a) }
                  s.merge()
                  refresh()
                })
            ).labelsHidden().toggleStyle(.switch).controlSize(.small)
          }.frame(minHeight: 52)
          if a != agents.last { Divider() }
        }
      }
    }
  }
  var notifications: some View {
    Group {
      Card("便签每日提醒") {
        toggle(NoteReminderSchedule.enabledKey, "每天提醒待处理便签", "有待处理便签或未完成例行事项才提醒；休眠或锁屏时错过的时点不补发。")
        Divider()
        noteReminderTime(NoteReminderSchedule.morningKey, title: "早间提醒", fallback: NoteReminderSchedule.morningDefault)
        Divider()
        noteReminderTime(NoteReminderSchedule.afternoonKey, title: "下午提醒", fallback: NoteReminderSchedule.afternoonDefault)
      }.id("notesDaily")
      Card("用量系统横幅") {
        HStack {
          label("用量系统横幅", "仅用量预警、额度恢复及重置卡提醒；编程状态不发送系统横幅。")
          Spacer()
          Toggle(
            "",
            isOn: Binding(
              get: { flag("banners") },
              set: { v in
                if !v {
                  prefs.set(false, forKey: "banners")
                  refresh()
                  return
                }
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) {
                  ok, _ in
                  DispatchQueue.main.async {
                    prefs.set(ok, forKey: "banners")
                    message = ok ? "通知已开启" : "请在系统设置中允许通知"
                    refresh()
                  }
                }
              })
          ).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
      }.id("banners")
      notificationOptions.id("quiet")
    }
  }
  private func noteReminderTime(_ key: String, title: String, fallback: Int) -> some View {
    let calendar = Calendar.autoupdatingCurrent
    let binding = Binding<Date>(
      get: {
        let minutes = NoteReminderSchedule.minutes(key: key, fallback: fallback)
        return calendar.date(from: DateComponents(year: 2001, month: 1, day: 15,
          hour: minutes / 60, minute: minutes % 60)) ?? Date(timeIntervalSinceReferenceDate: 0)
      },
      set: { date in
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = parts.hour, let minute = parts.minute else { return }
        prefs.set(hour * 60 + minute, forKey: key)
        refresh()
      })
    return HStack {
      label(title)
      Spacer()
      DatePicker(title, selection: binding, displayedComponents: .hourAndMinute)
        .labelsHidden().controlSize(.small).accessibilityLabel(title)
    }.frame(minHeight: 37)
  }
  var quotaNotifications: some View {
    Group {
      Card("预警与余额") {
        quotaToggle("warn", "用量预警")
        Divider()
        reminderRows(true)
        Divider()
        windows("warn")
        HStack {
          label("Codex 余额低于")
          Spacer()
          TextField("不提醒", text: bind("lowBalance", "")).textFieldStyle(.roundedBorder).frame(
            width: 95)
          Text("积分")
        }
        Text("额度用完时总会提醒。金额留空则不提醒该来源的余额。").font(.caption).foregroundStyle(.secondary).padding(.bottom, 9)
      }.id("warn")
      Card("额度恢复提醒") {
        quotaToggle("refill", "额度恢复提醒")
        Divider()
        windows("refill")
      }.id("refill")
      Card("重置提醒") {
        quotaToggle("cardArrival", "重置卡到账")
        Divider()
        quotaToggle("cardExpiry", "重置卡快过期提醒")
        reminderRows(false)
        Text("仅在数据来源提供重置卡和有效期时提醒。").foregroundStyle(.secondary).font(.caption).padding(
          .vertical, 8)
      }.id("cards")
    }
  }
  var display: some View {
    Group {
      Card("收起态外观") {
        VStack(spacing:10) {
          HStack {
            HStack(spacing:1) {
              ForEach([false,true],id:\.self) { detailed in
                Button {
                  prefs.set(detailed,forKey:"verbose"); refresh()
                } label: {
                  Text(tr(detailed ? "详细":"简洁")).font(.system(size:12,weight:flag("verbose") == detailed ? .semibold:.regular))
                    .foregroundStyle(flag("verbose") == detailed ? settingsAccent:.secondary)
                    .padding(.horizontal,16).frame(height:23)
                    .background(flag("verbose") == detailed ? SettingsPalette.selected:.clear,in:Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(flag("verbose") == detailed ? .isSelected:[])
              }
            }.padding(2).background(.black,in:Capsule())
            Spacer(minLength:8)
            Text("合成状态预览").font(.caption).foregroundStyle(.secondary)
          }
          SettingsCompactPreview(s:s,sample:.tool,detailed:flag("verbose"),followsScreen:true,staticFrame:auditMode,
            showUsage:flag("compactUsage"),privacy:flag("private"))
            .frame(maxWidth:.infinity)
          Text("固定右侧：有效 5 小时剩余量、实时 tok/s、真实来源；无数据则留空。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.padding(IslandDesign.Space.lg)
          .background(SettingsPalette.previewSurface,in:RoundedRectangle(cornerRadius:IslandDesign.radius))
          .overlay(RoundedRectangle(cornerRadius:IslandDesign.radius).strokeBorder(SettingsPalette.previewEdge,lineWidth:0.5))
      }.id("mode")
      Card("屏幕与行为") {
        screenMenu
        Divider()
        toggle("quiet","减少动态效果")
      }.id("screen")
      Card("收起态状态示意 · 合成数据") {
        LazyVGrid(columns:[GridItem(.adaptive(minimum:206),spacing:8)],spacing:8) {
          ForEach(SettingsCompactSample.allCases) { sample in
            VStack(alignment:.leading,spacing:4) {
              Text(tr(sample.title)).font(.system(size:10,weight:.medium)).foregroundStyle(.secondary)
              SettingsCompactPreview(s:s,sample:sample,detailed:false,followsScreen:false,staticFrame:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
          }
        }.padding(.vertical,9)
        Text("由实际 V3 状态解析与收起条组件渲染；不是实况，不含会话数或用户数据。")
          .font(.caption).foregroundStyle(.secondary).padding(.bottom,8)
      }
      cardOptions.id("notch")
    }
  }
  var expandedDisplay: some View {
    Group {
      Card("面板与尺寸") {
        HStack {
          label("展开时默认页面", "普通展开时进入所选页面；审批和提问仅在收起态显示，请回原智能体处理。")
          Spacer(minLength: 8)
          Picker("展开时默认页面", selection: Binding<Int>(
            get: { UnifiedIslandModule.openingModule(in: prefs)?.rawValue ?? UnifiedIslandModule.rememberLast },
            set: { value in
              prefs.set(UnifiedIslandModule(rawValue: value)?.rawValue ?? UnifiedIslandModule.rememberLast,
                        forKey: UnifiedIslandModule.openingPreferenceKey)
              refresh()
            })) {
            Text("记住上次").tag(UnifiedIslandModule.rememberLast)
            ForEach(UnifiedIslandModule.allCases, id: \.rawValue) { module in
              Text(module.title).tag(module.rawValue)
            }
          }.labelsHidden().pickerStyle(.menu).fixedSize()
          .accessibilityLabel("展开时默认页面")
        }.frame(minHeight: 44)
        Divider()
        panelSizeSlider(.width)
        Divider()
        panelSizeSlider(.height)
        Divider()
        HStack {
          label("标准尺寸","500 × 250pt，不含阴影。")
          Spacer()
          Button("恢复标准") { ExpandedPanelSize.restore(prefs); refresh() }
        }.frame(minHeight:40)
      }.id("size")
      Card("面板材质") {
        HStack {
          label("展开面板"); Spacer()
          IslandStyleSegmentedControl { refresh() }
        }.frame(minHeight:42)
        if str("style") == "Liquid Glass" {
          Divider()
          GlassSettings()
        }
      }.id("style")
      expandedMaterialPreview
    }
  }
  private var expandedMaterialPreview: some View {
    Card("展开材质预览") {
        let size = ExpandedPanelSize.read(prefs)
        let w = min(300.0,Double(size.width)*0.6)
        let h = min(154.0,Double(size.height)*0.6)
        ZStack {
          IslandPanelBackground(expanded:true,corner:IslandShape.expandedCorner).clipShape(IslandShape(corner:IslandShape.expandedCorner))
          VStack(spacing: 4) {
            IslandExpandedHeader(s: SettingsUsagePreview.store, usageProvider: .codex,
              today: SettingsUsagePreview.snapshot.today)
            ProviderUsageDashboard(provider: .codex, snapshot: SettingsUsagePreview.snapshot,
              s: SettingsUsagePreview.store, onCycle: {})
          }.padding(.horizontal, IslandShape.expandedContentInset).padding(.vertical, 5)
            .frame(width:Double(size.width),height:Double(size.height))
            .scaleEffect(min(w/Double(size.width),h/Double(size.height)))
            .allowsHitTesting(false)
        }.frame(width:w,height:h).clipped().frame(maxWidth:.infinity).padding(.vertical,10)
        Text("真实 Codex 用量页 · 合成数据预览，\(size.width) × \(size.height)pt").font(.caption).foregroundStyle(.secondary).padding(.bottom,9)
      }
  }
  var glass: some View {
    Group {
      Card { GlassSettings() }.id("glass")
      expandedMaterialPreview
    }
  }
  var labs: some View {
    Group {
      Card("隐私保护") {
        toggle("private","隐藏收起态活动文字","隐藏工具与活动文字，保留真实状态与品牌。")
        toggle("manualWorkConsent","统计手动工时","开启后读取本机空闲时长，不记录按键、鼠标坐标或内容；关闭后仅保留已记录历史。")
      }.id("privacy")

    }
  }
  var about: some View {
    Group {
      LocalInfoCard(s:s).id("about")
      Card("本地接入诊断") {
        HStack {
          label("本地接入数据目录")
          Spacer()
          Button("在访达中打开") { NSWorkspace.shared.open(base) }
        }.frame(minHeight:38)
        Text("诊断导出仅包含本地版本、连接状态和计数，不含对话、路径或密钥。")
          .foregroundStyle(.secondary).font(.caption).padding(.vertical,9)
      }
    }
  }
  var searchResults: some View {
    let entries = SettingsSearchEntry.matching(searchText)
    return VStack(alignment:.leading,spacing:13) {
      if searchText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
        Text("输入设置名称或关键词").foregroundStyle(.secondary)
      } else if entries.isEmpty {
        Text("没有匹配的设置").foregroundStyle(.secondary)
      } else {
        Card("搜索结果 · " + searchText) {
          ForEach(entries) { entry in
            Button { navigate(entry.destination,anchor:entry.anchor) } label: {
              HStack {
                Text(tr(entry.title)).foregroundStyle(.primary)
                Spacer()
                Text(tr(entry.destination.category.title)).foregroundStyle(settingsAccent).font(.caption)
                Image(systemName:"chevron.right").font(.system(size:9,weight:.medium)).foregroundStyle(settingsAccent)
              }.frame(minHeight:38).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("search-result-" + entry.id)
            if entry.id != entries.last?.id { Divider() }
          }
        }
        Text("点击结果定位对应设置，不复制控制。").font(.caption).foregroundStyle(.secondary)
      }
    }
  }
  @ViewBuilder var content: some View {
    switch destination {
    case .general: general
    case .agents:
      integrations.id("integrations")
      QuotaRepairCard().id("quotaRepair")
      providerOptions.id("accounts")
    case .alerts: notifications
    case .quotaAlerts: quotaNotifications
    case .systemAlerts: SettingsSystemAlerts(auditMode:auditMode)
    case .compact: display
    case .expanded: expandedDisplay
    case .glass: glass
    case .sounds:
      Card("审批音效") {
        option("mode","Codex 审批音效策略")
        Text("跟随焦点：Codex 在后台等待审批时发声；通知我：不区分焦点；完全静默：不播放 Codex 审批音效。状态仍显示于收起态，实际审批回原智能体处理。")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).padding(.vertical,6)
      }.id("approvalSound")
      SoundOptions(page:.events,auditMode:auditMode)
    case .soundManagement:
      SoundOptions(page:.management,auditMode:auditMode)
    case .usage: usageOptions
    case .privacy: labs
    case .hooks: BranchSettings(auditMode:auditMode).id("hooks")
    case .about: about
    case .search: searchResults
    }
  }
  var body: some View {
    let _ = revision
    HStack(spacing:0) {
      sidebar
      VStack(alignment:.leading,spacing:0) {
        VStack(alignment:.leading,spacing:7) {
          if destination == .glass {
            Button { navigate(.expanded) } label:{
              Label(tr("返回"),systemImage:"chevron.left").font(.caption).foregroundStyle(settingsAccent)
            }.buttonStyle(.plain)
          }
          Text(tr(destination.title)).font(.system(size:24,weight:.bold))
          Text(tr(destination.description)).font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
          if !destination.subpages.isEmpty && destination != .glass {
            HStack(spacing:1) {
              ForEach(destination.subpages) { page in
                Button { navigate(page) } label:{
                  Text(tr(page.subTitle)).font(.system(size:12,weight:page == destination ? .semibold:.regular))
                    .foregroundStyle(page == destination ? settingsAccent:.secondary)
                    .padding(.horizontal,12).frame(height:23)
                    .background(page == destination ? SettingsPalette.selected:.clear,in:Capsule())
                }.buttonStyle(.plain).accessibilityIdentifier("settings-subpage-\(page.rawValue)")
                  .accessibilityAddTraits(page == destination ? .isSelected:[])
              }
            }.padding(2).background(settingsCardBackground,in:Capsule()).padding(.top,8)
          }
        }.padding(.top,26).padding(.bottom,21)
        ScrollViewReader { proxy in
          ScrollView {
            VStack(alignment:.leading,spacing:IslandDesign.Space.lg + IslandDesign.Space.xs) {
              Color.clear.frame(height:0).id("settings-top")
              content
            }.frame(maxWidth:.infinity,alignment:.leading)
              .padding(.bottom,14)
              .padding(.trailing,SettingsPalette.scrollGutter)
          }
            // Expand only the scroll container into the existing outer margin.
            // Its document keeps the original alignment and a protected lane
            // for the real overlay/legacy scrollbar (no hidden scrollbar).
            .padding(.trailing,-SettingsPalette.scrollGutter)
            .scrollIndicators(.automatic)
            .onChange(of: destination) { _, _ in
              DispatchQueue.main.async { proxy.scrollTo(targetAnchor ?? "settings-top",anchor:.top) }
            }
            .onChange(of:navigationRevision) { _, _ in
              DispatchQueue.main.async { proxy.scrollTo(targetAnchor ?? "settings-top",anchor:.top) }
            }
            .onAppear {
              if let targetAnchor { DispatchQueue.main.async { proxy.scrollTo(targetAnchor,anchor:.top) } }
            }
        }
        if !message.isEmpty {
          Text(message).font(.caption).foregroundStyle(.secondary).padding(.vertical,6)
        }
      }.padding(.horizontal,28)
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
    }.frame(minWidth:680,minHeight:520)
      .background(settingsBackground).preferredColorScheme(.dark)
      .tint(settingsAccent).ignoresSafeArea()
      .background {
        Button("") { searchFocused = true }.keyboardShortcut("f",modifiers:.command).opacity(0).accessibilityHidden(true)
      }
      .onAppear {
        if !auditMode { start = SMAppService.mainApp.status == .enabled }
        if localDestination == nil && s.tab != activeSettingsTab(s.tab) { s.tab = activeSettingsTab(s.tab) }
      }
      .onChange(of:s.tab) { _, next in
        if next != activeSettingsTab(next) { s.tab = activeSettingsTab(next) }
        if !searchText.isEmpty { searchText = "" }
      }
      .onReceive(NotificationCenter.default.publisher(for:Self.explicitNavigation,object:s)) { _ in
        if !auditMode { navigate(SettingsDestination.resolve(s.tab)) }
      }
      .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
        if !auditMode { start = SMAppService.mainApp.status == .enabled }
      }
  }
}
// Reading permissions is not a request. Only explicit enable/authorize actions
// can reach requestAuthorization; local card sounds require no system permission.
enum SystemBannerAuthorization {
  enum Action: Equatable { case enable, request, denied }
  static func action(_ status: UNAuthorizationStatus) -> Action {
    switch status {
    case .notDetermined: return .request
    case .authorized, .provisional: return .enable
    case .denied: return .denied
    @unknown default: return .denied
    }
  }
}

struct SettingsSystemAlerts: View {
  let auditMode: Bool
  @ObservedObject private var center = IslandAlertCenter.shared
  @State private var bannerPermission: UNAuthorizationStatus?
  @State private var bannerRequestPending = false
  @State private var bannerMessage = ""
  var body: some View {
    Group {
      Card("系统状态") {
        row("启用状态提醒","系统健康与能源异常提醒；同类系统异常 10 分钟内不重复打扰。",center.preferences.enabled,center.setEnabled)
        Divider()
        row("状态提醒静音","暂停系统的提示音和横幅，警报图标仍保留，不修改会话提醒。",center.preferences.muted,center.setMuted)
        Divider()
        row("专注静音","手动暂停状态提醒，独立于 macOS 专注模式授权。",center.preferences.focusMute,center.setFocusMute)
        Divider()
        VStack(alignment:.leading,spacing:0) {
          row("状态提醒横幅","仅在已允许系统通知且状态提醒未静音时显示。",center.preferences.bannerEnabled,setBanner)
            .disabled(bannerRequestPending)
          if bannerPermission == .notDetermined || bannerPermission == .denied || !bannerMessage.isEmpty {
            HStack(alignment:.center,spacing:10) {
              Text(bannerMessage.isEmpty
                ? (bannerPermission == .denied ? "系统通知未获允许。请在系统设置 → 通知中允许方序。" : "系统通知尚未授权，卡片与本地音效不受影响。")
                : bannerMessage)
                .font(.system(size:11)).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
              Spacer(minLength:0)
              if bannerPermission == .notDetermined {
                Button("授权通知") { setBanner(true) }.disabled(bannerRequestPending)
              }
            }.padding(.bottom,8)
          }
        }
        Divider()
        HStack {
          VStack(alignment:.leading,spacing:3) {
            Text("警报卡片预览").font(.system(size:12))
            Text("合成示例，仅显示原生警报效果，不产生实际警报。")
              .font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
          }.padding(.vertical,7)
          Spacer()
          Button("预览") {
            CeremonyCoordinator.shared.enqueue(CeremonyEvent(kind:"systemWarning", title:"系统警报 · 预览",
              detail:"合成温度警报示例",provider:"系统",preview:true,
              playSound:!center.preferences.muted && !center.preferences.focusMute))
          }.accessibilityLabel("预览系统警报卡片")
        }.frame(minHeight:38)
      }.id("system")
      Card("当前状态") { IslandAlertList(center:center,showsPreferences:false) }
    }
    .onAppear { readBannerPermission() }
    .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
      readBannerPermission()
    }
  }

  private func readBannerPermission() {
    guard !auditMode, Bundle.main.bundleIdentifier != nil, !bannerRequestPending else { return }
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      DispatchQueue.main.async {
        bannerPermission = settings.authorizationStatus
        if SystemBannerAuthorization.action(settings.authorizationStatus) == .enable {
          bannerMessage = ""
        }
      }
    }
  }

  private func setBanner(_ value: Bool) {
    guard !auditMode, Bundle.main.bundleIdentifier != nil, !bannerRequestPending else { return }
    if !value {
      center.setBannerEnabled(false)
      bannerMessage = ""
      return
    }
    bannerRequestPending = true
    let notifications = UNUserNotificationCenter.current()
    notifications.getNotificationSettings { settings in
      switch SystemBannerAuthorization.action(settings.authorizationStatus) {
      case .enable:
        DispatchQueue.main.async { finishBannerRequest(true,status:settings.authorizationStatus) }
      case .denied:
        DispatchQueue.main.async { finishBannerRequest(false,status:settings.authorizationStatus) }
      case .request:
        // Deliberately only .alert; desktop banners never emit system audio.
        notifications.requestAuthorization(options:[.alert]) { allowed,_ in
          notifications.getNotificationSettings { current in
            DispatchQueue.main.async { finishBannerRequest(allowed,status:current.authorizationStatus) }
          }
        }
      }
    }
  }

  private func finishBannerRequest(_ allowed: Bool,status: UNAuthorizationStatus) {
    let enabled = allowed && SystemBannerAuthorization.action(status) == .enable
    center.setBannerEnabled(enabled)
    bannerPermission = status
    bannerMessage = enabled ? "" : "系统通知未获允许。请在系统设置 → 通知中允许方序；卡片和本地音效仍可使用。"
    bannerRequestPending = false
  }

  private func row(_ title:String,_ detail:String,_ current:Bool,_ change:@escaping (Bool)->Void)->some View {
    HStack {
      VStack(alignment:.leading,spacing:3) {
        Text(title).font(.system(size:13))
        Text(detail).font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
      }.padding(.vertical,9)
      Spacer()
      Toggle(title,isOn:Binding(get:{current},set:change)).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }.frame(minHeight:38)
  }
}

private enum SettingsUsagePreview {
  static let store = Store()
  static let snapshot: UnifiedUsageSnapshot = {
    let now = Date()
    let stamp = ISO8601DateFormatter().string(from: now)
    let day = String(stamp.prefix(10))
    return UnifiedUsageProjection.project([
      "weekEnd": day,
      "codex": [
        "today": 67_250_000, "plan": "plus", "updatedAt": stamp,
        "windows": [["kind": "session", "remainingPercent": 72],
                    ["kind": "weekly", "remainingPercent": 45]],
        "analytics": ["month": 180_000_000, "days": [day: 67_250_000],
                      "metrics": [["label": "累计 Token", "tokens": 320_000_000]]]
      ] as Obj
    ], now: now)
  }()
}
