import SwiftUI

/// Synthetic settings-only fixtures. No live agent records, credentials, global
/// preference changes, or notification delivery. Presentation is resolved by
/// the production V3 projection and rendered by the actual compact bar.
enum SettingsCompactSample: String, CaseIterable, Identifiable {
  case idle, work, tool, completed, approval, highRisk, question, stalled, failed
  var id: String { rawValue }
  static let clock = Date(timeIntervalSince1970:1_800_000_000)
  var title: String {
    switch self {
    case .idle: return "空闲"
    case .work: return "工作中"
    case .tool: return "执行工具"
    case .completed: return "已完成"
    case .approval: return "需要审批"
    case .highRisk: return "高危审批"
    case .question: return "需要回答"
    case .stalled: return "疑似卡住"
    case .failed: return "出错"
    }
  }
  private static let snapshot: UnifiedUsageSnapshot = {
    let formatter = ISO8601DateFormatter()
    let stamp = formatter.string(from:clock)
    let reset = formatter.string(from:clock.addingTimeInterval(9_600))
    func window(_ percent:Double,group:String? = nil)->[String:Any] {
      var value:[String:Any] = ["kind":"session","remainingPercent":percent,"resetsAt":reset,"readAt":stamp,"compactVerified":true]
      if let group { value["group"] = group }
      return value
    }
    return UnifiedUsageProjection.project([
      "codex":["active":1,"updatedAt":stamp,"stale":false,"compactQuotaVerified":true,"windows":[window(72)]],
      "gemini":["active":1,"updatedAt":stamp,"compactQuotaVerified":true,"windows":[window(30,group:"Gemini"),window(12,group:"Claude/GPT")]]
    ],now:clock)
  }()
  var presentation: CompactPresentation { resolve(showUsage:true,privacy:false) }
  /// Onboarding's Codex demo completes the same synthetic running task.
  static var codexCompletion: CompactPresentation {
    guard var item = Self.tool.presentation.item else { return Self.idle.presentation }
    item.phase = .done
    item.work = nil
    item.speed = nil
    return CompactPresentation.resolve(rows:[item],snapshot:Self.snapshot,now:Self.clock,privacy:false,showUsage:true)
  }
  func resolve(showUsage:Bool,privacy:Bool) -> CompactPresentation {
    let date = Self.clock.addingTimeInterval(self == .stalled ? -600 : 0)
    let agent: String
    let phase: Phase
    let work: SessionWork?
    let route: HarnessRoute?
    let model: String
    let tool: String
    switch self {
    case .idle:
      (agent,phase,work,route,model,tool) = ("Codex",.ready,nil,nil,"","")
    case .work:
      (agent,phase,work,route,model,tool) = ("DSH",.busy,.thinking,.cloud,"deepseek-chat","")
    case .tool:
      (agent,phase,work,route,model,tool) = ("Codex",.busy,.tool,nil,"","read_file")
    case .completed:
      (agent,phase,work,route,model,tool) = ("DSH",.done,nil,.cloud,"deepseek-chat","")
    case .approval:
      (agent,phase,work,route,model,tool) = ("Codex",.approve,nil,nil,"","exec")
    case .highRisk:
      (agent,phase,work,route,model,tool) = ("Antigravity",.approve,nil,nil,"Claude-Sonnet-4","Run")
    case .question:
      (agent,phase,work,route,model,tool) = ("DSH",.ask,nil,.cloud,"deepseek-chat","")
    case .stalled:
      (agent,phase,work,route,model,tool) = ("Codex",.busy,nil,nil,"","")
    case .failed:
      (agent,phase,work,route,model,tool) = ("Antigravity",.failed,nil,nil,"Gemini-3-pro","")
    }
    var item = Item(id:"settings-preview-" + rawValue,agent:agent,title:"合成预览",phase:phase,
      date:date,tool:tool,model:model,route:route)
    item.work = work
    item.workObservedAt = date
    if self == .work {
      item.speed = 40
      item.speedObservedAt = date
    }
    if self == .tool {
      item.speed = 33
      item.speedObservedAt = date
    }
    if self == .highRisk {
      item.approvalHighRisk = true
    }
    return CompactPresentation.resolve(rows:[item],snapshot:Self.snapshot,now:Self.clock,
      privacy:privacy,showUsage:showUsage)
  }
}

struct SettingsCompactPreview: View {
  let s: Store
  let sample: SettingsCompactSample
  let detailed: Bool
  let followsScreen: Bool
  let staticFrame: Bool
  var showUsage = true
  var privacy = false
  private var geometry: IslandGeometry {
    IslandGeometry.make(gap:followsScreen ? s.geometry.cutout:0,
      top:followsScreen ? s.geometry.height:30,verbose:detailed,usage:true,count:0)
  }
  var body: some View {
    let g = geometry
    IslandView(s:s).compactBar(frameTime:staticFrame ? 0.35:nil,
      now:SettingsCompactSample.clock,presentation:sample.resolve(showUsage:showUsage,privacy:privacy),geometry:g,detailed:detailed)
      .frame(width:g.width,height:g.height)
      .background(.black).clipShape(IslandShape(corner:12))
      .overlay(IslandShape(corner:12).stroke(SettingsPalette.border,lineWidth:0.5))
      .allowsHitTesting(false)
      .accessibilityLabel("合成状态预览："+sample.title)
  }
}

/// Onboarding still uses this historical call site. It now shares the same
/// synthetic production renderer as Settings instead of the retired counter mock.
struct ModeSample: View {
  let detailed: Bool
  @StateObject private var previewStore = Store()
  var body: some View {
    let g = IslandGeometry.make(gap:0,top:30,verbose:detailed,usage:true,count:0)
    let width:CGFloat = detailed ? 146:92
    let scale = min(width/g.width,0.78)
    SettingsCompactPreview(s:previewStore,sample:.tool,detailed:detailed,followsScreen:false,staticFrame:true)
      .scaleEffect(scale)
      .frame(width:width,height:g.height*scale)
  }
}
