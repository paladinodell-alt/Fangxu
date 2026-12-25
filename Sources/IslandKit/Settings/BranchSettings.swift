import SwiftUI

struct BranchSettings: View {
  @State private var paths: [String]
  let auditMode: Bool
  init(auditMode: Bool = false) {
    self.auditMode = auditMode
    _paths = State(initialValue:auditMode ? [] : (prefs.stringArray(forKey:CodexBranches.key) ?? []))
  }
  @State private var editing = false
  @State private var input = ""
  @State private var warning = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Card("公开版独立 Codex Hook") {
        if auditMode {
          CodexHookSettings(service: CodexHookService(homeDirectory:base.appendingPathComponent("settings-hook-fixture"),binaryPath:"/nonexistent/fangxu-test"))
            .disabled(true)
        } else { CodexHookSettings() }
      }
      Card("其他 Codex 数据源（只读）") {
        Text("一般无需设置。仅启用智能体后监看官方标准日志目录；仅使用独立 Codex 数据目录时添加。额外目录只读，不会写入 Hook 或删除会话。")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
          .padding(.vertical, 8)
        if paths.isEmpty {
          Label("未配置额外数据源", systemImage:"folder").font(.caption).foregroundStyle(.secondary)
            .padding(.vertical, 5)
        }
        ForEach(paths, id: \.self) { path in
          HStack {
            VStack(alignment: .leading) {
              Text(verbatim: (path as NSString).abbreviatingWithTildeInPath).lineLimit(1)
                .truncationMode(.middle)
              let dir = URL(fileURLWithPath: path)
              Text(
                fm.isReadableFile(atPath: dir.appendingPathComponent("state_5.sqlite").path)
                  ? "本地会话 · 只读" : "尚未找到可读取的会话索引"
              ).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
              paths.removeAll { $0 == path }
              save()
            } label: {
              Image(systemName: "minus.circle")
            }.buttonStyle(.plain).help("移除仅方序的读取路径，不删除任何文件")
          }.padding(.vertical, 8)
          Divider()
        }
        if editing {
          VStack(alignment: .leading, spacing: 8) {
            Text("选择独立 Codex 数据目录；实际监看需要可读的 state_5.sqlite，也可先添加配置目录，等候索引建立。")
              .font(.caption).foregroundStyle(.secondary)
            HStack {
              TextField("~/.internal-codex", text: $input).onSubmit(add)
              Button("选择目录") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.showsHiddenFiles = true
                if panel.runModal() == .OK, let path = panel.url?.path { input = path }
              }
              Button("取消") { reset() }
              Button("添加", action: add).disabled(input.isEmpty)
            }
            if !warning.isEmpty { Text(warning).foregroundStyle(.orange).font(.caption) }
          }.padding(.vertical, 10)
        } else {
          Button("添加数据源…") { editing = true }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
        }
      }
    }
  }

  private func add() {
    guard let root = CodexBranches.canonical(input, home: home) else {
      warning = "目录不存在、不可读或缺少 Codex 数据或配置标记。"
      return
    }
    guard CodexBranches.roots(paths + [root.path], home: home).count
      > CodexBranches.roots(paths, home: home).count else {
      warning = "该路径已配置"
      return
    }
    paths.append(root.path)
    save()
    reset()
  }
  private func reset() {
    warning = ""
    input = ""
    editing = false
  }
  private func save() { prefs.set(paths, forKey: CodexBranches.key) }
}
