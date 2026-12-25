import AppKit
import SwiftUI

final class GuideWindow: NSWindow {
  var onEscape: (() -> Void)?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func cancelOperation(_ sender: Any?) {
    onEscape?()
  }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 {
      onEscape?()
      return
    }
    super.keyDown(with: event)
  }
}

struct SetupGuide: View {
  @ObservedObject var s: Store
  @ObservedObject private var usage = Usage.shared
  let topInset: CGFloat
  let onDismiss: () -> Void

  @Environment(\.accessibilityReduceMotion) private var systemReduced
  @State private var page: Int
  @State private var selectedAgents: Set<String>
  @State private var verboseStyle: Bool
  @State private var panelStyle: String
  @State private var compactUsage: Bool
  @State private var audioEnabled: Bool

  init(s: Store, topInset: CGFloat = 0, initialPage:Int = 0, onDismiss: @escaping () -> Void) {
    self.s = s
    self.topInset = max(0, topInset)
    self.onDismiss = onDismiss
    _page = State(initialValue:min(4,max(0,initialPage)))
    _selectedAgents = State(initialValue: Set(agents.filter { enabled($0) }))
    _verboseStyle = State(initialValue: flag("verbose"))
    let storedStyle = str("style")
    _panelStyle = State(initialValue: storedStyle.isEmpty ? "纯黑" : storedStyle)
    _compactUsage = State(initialValue: flag("compactUsage"))
    _audioEnabled = State(initialValue: prefs.object(forKey: "audio") == nil ? true : flag("audio"))
  }

  private var reduced: Bool { systemReduced || flag("quiet") }
  private let accent = Color(red:0.37,green:0.77,blue:0.84)
  private let muted = Color.white.opacity(0.58)
  private var notchSize: CGSize {
    CGSize(width: max(168,min(220,s.geometry.width)),height:max(30,min(38,s.geometry.height)))
  }

  var body: some View {
    ZStack(alignment:.topTrailing) {
      if page == 0 {
        GuideOpening(notchSize:notchSize){ advance(to:1) }.transition(.opacity)
      } else if page == 1 {
        GuideShowcase(topInset:topInset,onNext:{ advance(to:2) }).transition(.opacity)
      } else {
        GeometryReader { geo in
          ZStack {
            Color.black
            RadialGradient(colors:[Color(red:0.10,green:0.20,blue:0.24),Color.black],center:.top,startRadius:0,endRadius:max(geo.size.width,geo.size.height)*0.75)
            modalPanel(width:min(608,max(300,geo.size.width-36)),height:min(628,max(360,geo.size.height-48)))
              .frame(maxWidth:.infinity,maxHeight:.infinity)
          }
        }.transition(.opacity)
      }
      Button { finish(skipped:true) } label:{
        HStack(spacing:5) {
          Text("稍后设置").font(.system(size:12,weight:.medium))
          Image(systemName:"xmark").font(.system(size:10,weight:.semibold))
        }.foregroundStyle(.white.opacity(0.65))
          .padding(.horizontal,11).padding(.vertical,8)
          .background(Color.white.opacity(0.06),in:Capsule())
      }.buttonStyle(.plain)
        .padding(.trailing,22).padding(.top,topInset+18)
        .accessibilityLabel("跳过本次引导，不修改尚未应用的设置")
    }
    .frame(maxWidth:.infinity,maxHeight:.infinity)
    .ignoresSafeArea()
    .preferredColorScheme(.dark)
  }

  private func modalPanel(width:CGFloat,height:CGFloat) -> some View {
    VStack(alignment:.leading,spacing:18) {
      HStack {
        FangxuBrandMark().frame(width:26,height:26)
        Text(ProductPresentation.displayName).font(.system(size:14,weight:.semibold))
        Spacer()
        Text("0\(page-1) / 03").font(.system(size:11,weight:.medium,design:.monospaced))
          .foregroundStyle(accent)
      }
      ScrollView {
        Group {
          if page==2 { agentsPage }
          else if page==3 { stylePage }
          else { readyPage }
        }.id(page)
          .frame(maxWidth:.infinity,alignment:.topLeading)
          .padding(.trailing,3)
      }.scrollIndicators(.visible)
      Divider().overlay(Color.white.opacity(0.09))
      footerActions
      GuidePageDots(count:5,active:page).frame(maxWidth:.infinity)
    }
    .padding(24)
    .frame(width:width,height:height)
    .background(RoundedRectangle(cornerRadius:24).fill(Color(red:0.075,green:0.087,blue:0.105)))
    .overlay(RoundedRectangle(cornerRadius:24).strokeBorder(.white.opacity(0.09),lineWidth:0.9))
    .shadow(color:.black.opacity(0.46),radius:28,y:10)
    .accessibilityIdentifier("guide-modal-panel")
  }

  private func heading(_ title:String, _ subtitle:String) -> some View {
    VStack(alignment:.leading,spacing:7) {
      Text(title).font(.system(size:25,weight:.bold)).foregroundStyle(.white)
      Text(subtitle).font(.system(size:13)).foregroundStyle(muted)
        .fixedSize(horizontal:false,vertical:true)
    }
  }

  private func agentDescription(_ agent:String) -> String {
    switch agent {
    case "Codex": return "本地状态 · 官方客户端额度"
    case "Antigravity": return "本地状态 · 官方 CLI 独立额度"
    default:
      return "云端会话 · 官方余额与官网查看"
    }
  }

  private func quotaLine(_ agent:String) -> (String,Color) {
    guard selectedAgents.contains(agent) else { return ("未启用", muted) }
    if agent=="DSH" {
      return ("设置官方余额 API", muted)
    }
    let status=agent=="Codex" ? usage.quotaRepairReport.codex : usage.quotaRepairReport.antigravity
    switch status.status {
    case .healthy:
      let age=status.verifiedAt.map{Date().timeIntervalSince($0)} ?? .infinity
      return (age >= 0 && age < (agent=="Codex" ? 120 : 600) ? "官方读取成功":"上次读取成功",accent)
    case .checking: return ("正在读取官方额度",accent)
    case .trustRequired: return ("官方目录需本人确认",.orange)
    case .signInRequired,.setupRequired: return ("待本人登录或设置",.orange)
    case .idle: return ("尚未匹配",muted)
    case .partial: return ("部分额度待确认",.orange)
    default: return ("暂不可用，稍后修复",.orange)
    }
  }

  private var guideAgents: [String] { ["Codex","Antigravity","DSH"].filter(agents.contains) }

  private var agentsPage: some View {
    VStack(alignment:.leading,spacing:14) {
      heading("连接你的编码工具","先选择希望监看的智能体。仅观察状态，不会自动安装 Hook、登录或替你审批。")
      VStack(spacing:0) {
        ForEach(Array(guideAgents.enumerated()),id:\.element) { i,agent in
          let status=quotaLine(agent)
          HStack(spacing:12) {
            icon(agent).resizable().scaledToFit().frame(width:25,height:25)
            VStack(alignment:.leading,spacing:3) {
              Text(agentName(agent)).font(.system(size:14,weight:.semibold)).foregroundStyle(.white)
              Text(agentDescription(agent)).font(.system(size:11)).foregroundStyle(muted)
                .fixedSize(horizontal:false,vertical:true)
              HStack(spacing:5) {
                Circle().fill(status.1).frame(width:5,height:5)
                Text(status.0).font(.system(size:11,weight:.medium)).foregroundStyle(status.1)
              }
            }
            Spacer(minLength:12)
            Toggle(agentName(agent),isOn:Binding(get:{selectedAgents.contains(agent)},set:{on in
              if on { selectedAgents.insert(agent) } else { selectedAgents.remove(agent) }
            })).labelsHidden().toggleStyle(.switch).tint(accent)
          }
          .padding(.horizontal,14).padding(.vertical,10)
          if i<guideAgents.count-1 { Divider().overlay(.white.opacity(0.05)).padding(.leading,50) }
        }
      }.guideSurface()
      VStack(alignment:.leading,spacing:9) {
        HStack(spacing:8) {
          Image(systemName:"checkmark.shield").foregroundStyle(accent)
          Text("可选 · 首次额度匹配").font(.system(size:13.5,weight:.semibold))
          Spacer()
          if usage.quotaRepairReport.isChecking { ProgressView().controlSize(.small) }
          Button("应用选择并匹配") {
            applyAgentSelection()
            IslandDeck.shared.sendDevice(.quotaRepair(.match))
          }.buttonStyle(.bordered).disabled(usage.quotaRepairReport.isChecking ||
              selectedAgents.isDisjoint(with:["Codex","Antigravity"]))
        }
        Text("点击后启用已选智能体的本机新会话元数据读取，匹配 Codex / Antigravity 官方额度。缺少登录或信任时由你在官方软件确认；不读取会话正文或隐藏推理。DeepSeek 可稍后在设置配置官方余额 API；手动工时需另行开启。")
          .font(.system(size:11.5)).foregroundStyle(muted).fixedSize(horizontal:false,vertical:true)
      }.padding(12).guideSurface()
    }
  }

  private var stylePage: some View {
    VStack(alignment:.leading,spacing:16) {
      heading("让刘海适合你","收起态观察编码；需要统计或便签，手动展开。外观和提示都能在设置调整。")
      HStack(spacing:9) {
        ForEach([false,true],id:\.self) { detailed in
          let active=verboseStyle==detailed
          Button { verboseStyle=detailed } label:{
            VStack(spacing:8) {
              ModeSample(detailed:detailed)
              Text(detailed ? "详细":"简洁").font(.system(size:13,weight:.semibold))
                .foregroundStyle(active ? accent:.white.opacity(0.92))
              Text(detailed ? "显示合法可见状态详情":"保留品牌、状态与关键读数")
                .font(.system(size:10.5)).foregroundStyle(muted).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth:.infinity).frame(height:92)
            .padding(7)
            .background(Color.white.opacity(active ? 0.07 : 0.035),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(active ? accent.opacity(0.85) : .white.opacity(0.06),lineWidth:active ? 1.2:0.7))
          }.buttonStyle(.plain).accessibilityAddTraits(active ? [.isSelected]:[])
        }
      }
      VStack(spacing:0) {
        HStack {
          Text("展开面板外观").font(.system(size:13,weight:.medium))
          Spacer()
          Picker("",selection:$panelStyle) {
            Text("纯黑").tag("纯黑")
            Text("Liquid Glass").tag("Liquid Glass")
          }.labelsHidden().pickerStyle(.segmented).frame(width:164)
        }.padding(.horizontal,14).padding(.vertical,12)
        Divider().padding(.leading,14)
        switchRow("收起时显示额度",isOn:$compactUsage)
        Divider().padding(.leading,14)
        switchRow("开启提示音效",isOn:$audioEnabled)
      }.guideSurface()
      Label("仅真实且已确认的额度、可见状态与速率会显示，缺失时自动留空。",systemImage:"info.circle")
        .font(.system(size:11.5)).foregroundStyle(muted).fixedSize(horizontal:false,vertical:true)
    }
  }

  private func switchRow(_ title:String,isOn:Binding<Bool>) -> some View {
    HStack {
      Text(title).font(.system(size:13,weight:.medium))
      Spacer()
      Toggle(title,isOn:isOn).labelsHidden().toggleStyle(.switch).tint(accent)
    }.padding(.horizontal,14).padding(.vertical,11)
  }

  private var readyPage: some View {
    VStack(alignment:.leading,spacing:16) {
      HStack(spacing:11) {
        Image(systemName:"checkmark.seal.fill").font(.system(size:30)).foregroundStyle(accent)
        heading("设置完成","可以开始使用。未匹配的来源保留待同步状态，之后随时补充。")
      }
      Label("收起观察编程状态，在原智能体处理待确认或问答。",systemImage:"terminal")
        .font(.system(size:12.5,weight:.medium)).foregroundStyle(muted)
        .padding(10).frame(maxWidth:.infinity,alignment:.leading).guideSurface()
      LazyVGrid(columns:[GridItem(.flexible(),spacing:8),GridItem(.flexible(),spacing:8)],spacing:8) {
        moduleTile("chart.bar.xaxis","Token","查看真实模型用量及可用额度。")
        moduleTile("clock","工时","记录本机工作时长。")
        moduleTile("cpu","系统","读取系统实际可用指标。")
        moduleTile("note.text","便签","本地记录与提醒。")
      }

      HStack(spacing:8) {
        Image(systemName:"lock").foregroundStyle(accent)
        Text("授权始终由你决定。不读取隐藏思维链，不自动授权第三方。")
          .font(.system(size:11.5)).foregroundStyle(muted).fixedSize(horizontal:false,vertical:true)
      }
      Button("完成并打开接入设置") { finish(openSettings:true) }
        .buttonStyle(.link)
    }
  }

  private func moduleTile(_ symbol:String,_ title:String,_ detail:String) -> some View {
    HStack(alignment:.top,spacing:9) {
      Image(systemName:symbol).font(.system(size:15,weight:.medium)).foregroundStyle(accent).frame(width:20)
      VStack(alignment:.leading,spacing:3) {
        Text(title).font(.system(size:13,weight:.semibold)).foregroundStyle(.white)
        Text(detail).font(.system(size:10.8)).foregroundStyle(muted).fixedSize(horizontal:false,vertical:true)
      }
      Spacer(minLength:0)
    }.padding(12).frame(maxWidth:.infinity,minHeight:58,alignment:.topLeading).guideSurface()
  }

  private var footerActions: some View {
    HStack(spacing:10) {
      Button { advance(to:page-1) } label:{
        Text("上一步").font(.system(size:13,weight:.medium)).frame(width:85,height:42)
          .foregroundStyle(.white.opacity(0.83))
          .background(Color.white.opacity(0.08),in:RoundedRectangle(cornerRadius:11))
      }.buttonStyle(.plain)
      Button {
        if page<4 { advance(to:page+1) } else { finish() }
      } label:{
        Text(page==4 ? "开始使用":"下一步").font(.system(size:14,weight:.semibold))
          .foregroundStyle(.black).frame(maxWidth:.infinity).frame(height:42)
          .background(.white,in:RoundedRectangle(cornerRadius:11))
      }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
        .accessibilityIdentifier(page==4 ? "guide-finish-button":"guide-next-button")
    }
  }
  private func advance(to target:Int) {
    guard (0...4).contains(target) else { return }
    if reduced { page=target } else { withAnimation(.easeInOut(duration:0.24)){page=target} }
  }
  private func applyAgentSelection(notify:Bool = true) {
    AgentCollectionPolicy.shared.applySelection(Set(selectedAgents.compactMap(AgentCollectionSource.init(rawValue:))))
    if notify { s.settingsChanged?() }
  }
  private func finish(skipped:Bool=false,openSettings:Bool=false) {
    if !skipped {
      applyAgentSelection(notify:false)
      prefs.set(verboseStyle,forKey:"verbose")
      prefs.set(panelStyle,forKey:"style")
      prefs.set(compactUsage,forKey:"compactUsage")
      prefs.set(audioEnabled,forKey:"audio")
      s.settingsChanged?()
    }
    prefs.set(true,forKey:"guideFinished")
    onDismiss()
    if openSettings { s.onSettingsTab?(SettingsDestination.agents.rawValue) }
  }
}

private extension View {
  func guideSurface() -> some View {
    self.background(Color.white.opacity(0.045),in:RoundedRectangle(cornerRadius:13))
      .overlay(RoundedRectangle(cornerRadius:13).strokeBorder(.white.opacity(0.08),lineWidth:0.65))
  }
}

extension App {
  @objc func showGuide() {
    if let w = guide, w.isVisible {
      NSApp.activate(ignoringOtherApps: true)
      w.makeKeyAndOrderFront(nil)
      return
    }
    guard let screen = selectedScreen ?? NSScreen.main ?? NSScreen.screens.first else { return }

    let w = GuideWindow(
      contentRect: screen.frame,
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    w.setFrame(screen.frame, display: false)
    // Keep any real compact state visible above the guide; no approval dialog is hosted here.
    w.level = .statusBar
    w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    w.appearance = NSAppearance(named: .darkAqua)
    w.backgroundColor = .clear
    w.isOpaque = false
    w.hasShadow = false
    w.isReleasedWhenClosed = false
    w.hidesOnDeactivate = false
    w.setAccessibilityTitle(ProductPresentation.displayName + " · 安装引导")

    let dismissGuide: () -> Void = { [weak self, weak w] in
      SoundBank.stopCeremony()
      if let w {
        w.orderOut(nil)
        w.contentView = nil
        w.onEscape = nil
        w.close()
      }
      if let self {
        if self.guide === w { self.guide = nil }
        self.layout(animated: false)
      }
    }

    w.onEscape = {
      prefs.set(true, forKey: "guideFinished") // explicit skip, do not replay on next launch
      dismissGuide()
    }

    // Temporarily hide the idle island while onboarding runs, except a real waiting state.
    if !s.items.contains(where: { $0.phase.waiting }) {
      panel.orderOut(nil)
    }

    let metrics = IslandGeometry.resolve(screen, verbose: false, usage: false, count: 0)
    let topInset = metrics.cutout > 0 ? metrics.height : 0
    let host = NSHostingView(rootView: SetupGuide(s: s, topInset: topInset, onDismiss: dismissGuide))
    host.safeAreaRegions = []
    w.contentView = host
    guide = w
    NSApp.activate(ignoringOtherApps: true)
    w.makeKeyAndOrderFront(nil)
  }
}
