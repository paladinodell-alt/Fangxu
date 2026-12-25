// MARK: - 功能模块：额度查询传输与状态呈现
// 职责：封装 JSON-RPC 读写期限、查询历史及新鲜/刷新/失败界面状态。
// 主要入口：CodexQuotaRPCTransport；CodexQuotaPresentation.make
// 数据与边界：失败保留明确标记的历史值；查询记录只保留必要指标，不记录凭据或完整响应。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import AppKit
import Darwin
import Foundation

/// 专用于 应用自己启动的额度子进程；不寻找或终止外部 Codex 进程。
final class CodexQuotaRPCTransport {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var lines = CodexRPCLineBuffer()
    private var stopped = false
    private let grace: TimeInterval

    init(executable: URL, arguments: [String], environment: [String: String], grace: TimeInterval = 0.3) throws {
        self.grace = max(0, min(grace, 1))
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        if let path = environment["CODEX_HOME"] { process.currentDirectoryURL=URL(fileURLWithPath:path,isDirectory:true) }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // 子进程提前退出时，让写入抛出错误，而不是 SIGPIPE 终止整个应用。
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        for handle in [input.fileHandleForWriting, output.fileHandleForReading] {
            let fd = handle.fileDescriptor
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
    }

    deinit { shutdown() }

    func send(_ object: [String: Any], deadline: TimeInterval, allowed: () -> Bool = { true }) throws {
        guard allowed(), !stopped else { throw CodexUsageReadError.connectionClosed }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(10)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(input.fileHandleForWriting.fileDescriptor, events: Int16(POLLOUT), deadline: deadline, allowed:allowed)
                let count = Darwin.write(input.fileHandleForWriting.fileDescriptor,
                                         bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count > 0 { offset += count }
                else if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                else { throw CodexUsageReadError.connectionClosed }
            }
        }
    }

    func response(id: Int, deadline: TimeInterval, allowed: () -> Bool = { true }) throws -> [String: Any] {
        guard allowed(), !stopped else { throw CodexUsageReadError.connectionClosed }
        if let value = try lines.append(Data(), responseID: id) { return value }
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            try wait(output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), deadline: deadline, allowed:allowed)
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            if count > 0 {
                if let value = try lines.append(Data(bytes.prefix(count)), responseID: id) { return value }
            } else if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            else { throw CodexUsageReadError.connectionClosed }
        }
    }

    private func wait(_ fd: Int32, events: Int16, deadline: TimeInterval, allowed: () -> Bool) throws {
        while true {
            guard allowed() else { throw CodexUsageReadError.connectionClosed }
            // 单调时钟 + 非阻塞 I/O：不依赖子进程配合退出，也不受系统校时影响。
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw CodexUsageReadError.responseTimedOut }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32(max(1, min(100, remaining * 1000))))
            if result > 0 {
                if descriptor.revents & events != 0 { return }
                throw CodexUsageReadError.connectionClosed
            }
            if result < 0 && errno != EINTR { throw CodexUsageReadError.connectionClosed }
        }
    }

    private struct ChildIdentity: Hashable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64

        static func read(_ pid: pid_t) -> Self? {
            guard pid > 1 && pid != getpid() else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return Self(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        }

        func signal(_ value: Int32) {
            // 复核启动时间，避免 PID 已被系统复用时误伤无关进程。
            guard Self.read(pid) == self else { return }
            _ = kill(pid, value)
        }
    }

    func shutdown() {
        guard !stopped else { return }
        stopped = true
        var owned = Set<ChildIdentity>()
        func discover(_ pid: pid_t, depth: Int = 0) {
            guard depth < 12, owned.count < 512, let identity = ChildIdentity.read(pid) else { return }
            owned.insert(identity)
            var children = [pid_t](repeating: 0, count: 512)
            // proc_listchildpids 返回 PID 数量，只有 buffersize 参数使用字节单位。
            let count = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
            if count > 0 {
                for child in children.prefix(min(children.count, Int(count))) {
                    discover(child, depth: depth + 1)
                }
            }
        }
        // 只以自己仍存活的 Process 为根捕获后代，不根据名称或全局进程组杀进程。
        if process.isRunning { discover(process.processIdentifier) }
        try? input.fileHandleForWriting.close()
        owned.forEach { $0.signal(SIGTERM) }
        let deadline = ProcessInfo.processInfo.systemUptime + grace
        while ProcessInfo.processInfo.systemUptime < deadline {
            if !owned.contains(where: { ChildIdentity.read($0.pid) == $0 }) { break }
            if process.isRunning { discover(process.processIdentifier) }
            usleep(10_000)
        }
        owned.forEach { $0.signal(SIGKILL) }
        // 不调用无界 waitUntilExit / availableData；Foundation 负责回收直接子进程。
        try? output.fileHandleForReading.close()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
    }
}

struct CodexQuotaPresentation {
    let value: String
    let status: String
    let detail: String
    let isHistorical: Bool
    let progress: Double

    static func resetCountdown(seconds: TimeInterval, showsMinutes: Bool) -> String {
        if seconds <= 60 { return "即将重置" }
        if showsMinutes && seconds < 3_600 { return "\(Int(ceil(seconds / 60)))分钟后" }
        if seconds < 86_400 { return "\(Int(ceil(seconds / 3_600)))小时后" }
        return "\(Int(ceil(seconds / 86_400)))天后"
    }

    static func make(usage: CodexUsageSnapshot?, refreshing: Bool, error: String?, now: Date = Date()) -> Self {
        guard let usage else {
            return Self(value: "--", status: refreshing ? "查询中" : "待重试",
                        detail: error ?? "尚无成功查询记录", isHistorical: false, progress: 0)
        }
        let age = max(0, now.timeIntervalSince(usage.updatedAt))
        let ageText = age < 60 ? "刚刚" : "\(Int(age / 60))分钟前"
        let format = DateFormatter()
        format.dateFormat = "MM-dd HH:mm:ss"
        let historical = refreshing || !usage.isCurrent(at: now, refreshFailed: error != nil)
        let remaining = Int(usage.remainingPercent.rounded())
        let state = refreshing ? "正在刷新" : (error != nil ? "查询失败，自动重试" : "等待刷新")
        let detail = "上次确认剩余 \(remaining)% · \(ageText)（\(format.string(from: usage.updatedAt))）\n"
            + "下次重置：\(format.string(from: usage.resetsAt))\n"
            + (historical ? state : "官方最新查询已确认") + (error.map { "：\($0)" } ?? "")
        let seconds = max(0, usage.resetsAt.timeIntervalSince(now))
        let reset = resetCountdown(seconds: seconds, showsMinutes: false)
        return Self(value: historical ? "上次\(remaining)%" : "\(remaining)%",
                    status: refreshing ? "刷新中" : (historical ? "待重试" : reset),
                    detail: detail, isHistorical: historical, progress: usage.remainingPercent / 100)
    }

    static func makeFiveHour(usage: CodexUsageSnapshot?, refreshing: Bool, error: String?, now: Date = Date()) -> Self {
        guard let usage else {
            return Self(value: "--", status: refreshing ? "查询中" : "待重试",
                        detail: error ?? "尚无成功查询记录", isHistorical: false, progress: 0)
        }
        guard let fiveHourRemaining = usage.fiveHourRemainingPercent else {
            let historical = refreshing || !usage.isCurrent(at: now, refreshFailed: error != nil)
            let suffix = refreshing ? "（正在刷新）" : (error.map { "：\($0)" } ?? "")
            return Self(value: "--",
                        status: refreshing ? "刷新中" : (error != nil ? "待重试" : "未返回"),
                        detail: "5小时限额：官方未返回短周期窗口" + suffix,
                        isHistorical: historical,
                        progress: 0)
        }
        let age = max(0, now.timeIntervalSince(usage.updatedAt))
        let ageText = age < 60 ? "刚刚" : "\(Int(age / 60))分钟前"
        let format = DateFormatter()
        format.dateFormat = "MM-dd HH:mm:ss"
        let historical = refreshing || !usage.isFiveHourCurrent(at: now, refreshFailed: error != nil)
        let remaining = Int(fiveHourRemaining.rounded())
        let state = refreshing ? "正在刷新" : (error != nil ? "查询失败，自动重试" : "等待刷新")
        let resetLine = usage.fiveHourResetsAt.map { "下次重置：\(format.string(from: $0))\n" } ?? ""
        let detail = "5小时限额上次确认剩余 \(remaining)% · \(ageText)（\(format.string(from: usage.updatedAt))）\n"
            + resetLine
            + (historical ? state : "官方最新查询已确认") + (error.map { "：\($0)" } ?? "")
        let reset = usage.fiveHourResetsAt.map {
            resetCountdown(seconds: $0.timeIntervalSince(now), showsMinutes: true)
        } ?? "官方确认"
        return Self(value: historical ? "上次\(remaining)%" : "\(remaining)%",
                    status: refreshing ? "刷新中" : (historical ? "待重试" : reset),
                    detail: detail, isHistorical: historical, progress: fiveHourRemaining / 100)
    }
}
