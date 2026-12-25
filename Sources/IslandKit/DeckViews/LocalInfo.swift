import SwiftUI
import UniformTypeIdentifiers

enum LocalInfo {
  static let version =
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")
    + " (" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—") + ")"
  static func report(_ store: Store) -> String {
    let appName = ProductPresentation.displayName
    var lines = [
      "\(appName) \(version)", ProcessInfo.processInfo.operatingSystemVersionString,
      "事件桥运行：\(store.live)",
      "提示音资源：\(builtInChimeResources.filter{Bundle.main.url(forResource:$0,withExtension:"wav") != nil}.count)/\(builtInChimeResources.count)",
    ]
    for agent in agents {
      let items = store.all.filter { $0.agent == agent }
      lines.append(
        "\(agentName(agent)) 启用：\(enabled(agent)) 会话：\(items.count) CLI：\(items.filter{$0.origin?.hasPrefix("CLI")==true}.count) 等待处理：\(store.items.filter{$0.agent==agent && $0.phase.waiting}.count)"
      )
    }
    return lines.joined(separator: "\n")
  }
  static func export(_ s: Store) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = ProductPresentation.displayName + " 诊断.txt"
    panel.allowedContentTypes = [.plainText]
    NSApp.activate(ignoringOtherApps: true)
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      do { try report(s).write(to: url, atomically: true, encoding: .utf8) } catch {
        NSApp.presentError(error)
      }
    }
  }
}
struct LocalInfoCard: View {
  @ObservedObject var s: Store
  @State var notes = false
  var body: some View {
    Card("本机版本") {
      HStack {
        Text(verbatim: ProductPresentation.displayName)
        Spacer()
        Text(LocalInfo.version).foregroundStyle(.secondary)
        Button("更新日志") { notes.toggle() }
      }.padding(.vertical, 10)
      if notes {
        let changes =
          "0.1.0 · 公开测试版。支持用量、工时、系统状态与便签；独立数据域，未授权来源不采集。审批与提问请回原智能体。"
        Text(changes).font(.caption)
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(
            .bottom, 10)
      }
      Divider()
      HStack {
        Button("重播安装引导") { s.onGuide?() }
        Spacer()
        Button("导出诊断报告…") { LocalInfo.export(s) }
      }.padding(.vertical, 10)
      Text("仅导出版本、连接状态和计数，不含路径、对话或密钥。").font(.caption).foregroundStyle(.secondary).padding(
        .bottom, 10)
    }
  }
}
