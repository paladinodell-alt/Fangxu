// MARK: - 功能模块：采样策略与运行辅助
// 职责：集中定义后台采样频率、计时器容差与内存运行日志。
// 主要入口：RuntimePolicy；RuntimeLogStore
// 数据与边界：运行日志只记录设备与连接状态，绝不写入账号、密钥或按键正文。
// 维护索引：../../docs/功能索引.md

import Foundation

enum RuntimePolicy {
    static let batteryRefreshInterval: TimeInterval = 10
    static let timerTolerance: TimeInterval = 1.5
    static let systemRefreshInterval: TimeInterval = 15
    static let systemTimerTolerance: TimeInterval = 2
    static let tokenRefreshInterval: TimeInterval = 4
    static let tokenTimerTolerance: TimeInterval = 0.8
    static let mouseWakeRefreshCooldown: TimeInterval = 5
    static let fnMapperHealthCheckInterval: TimeInterval = 5
    static let fnMapperHealthTimerTolerance: TimeInterval = 1
}

// MARK: - 功能注释：运行日志
// 缓存必要的运行状态，避免把账号或 API 凭据写入日志。
final class RuntimeLogStore {
    private let lock = NSLock()
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()
    private var entries: [String] = []
    private var lastValues: [String: String] = [:]
    private let maximumEntryCount = 200

    func append(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        appendLocked(message)
    }

    private func appendLocked(_ message: String) {
        entries.append("[\(formatter.string(from: Date()))] \(message)")
        if entries.count > maximumEntryCount {
            entries.removeFirst(entries.count - maximumEntryCount)
        }
    }

    func appendChanged(key: String, _ message: String) {
        lock.lock()
        defer { lock.unlock() }
        guard lastValues[key] != message else { return }
        lastValues[key] = message
        appendLocked(message)
    }
}
