// MARK: - 功能模块：应用主入口与内置安全自检
// 职责：分发内置回归自检命令行参数，并在正式启动时执行安装路径与单实例门禁，启动 AppDelegate。
// 主要入口：顶层启动流
// 数据与边界：诊断与自检分支在退出前不创建系统菜单栏状态项，不改写用户正式数据。
// 维护索引：../../docs/功能索引.md

import AppKit
import Foundation
import IslandKit

// 处理 Island 子命令（--run-filter / --event）
HostBridge.handleCommand()

if let unsupported = DiagnosticLaunchPolicy.unsupported(CommandLine.arguments) {
    fputs("不支持的诊断参数：\(unsupported)\n", stderr)
    exit(64)
}

private func makeSyntheticIslandSnapshot(now: Date = Date()) -> [String: Any] {
    let iso = ISO8601DateFormatter()
    let dayFormatter = DateFormatter()
    dayFormatter.locale = Locale(identifier: "en_US_POSIX")
    dayFormatter.dateFormat = "yyyy-MM-dd"
    let todayKey = dayFormatter.string(from: now)
    let fiveHourReset = iso.string(from: now.addingTimeInterval(3 * 3600))
    let weeklyReset = iso.string(from: now.addingTimeInterval(4 * 86400))

    return [
        "weekEnd": todayKey,
        "codex": [
            "today": 125_400,
            "active": 1,
            "stale": false,
            "updatedAt": iso.string(from: now),
            "plan": "pro",
            "windows": [
                ["kind": "session", "remainingPercent": 72.0, "resetsAt": fiveHourReset],
                ["kind": "weekly", "remainingPercent": 84.0, "resetsAt": weeklyReset],
            ],
            "extras": [
                "resetCount": 1,
                "resets": [["type": "weekly", "expiresAt": weeklyReset]],
                "balance": "125.0",
                "unlimited": false,
            ],
            "tasks": [],
            "models": ["gpt-5.4": 125_400],
            "analytics": [
                "days": [todayKey: 125_400],
                "month": 1_240_000,
                "today": todayKey,
                "metrics": [["label": "累计 Token", "tokens": 9_800_000]],
                "model": "gpt-5.4",
            ],
        ] as [String: Any],
        "gemini": [
            "today": 64_200,
            "active": 1,
            "stale": false,
            "updatedAt": iso.string(from: now),
            "windows": [
                ["kind": "session", "remainingPercent": 90.0, "resetsAt": fiveHourReset],
                ["kind": "weekly", "remainingPercent": 80.0, "resetsAt": weeklyReset],
            ],
            "recentRateSamples": [],
            "recentOutputRateSamples": [],
            "models": ["Gemini": 64_200],
            "analytics": [
                "days": [todayKey: 64_200],
                "month": 420_000,
                "today": todayKey,
                "metrics": [["label": "累计 Token", "tokens": 2_100_000]],
                "model": "Gemini",
            ],
        ] as [String: Any],
        "deepseek": [
            "today": 42_000,
            "total": 860_000,
            "models": ["deepseek-chat": 42_000],
            "recentRateSamples": [],
            "recentOutputRateSamples": [],
            "activeAt": NSNull(),
            "balance": 88.5,
            "currency": "CNY",
            "updatedAt": iso.string(from: now),
            "stale": false,
        ] as [String: Any],
        "work": [
            "todaySeconds": 16_200,
            "activeSeconds": 16_200,
            "timeline": [],
        ] as [String: Any],
        "notes": [
            "items": [
                ["id": "preview-note-1", "title": "验收 " + ProductPresentation.displayName + " 构建产物"],
                ["id": "preview-note-2", "title": "检查内外屏刘海展开尺寸与审批优先"],
            ],
            "error": NSNull(),
            "feedback": [:] as [String: String],
        ] as [String: Any],
        "system": [
            "cpuUsage": 0.24,
            "cpuTemp": 52.0,
            "memoryUsedGB": 14.2,
            "systemWatts": 12.6,
            "thermalState": "正常",
        ] as [String: Any],
        "rate": 24.5,
        "outputRate": 14.2,
        "dayAppearance": false,
        "capsule": [
            "countdown": ["days": 42, "label": "目标日"],
        ] as [String: Any],
    ]
}

private final class PreviewIslandDelegate: NSObject, NSApplicationDelegate {
    private let host = HostBridge()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let snapshot = makeSyntheticIslandSnapshot()
        host.start(
            notification,
            previewOnly: true,
            refresh: {},
            device: { command in NSLog("Preview device command: %@", String(describing: command)) },
            notes: { command in NSLog("Preview notes command: %@", command.operation.rawValue) }
        )
        host.consume(snapshot)
        host.loadPreviewSessions()
        host.showPanel()
    }

    func applicationWillTerminate(_ notification: Notification) {
        host.stop(notification)
    }
}

if CommandLine.arguments.contains("--self-test-island") {
    _ = NSApplication.shared
    let result = HostBridge.runSelfTest(snapshot: makeSyntheticIslandSnapshot())
    result.lines.forEach { print($0) }
    exit(result.passed ? 0 : 25)
}

if CommandLine.arguments.contains("--preview-island") {
    let application = NSApplication.shared
    let previewDelegate = PreviewIslandDelegate()
    application.delegate = previewDelegate
    application.setActivationPolicy(.accessory)
    withExtendedLifetime(previewDelegate) {
        application.run()
    }
    exit(0)
}

// MARK: - 内置安全回归自检（build.sh 阶段 4 调用）

if CommandLine.arguments.contains("--self-test-token-boundary") {
    let passed = CodexTokenMonitor().selfTestTaskBoundary()
    print("\(passed ? "PASS" : "FAIL")\tToken 状态\t旧 5.5K 不继承，运行任务不因短暂停顿消失")
    exit(passed ? 0 : 17)
}

if CommandLine.arguments.contains("--self-test-token-large-log") {
    let passed = CodexTokenMonitor().selfTestLargeLogAndDailyCache()
    print("\(passed ? "PASS" : "FAIL")\tToken 大日志\t低内存边界读取、任务结束、跨日缓存")
    exit(passed ? 0 : 19)
}

if CommandLine.arguments.contains("--self-test-token-durable-ledger") {
    let passed = CodexTokenMonitor().selfTestDurableDeletedHistoryLedger()
    print("\(passed ? "PASS" : "FAIL")\tToken 持久账本\t删除保留、新会话增量、不重复累加")
    exit(passed ? 0 : 23)
}

if CommandLine.arguments.contains("--self-test-public-work-cursor") {
    let fm=FileManager.default
    let box=fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches").appendingPathComponent("fangxu-public-work-qa-"+UUID().uuidString,isDirectory:true)
    defer { try? fm.removeItem(at:box) }
    let logs=box.appendingPathComponent("logs",isDirectory:true)
    let file=logs.appendingPathComponent("rollout-SYNTHETIC_PRIVATE_PATH.jsonl")
    let ledger=box.appendingPathComponent("ledger.json")
    let now=Date()
    let iso=ISO8601DateFormatter()
    func fixture(_ marker:String) -> Data {
        var rows = [[String:Any]]()
        for i in 0..<2 {
            let info:[String:Any] = ["total_token_usage":["total_tokens":10+i*10],"ignored":marker]
            let payload:[String:Any] = ["type":"token_count","info":info]
            let at = now.addingTimeInterval(Double(-90 + i*30))
            rows.append(["timestamp":iso.string(from:at),"type":"event_msg","payload":payload])
        }
        return rows.reduce(into:Data()) { data,row in
            if let encoded=try? JSONSerialization.data(withJSONObject:row,options:.sortedKeys) { data.append(encoded); data.append(10) }
        }
    }
    do {
        try fm.createDirectory(at:box,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        try fm.createDirectory(at:logs,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let marker="SYNTHETIC_PRIVATE_BODY"
        let payload=fixture(marker)
        try payload.write(to:file)
        let scanner=CodexTokenActivityScanner(roots:[logs],ledgerURL:ledger,now:{now})
        let first=try scanner.refresh()
        let bytes=try Data(contentsOf:ledger)
        let encoded=String(decoding:bytes,as:UTF8.self)
        let object=try JSONSerialization.jsonObject(with:bytes) as? [String:Any]
        let files=object?["files"] as? [String:[String:Any]] ?? [:]
        guard first.intervals.count == 1, !encoded.contains(marker), !encoded.contains(file.path),
              !encoded.contains("SYNTHETIC_PRIVATE_PATH"), !encoded.contains(payload.base64EncodedString()),
              files.count == 1, files.keys.allSatisfy({$0.count == 64}),
              files.values.allSatisfy({ ($0["prefix"] as? String)?.count == 64 && ($0["tail"] as? String)?.count == 64 }) else { throw CocoaError(.fileReadCorruptFile) }
        try fixture("SYNTHETIC_REPLACEMENT").write(to:file,options:.atomic)
        let replay=try scanner.refresh()
        guard replay.intervals == first.intervals, replay.secondsByDay == first.secondsByDay else { throw CocoaError(.fileReadCorruptFile) }
        print("PASS\t工时游标\t仅摘要，不落地正文或路径，重放不重复累计")
        exit(0)
    } catch { print("FAIL\t工时游标\t合成安全或幂等断言"); exit(26) }
}

if CommandLine.arguments.contains("--self-test-system-status") {
    let monitor = MacTemperatureMonitor(diskCounterDefaults: nil)
    _ = monitor.read() // 建立 CPU 累计计数基线。
    Thread.sleep(forTimeInterval: 1)
    let snapshot = monitor.read()
    let cpuUsage = snapshot.cpuUsage.map { "\(Int(($0 * 100).rounded()))%" } ?? "不可读"
    let cpuTemperature = snapshot.cpuAverage.map { String(format: "%.1f°C", $0) } ?? "不可读"
    let gpuTemperature = snapshot.gpuAverage.map { String(format: "%.1f°C", $0) } ?? "不可读"
    let memory = snapshot.memoryUsedBytes.map { String(format: "%.1f GB", Double($0) / 1_000_000_000) } ?? "不可读"
    let storage = snapshot.storageUsedBytes.map { String(format: "%.0f GB", Double($0) / 1_000_000_000) } ?? "不可读"
    let diskRead = snapshot.diskReadBytes.map { String(format: "%.1f GB", Double($0) / 1_000_000_000) } ?? "不可读"
    let diskWritten = snapshot.diskWrittenBytes.map { String(format: "%.1f GB", Double($0) / 1_000_000_000) } ?? "不可读"
    let cycles = snapshot.batteryCycleCount.map { "\($0) 次" } ?? "不可读"
    let systemPower = snapshot.chargingPower?.systemWatts.map { String(format: "%.1f W", $0) } ?? "不可读"
    print("PASS\tCPU 占用\t\(cpuUsage)")
    print("PASS\tCPU 温度\t\(cpuTemperature)")
    print("PASS\tGPU 温度\t\(gpuTemperature)")
    print("PASS\t内存已用\t\(memory)")
    print("PASS\t内存压力\t\(snapshot.memoryPressureName)（level \(snapshot.memoryPressureLevel)）")
    print("PASS\t存储已用\t\(storage)")
    print("PASS\t磁盘读取累计\t\(diskRead)")
    print("PASS\t磁盘写入累计\t\(diskWritten)")
    print("PASS\t整机功耗\t\(systemPower)")
    print("PASS\t电池循环\t\(cycles)")
    snapshot.fans.forEach { print("PASS\t风扇 \($0.index + 1)\t\($0.currentRPM) RPM") }
    print("PASS\t系统散热\t\(snapshot.thermalState.displayName)")
    exit(snapshot.hasSensorValues && !snapshot.fans.isEmpty && snapshot.memoryUsedBytes != nil && snapshot.storageUsedBytes != nil && snapshot.diskReadBytes != nil && snapshot.diskWrittenBytes != nil && snapshot.batteryCycleCount != nil ? 0 : 17)
}

// MARK: - 正式应用启动

// All recognized diagnostics must have exited through their own branches.
// Never start real coordinators under a diagnostic identity.
guard !ApplicationIdentity.isDiagnosticLaunch else {
    fputs("诊断入口未分发，已终止\n", stderr)
    exit(64)
}
let application = NSApplication.shared
do {
    let currentPath = Bundle.main.bundleURL.resolvingSymlinksInPath().path
    if currentPath != ApplicationIdentity.installedBundlePath {
        application.setActivationPolicy(.regular)
        let alert = NSAlert()
        alert.messageText = "请从“应用程序”启动"
        alert.informativeText = "为避免 macOS 重复登记菜单栏图标，请从“应用程序”中的“" + ProductPresentation.displayName + "”启动。安装路径：" + ApplicationIdentity.installedBundlePath
        alert.addButton(withTitle: "退出")
        application.activate(ignoringOtherApps: true)
        alert.runAppModal()
        exit(0)
    }

    if let bundleIdentifier = Bundle.main.bundleIdentifier {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .contains(where: { $0.processIdentifier != currentPID }) {
            exit(0)
        }
    }
    if let reason = AppDataDirectory.migrationBlockReason {
        application.setActivationPolicy(.regular)
        let alert = NSAlert()
        alert.messageText = "公开版数据目录不安全"
        alert.informativeText = reason
        alert.addButton(withTitle: "退出")
        application.activate(ignoringOtherApps: true)
        alert.runAppModal()
        exit(0)
    }
}

private let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
