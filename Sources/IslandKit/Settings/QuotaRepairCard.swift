import SwiftUI

struct QuotaRepairCard: View {
    @ObservedObject private var usage = Usage.shared
    @State private var showSetupConfirmation = false

    private func row(_ title: String, _ result: QuotaRepairResult) -> some View {
        let tint: Color = result.status == .healthy ? .green
            : result.status == .idle ? .secondary
            : result.status == .checking ? SettingsPalette.accent : .orange
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: result.status == .healthy ? "checkmark.circle.fill"
                  : result.status == .idle ? "circle.dotted"
                  : result.status == .checking ? "arrow.triangle.2.circlepath"
                  : "exclamationmark.circle")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(tint)
                .frame(width: 16)
            Text(title).font(.system(size: 12, weight: .medium))
            Spacer(minLength: 5)
            Text(result.detail)
                .font(.system(size: 11)).foregroundStyle(tint)
                .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
            if let date = result.verifiedAt {
                Text(date.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }.padding(.vertical, 10)
            .help(result.detail + (result.verifiedAt.map { " · 官方确认 " + $0.formatted() } ?? ""))
    }

    var body: some View {
        let report = usage.quotaRepairReport
        Card("额度接入") {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("首次匹配与修复").font(.system(size: 12))
                    Text("连接官方额度来源；失效时重新验证。").font(.system(size: 11))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 5)
                if report.isChecking { ProgressView().controlSize(.small) }
                Button("首次匹配") { IslandDeck.shared.sendDevice(.quotaRepair(.match)) }
                    .accessibilityIdentifier("quota-first-match")
                Button("修复额度") { IslandDeck.shared.sendDevice(.quotaRepair(.repair)) }
                    .accessibilityIdentifier("quota-repair")
            }.buttonStyle(.bordered).controlSize(.small).disabled(report.isChecking)
                .padding(.vertical, 9)
            Divider()
            row("Codex", report.codex)
            if report.codex.status == .signInRequired {
                HStack {
                    Text("公开版使用独立 Codex CLI 登录配置，不读取其他应用的凭据。请按接入说明完成登录后再试。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("复制独立登录命令") { IslandDeck.shared.sendDevice(.prepareCodexQuotaSetup) }
                        .controlSize(.small)
                }.padding(.bottom, 8)
            }
            Divider()
            row("Antigravity", report.antigravity)
            if [.trustRequired, .setupRequired, .signInRequired].contains(report.antigravity.status) {
                HStack {
                    Text("只在专用空工作区进行官方设置，需你本人确认。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("完成官方设置…") { showSetupConfirmation = true }
                        .controlSize(.small).help(report.setupDirectory ?? "专用额度查询工作区")
                }.padding(.bottom, 8)
            }
            if let notice = report.actionNotice {
                Text(notice).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
            }
            if [.missingCLI, .untrustedCLI].contains(report.antigravity.status) {
                Text("请先安装官方 Antigravity CLI，再重新匹配。")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            Divider()
            Text("DeepSeek 可打开官网查看用量，应用仅使用公开余额 API。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 8)
        }
        .confirmationDialog("完成 Antigravity 官方设置", isPresented: $showSetupConfirmation, titleVisibility: .visible) {
            Button("复制命令并打开终端") { IslandDeck.shared.sendDevice(.prepareAntigravityQuotaSetup) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("专用空工作区：\n" + (report.setupDirectory ?? "尚未取得安全路径") +
                 "\n程序不会替你信任目录、提交登录信息或发送模型请求。请自行粘贴命令并确认官方提示，完成后再次检查额度。")
        }
    }
}
