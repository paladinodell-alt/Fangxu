import SwiftUI
import Combine
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import Darwin

// MARK: - View Model

@MainActor
final class CodexHookSettingsModel: ObservableObject {
    @Published private(set) var diagnosis: CodexHookDiagnosis?
    @Published private(set) var lastApplied: CodexHookAppliedChange?
    @Published private(set) var isBusy = false
    @Published var banner: String?

    private let service: CodexHookService

    init(service: CodexHookService = CodexHookService()) {
        self.service = service
    }

    func refresh() {
        guard !isBusy else { return }
        self.diagnosis = service.diagnose()
    }

    func apply() {
        guard !isBusy,
              let diagnosis,
              diagnosis.canApply,
              let baseline = diagnosis.baseline else {
            return
        }

        isBusy = true
        defer { isBusy = false }

        do {
            if let change = try service.apply(expected: baseline) {
                lastApplied = change
                banner = change.createdFile ? "已新建 hooks.json。" : "已写入 hooks.json，并已备份原文件。"
            } else {
                banner = "没有需要写入的更改。"
            }
        } catch let error as CodexHookError {
            banner = "未写入：\(error.message)"
        } catch {
            banner = "未写入：操作失败。"
        }

        self.diagnosis = service.diagnose()
    }

    func rollbackLastChange() {
        guard !isBusy, let change = lastApplied else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            try service.rollback(change)
            lastApplied = nil
            banner = "已撤销本次写入，恢复修改前内容。"
        } catch let error as CodexHookError {
            banner = "未回滚：\(error.message)"
        } catch {
            banner = "未回滚：操作失败。"
        }

        self.diagnosis = service.diagnose()
    }

    func exportReport() {
        guard let diagnosis else { return }

        do {
            let report = service.makeReport(from: diagnosis)
            let data = try report.encodedJSON()

            let panel = NSSavePanel()
            panel.title = "导出 Codex 接入报告"
            panel.nameFieldStringValue = "codex-hooks-report.json"
            panel.allowedContentTypes = [UTType.json]
            panel.canCreateDirectories = true

            guard panel.runModal() == .OK, let url = panel.url else {
                return
            }
            try data.write(to: url, options: .atomic)
            banner = "已导出报告（不含命令、路径或配置内容）。"
        } catch {
            banner = "报告导出失败。"
        }
    }
}

// MARK: - SwiftUI View

@MainActor
struct CodexHookSettings: View {
    @StateObject private var model: CodexHookSettingsModel
    @State private var detailsExpanded = false
    init(service: CodexHookService = CodexHookService()) {
        _model = StateObject(wrappedValue:CodexHookSettingsModel(service:service))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("默认只读监看 ~/.codex。按需补齐 Hook 可增强状态提示，审批和提问始终在原 Codex 软件处理。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            statusSection
            actionsSection
            DisclosureGroup("事件与诊断详情", isExpanded: $detailsExpanded) {
                eventsSection
                Button("导出脱敏报告") { model.exportReport() }
                    .disabled(model.isBusy || model.diagnosis == nil)
                    .padding(.top, 8)
            }

            if let banner = model.banner {
                Text(banner)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("仅按需补齐或撤销本次写入才修改配置。配置存在不等于已实际触发；请在 Codex 内按需审查并信任 Hook。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .topLeading)

    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let diagnosis = model.diagnosis {
                if let message = diagnosis.issueMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                } else if !diagnosis.binaryExecutable {
                    Label("本机可执行文件不可用", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if diagnosis.events.contains(where: { $0.state == .blocked }) {
                    Label("存在冲突接入，须人工检查；本工具不会覆盖。", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if diagnosis.permissionRequestPreserved && diagnosis.changedEvents.isEmpty {
                    Label("常规观察已配置；原审批流程保持不变。", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                } else if diagnosis.changedEvents.isEmpty {
                    Label("观察 Hook 已配置，无需写入。", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("有 \(diagnosis.changedEvents.count) 个观察事件可补齐。", systemImage: "wrench.and.screwdriver.fill")
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 10) {
                    Text(diagnosis.fileExists ? "hooks.json 已存在" : "hooks.json 尚未创建")
                    Text(diagnosis.pathSafe ? "路径安全检查通过" : "路径不安全")
                    Text(diagnosis.parseable ? "JSON 可解析" : "JSON 不可解析")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if !diagnosis.binaryExecutable {
                    Label("未检测到 " + ProductPresentation.displayName + " 安装程序的可执行文件；暂不允许写入 Hook。", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } else {
                Text("点击检测以查看公开版独立 Codex Hook")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private var eventsSection: some View {
        Group {
            if let diagnosis = model.diagnosis {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(diagnosis.events, id: \.event) { event in
                        HStack(spacing: 10) {
                            Circle().fill(statusColor(event.state)).frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(event.event).font(.system(.callout, design: .monospaced))
                                if event.event == CodexHookConstants.permissionRequestEvent {
                                    Text("仅等待状态；原 Codex 决定").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 5)
                            Text(statusText(event)).font(.caption).foregroundStyle(.secondary)
                        }
                        if event.event != diagnosis.events.last?.event { Divider() }
                    }
                }
                .padding(.vertical, 6)

            }
        }
    }

    private var actionsSection: some View {
        HStack(spacing: 10) {
            Button("重新诊断") {
                model.refresh()
            }
            .disabled(model.isBusy)

            Button("补齐观察 Hook") {
                model.apply()
            }
            .disabled(model.isBusy || !(model.diagnosis?.canApply ?? false))

            if model.lastApplied != nil {
                Button("撤销本次写入") {
                    model.rollbackLastChange()
                }
                .disabled(model.isBusy)
            }


            Spacer()
        }
    }

    private func statusColor(_ state: CodexHookEventState) -> Color {
        switch state {
        case .blocked:
            return .red
        case .willAdd, .willAppend, .willMigrate:
            return .orange
        case .alreadyRegistered:
            return .green
        case .permissionRequestPreserved:
            return .gray
        }
    }

    private func statusText(_ event: CodexHookEventDiagnosis) -> String {
        switch event.state {
        case .blocked:
            return "已阻止"
        case .willAdd:
            return "待添加"
        case .willMigrate:
            return "待迁移（旧接入）"
        case .willAppend:
            return "将追加（保留原有配置）"
        case .alreadyRegistered:
            return "已配置"
        case .permissionRequestPreserved:
            return "其他审批 Hook 不变"
        }
    }
}
