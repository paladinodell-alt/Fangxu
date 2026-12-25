import AppKit
import SwiftUI
import IslandKit

@MainActor final class DeepSeekAccess: NSObject, NSWindowDelegate {
    private let onAPIKeySaved: () -> Void
    private var keyWindow: NSWindow?
    private var saving = false
    init(onAPIKeySaved: @escaping () -> Void) {
        self.onAPIKeySaved = onAPIKeySaved; super.init()
    }
    func start() {
        let center = NotificationCenter.default
        center.addObserver(self, selector:#selector(openWeb),name:.init("App.DeepSeek.Web"),object:nil)
        center.addObserver(self, selector:#selector(openKey),name:.init("App.DeepSeek.Key"),object:nil)
    }
    @objc private func openWeb() {
        NSWorkspace.shared.open(URL(string:"https://platform.deepseek.com/usage")!)
    }
    private func present(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func openKey() {
        guard AgentCollectionPolicy.shared.isEnabled(.deepSeek) else { return }
        if let keyWindow { present(keyWindow); return }
        let form = DeepSeekKeyForm(saving: { [weak self] busy in self?.saving = busy }) { [weak self] in
            self?.onAPIKeySaved()
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: form))
        window.styleMask = [.titled, .closable]
        window.title = "DeepSeek · API Key"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        keyWindow = window
        present(window)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { sender !== keyWindow || !saving }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === keyWindow { keyWindow = nil }
    }

}

private struct DeepSeekKeyForm: View {
    var saving: (Bool) -> Void
    var changed: () -> Void
    private let service = DeepSeekBalanceService.shared
    @State private var configured = DeepSeekBalanceService.shared.hasAPIKey
    @State private var key = ""
    @State private var verifying = false
    @State private var confirm = false
    @State private var message = ""
    @State private var validationTask: URLSessionDataTask?
    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            HStack {
                Text("DeepSeek API Key").font(.headline)
                Spacer()
                Text(configured ? "已配置" : "未配置").foregroundStyle(.secondary)
            }
            Text("仅向 api.deepseek.com 查询余额，不调用模型。密钥仅保存在公开版专属 macOS 钥匙串中，与官网登录、Harness 相互独立。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            SecureField(configured ? "输入新密钥以替换现有配置" : "输入 API Key",text:$key)
                .disabled(verifying).onSubmit { save() }
            HStack {
                Link("获取 API Key",destination:URL(string:"https://platform.deepseek.com/api_keys")!)
                Spacer()
                if configured { Button("移除", role:.destructive) { confirm = true } }
                Button(verifying ? "正在验证…" : "验证并保存") { save() }
                    .buttonStyle(.borderedProminent).disabled(key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }.disabled(verifying)
            Text(message).font(.callout).foregroundStyle(.secondary).frame(minHeight:20)
        }.padding(22).frame(width:440)
        .onReceive(NotificationCenter.default.publisher(for:AgentCollectionPolicy.changed)) { _ in
            if !AgentCollectionPolicy.shared.isEnabled(.deepSeek) {
                validationTask?.cancel()
                message = "智能体已关闭，暂停验证，已保存的配置保留。"
            }
        }
        .alert("移除此设备上的 API Key？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("移除",role:.destructive) {
                do {
                    try service.clearAPIKey()
                    key = ""; configured = false; message = "本机密钥已移除，官网密钥未撤销。"; changed()
                } catch { message = "无法移除，请检查文件权限。" }
            }
        }
    }
    private func save() {
        let policy = AgentCollectionPolicy.shared
        guard let permit = policy.permit(.deepSeek), !verifying, !key.isEmpty else { return }
        saving(true)
        verifying = true
        message = ""
        validationTask = service.validateAndSave(key, allowed:{ policy.permits(permit) }) { result in
            validationTask = nil
            saving(false)
            verifying = false
            key = ""
            guard policy.permits(permit) else { message = "智能体已关闭，未保存。"; return }
            switch result {
            case .success: configured = true; message = "验证成功，已保存。"; changed()
            case .failure(let error): message = error.localizedDescription + "，未保存。"
            }
        }
    }
}
