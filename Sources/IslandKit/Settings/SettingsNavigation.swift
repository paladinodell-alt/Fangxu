import SwiftUI

enum SettingsDestination: Int, CaseIterable, Identifiable {
  case general = 0, agents = 1, alerts = 2, compact = 3, sounds = 4, usage = 5
  // Raw ID 6 retired: never reuse it; resolve falls back to general.
  case privacy = 8, systemAlerts = 11
  case expanded = 17, quotaAlerts = 18, soundManagement = 19, about = 20, hooks = 21, glass = 22, search = 23
  var id: Int { rawValue }
  static let categories: [Self] = [.general,.compact,.agents,.usage,.alerts,.sounds,.privacy]
  var category: Self {
    switch self {
    case .expanded,.glass: return .compact
    case .quotaAlerts,.systemAlerts: return .alerts
    case .soundManagement: return .sounds
    case .hooks: return .about
    default: return self
    }
  }
  static func resolve(_ old: Int) -> Self {
    if old == 7 { return .privacy }
    if old == 14 { return .agents } // historical provider route
    return Self(rawValue: old) ?? .general
  }
  var title: String {
    switch self {
    case .general: return "通用与交互"
    case .compact,.expanded: return "刘海与显示"
    case .agents: return "智能体与账号"
    case .usage: return "用量与额度"
    case .alerts,.quotaAlerts,.systemAlerts: return "提醒中心"
    case .sounds,.soundManagement: return "声音与反馈"
    case .privacy: return "高级与隐私"
    case .about,.hooks: return "关于与诊断"
    case .glass: return "玻璃外观"
    case .search: return "搜索设置"
    }
  }
  var subTitle: String {
    switch self {
    case .compact: return "收起态"
    case .expanded: return "展开面板"
    case .alerts: return "事件与横幅"
    case .quotaAlerts: return "用量规则"
    case .systemAlerts: return "系统"
    case .sounds: return "事件音效"
    case .soundManagement: return "管理与静默"
    case .privacy: return "隐私与稳定性"
    case .about: return "关于"
    case .hooks: return "Codex 接入管理"
    default: return title
    }
  }
  var description: String {
    switch self {
    case .general: return "控制 " + ProductPresentation.displayName + " 的启动、唤起及自动收起方式。"
    case .compact: return "按屏幕、可读性与使用场景选择最合适的外观。"
    case .expanded: return "标准尺寸以完整外框计，不含窗口阴影。"
    case .agents: return "启用本地会话接入、连接与来源设置。"
    case .usage: return "集中管理用量显示；预警和恢复在提醒中心设置。"
    case .alerts: return "配置可见反馈、静默策略和系统横幅。"
    case .quotaAlerts: return "额度临界、恢复和重置卡拥有独立提醒。"
    case .systemAlerts: return "系统异常独立于智能体状态。"
    case .sounds: return "以事件为单位选择声音，支持导入本地音效。"
    case .soundManagement: return "管理本地音效与定时静默。"
    case .privacy: return "让本地数据和运行稳定性保持可控。"
    case .about: return "查看本地版本、运行状态及故障排查工具。"
    case .hooks: return "关于与诊断 / Codex 本地目录及只读诊断"
    case .glass: return "一键选择清透、均衡或深色玻璃。"
    case .search: return "按功能、关键词和同义词定位真实设置。"
    }
  }
  var icon: String {
    switch category {
    case .general: return "gearshape"
    case .compact: return "display"
    case .agents: return "cpu"
    case .usage: return "chart.bar.xaxis"
    case .alerts: return "bell"
    case .sounds: return "speaker.wave.2"
    case .privacy: return "shield"
    case .about: return "info.circle"
    default: return "magnifyingglass"
    }
  }
  var pixelPattern: [String] {
    switch category {
    case .general: return ["00100","01110","11011","01110","00100"]
    case .compact: return ["11111","10001","10001","11111","00100"]
    case .agents: return ["00100","11111","10101","10001","11111"]
    case .usage: return ["00001","00101","00101","10101","10101"]
    case .alerts: return ["00100","01110","01110","11111","00100"]
    case .sounds: return ["00100","01101","11100","01101","00100"]
    case .privacy: return ["11111","10001","10101","01010","00100"]
    case .about: return ["00100","00000","00100","00100","00100"]
    default: return ["01110","10001","10101","01110","00001"]
    }
  }
  var subpages: [Self] {
    switch category {
    case .compact: return [.compact,.expanded]
    case .alerts: return [.alerts,.quotaAlerts,.systemAlerts]
    case .sounds: return [.sounds,.soundManagement]
    case .about: return [.about,.hooks]
    default: return []
    }
  }
}

struct SettingsSearchEntry: Identifiable, Equatable {
  let title: String
  let destination: SettingsDestination
  let anchor: String
  let keywords: String
  var id: String { "\(destination.rawValue):\(title)" }
  init(_ title: String, _ destination: SettingsDestination, _ anchor: String, _ keywords: String = "") {
    self.title = title; self.destination = destination; self.anchor = anchor; self.keywords = keywords
  }
  static let all: [Self] = [
    .init("登录时打开",.general,"startup","开机 启动 登录"), .init("App 语言",.general,"startup","language 中文 english"),
    .init("悬停展开 / 延迟 / 拖动抑制",.general,"interaction","鼠标 唤起 hover"), .init("全屏及闲置隐藏",.general,"visibility","隐藏 全屏 空闲"), .init("鼠标离开收起",.general,"visibility","关闭 收起"),
    .init("收起态简洁 / 详细",.compact,"mode","刘海 外观 状态"), .init("显示器 / 减少动态效果",.compact,"screen","屏幕 动效 外接屏"), .init("刘海宽高微调",.compact,"notch","尺寸 外接屏 notch"),
    .init("展开时默认页面",.expanded,"size","打开 便签 Token 首页 记住"), .init("展开尺寸 / 恢复标准",.expanded,"size","面板 高度 宽度"), .init("展开面板材质",.expanded,"style","玻璃 纯黑"), .init("玻璃外观预设",.glass,"glass","Liquid Glass 通透 清透 均衡 深色 透明"),
    .init("Codex / Antigravity / DeepSeek 集成",.agents,"integrations","智能体 开关 权限 接入 工作状态 工具 审批 识别"), .init("DeepSeek 官网和 API Key",.agents,"accounts","账号 余额 登录 密钥"), .init("Codex 本地目录及 Hooks 诊断",.hooks,"hooks","配置 分支 回滚 修复"),
    .init("收起态显示用量",.usage,"usage","额度 刘海"), .init("首次匹配 / 修复额度",.agents,"quotaRepair","额度 修复 匹配 接入 信任 授权 Codex Antigravity"), .init("来源明细页 / 重置卡显示",.usage,"sources","服务商 用量来源 Codex Antigravity DeepSeek"), .init("菜单栏显示用量 / 百分比口径 / 布局",.usage,"menubar","额度 已用 剩余 百分比 菜单 速览 ratio"),
     .init("Codex 审批音效策略",.sounds,"approvalSound","提醒范围 跟随焦点 完全静默 approval"), .init("便签每日提醒",.alerts,"notesDaily","早间 下午 15点 便签 提醒 时间"), .init("用量系统横幅 / 通知权限",.alerts,"banners","通知 授权"), .init("专注、锁屏与镜像静默",.alerts,"quiet","勿扰 安静 屏幕镜像 mirror"),
    .init("用量预警阈值 / 余额",.quotaAlerts,"warn","额度 警告 耗尽"), .init("额度恢复提醒",.quotaAlerts,"refill","用量 重置"), .init("重置卡到账 / 过期",.quotaAlerts,"cards","到期 提前"),
    .init("系统警报",.systemAlerts,"system","电源 温度 硬件 电池 断开 静音"),
    .init("提示音总开关 / 音量",.sounds,"audio","声音 音效 试听"), .init("会话事件音效",.sounds,"events","审批 空闲 错误 上下文"), .init("用量预警音效",.sounds,"quota","额度 声音 恢复 重置卡"), .init("系统与便签提醒音",.sounds,"reminderTones","声音 试听 系统 设备 充电 断连 便签"), .init("导入和管理本地音效",.soundManagement,"custom","音频 音效 文件"), .init("定时静默",.soundManagement,"schedule","时间 夜间 音效 静音"),
    .init("会话隐私",.privacy,"privacy","标题 数据 隐藏"),
    .init("关于 " + ProductPresentation.displayName + " / 更新日志 / 重播引导",.about,"about","版本 帮助"), .init("导出诊断报告",.about,"about","日志 隐私 数据")
  ]
  static func matching(_ query: String) -> [Self] {
    let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard !words.isEmpty else { return [] }
    return all.filter { entry in
      let haystack = ([entry.title,tr(entry.title),entry.keywords,entry.destination.title,tr(entry.destination.title),entry.destination.subTitle,tr(entry.destination.subTitle)].joined(separator:" ")).lowercased()
      return words.allSatisfy { haystack.contains($0) }
    }
  }
}

/// Small static dot-matrix accents; labels and controls remain native system typography.
struct SettingsPixelGlyph: View {
  let pattern: [String]
  let tint: Color
  var body: some View {
    Canvas { context,size in
      guard !pattern.isEmpty else { return }
      let count = CGFloat(pattern.count)
      let cell = min(size.width,size.height)/count
      let side = cell*0.74
      for (row,line) in pattern.enumerated() {
        for (col,bit) in line.enumerated() where bit == "1" {
          let r = CGRect(x:CGFloat(col)*cell+(cell-side)/2,y:CGFloat(row)*cell+(cell-side)/2,width:side,height:side)
          context.fill(Path(roundedRect:r,cornerRadius:0.35),with:.color(tint))
        }
      }
    }.accessibilityHidden(true)
  }
}
