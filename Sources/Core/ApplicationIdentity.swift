// MARK: - 功能模块：正式安装与诊断身份
// 职责：区分正式运行、菜单栏验收与自检进程，避免诊断进程注册真实菜单栏状态项或修改开机启动项。
// 主要入口：ApplicationIdentity
// 数据与边界：保持稳定安装路径与专属 LaunchAgent 标签，确保系统辅助功能权限持续沿用。
// 维护索引：../../docs/功能索引.md

import Foundation
import IslandKit

enum ApplicationIdentity {
    static let bundleIdentifier = ProductIdentity.bundleIdentifier
    static let executableName = ProductIdentity.executableName
    static let installedBundlePath = ProductIdentity.installedBundlePath
    static let installedExecutablePath = ProductIdentity.installedExecutablePath
    static let launchAgentLabel = ProductIdentity.launchAgentLabel
    static let applicationSupportDirectoryName = ProductIdentity.applicationSupportDirectoryName

    // These must correspond to terminating dispatch branches in main.swift.
    static var isDiagnosticLaunch: Bool {
        DiagnosticLaunchPolicy.isDiagnostic(CommandLine.arguments)
    }
}
