// MARK: - 功能模块：系统健康等级
// 职责：统一温度、内存压力、风扇与显示器状态的正常/预警/危险/不可用等级。
// 主要入口：SystemStatusResolver.resolve / temperatureLevel / memoryLevel / fanLevel
// 数据与边界：进度条和通知共用可靠状态来源；内存压力仅展示，告警仅取有效读数。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation

enum SystemStatusLevel: Int, Codable, Comparable {
    case normal = 0
    case warning = 1
    case danger = 2
    case unavailable = 3
    case disconnected = 4

    static func < (lhs: SystemStatusLevel, rhs: SystemStatusLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct SystemStatusMetric<Value> {
    let value: Value?
    let level: SystemStatusLevel
    let displayText: String
}

enum SystemAlertSource {
    case temperature, memory, fan
}

struct SystemAlert {
    let source: SystemAlertSource
    let level: SystemStatusLevel
}

struct SystemStatus {
    let temperature: SystemStatusMetric<Double>
    let cpu: SystemStatusMetric<Double>
    let gpu: SystemStatusMetric<Double>
    let memory: SystemStatusMetric<Double>
    let fans: [SystemStatusMetric<Int>]
    let display: SystemStatusMetric<Int>

    var healthLevel: SystemStatusLevel {
        let monitored = [temperature.level, memory.level] + fans.map(\.level)
        if monitored.contains(.danger) { return .danger }
        if monitored.contains(.warning) { return .warning }
        if monitored.allSatisfy({ $0 == .unavailable || $0 == .disconnected }) { return .unavailable }
        return .normal
    }

    var healthTitle: String {
        switch healthLevel {
        case .normal: return "正常运行"
        case .warning: return "需要注意"
        case .danger: return "状态危险"
        case .unavailable: return "数据不可用"
        case .disconnected: return "设备未连接"
        }
    }

    var healthSummary: String {
        if let alert = primaryAlert {
            switch alert.source {
            case .temperature: return alert.level == .danger ? "温度过高" : "温度偏高"
            case .memory: return alert.level == .danger ? "内存占用过高" : "内存占用偏高"
            case .fan: return alert.level == .danger ? "风扇转速过高" : "风扇转速偏高"
            }
        }
        if healthLevel == .unavailable { return "系统状态暂不可读" }
        return "系统资源稳定"
    }

    var primaryAlert: SystemAlert? {
        SystemStatusResolver.primaryAlert(temperature: temperature.level,
                                          memory: memory.level, fans: fans.map(\.level))
    }
}

struct SystemDisplayMetricInput: Equatable {
    let name: String
    let displayIndex: Int?
    let percent: Int?
    let available: Bool
    let status: String

    static let loading = SystemDisplayMetricInput(
        name: "正在检测外接显示器",
        displayIndex: nil,
        percent: nil,
        available: false,
        status: "正在检测外接显示器"
    )
}

enum SystemStatusResolver {
    static func resolve(temperature snapshot: TemperatureSnapshot?,
                        display: SystemDisplayMetricInput = .loading) -> SystemStatus {
        SystemStatus(
            temperature: temperatureMetric(snapshot),
            cpu: cpuMetric(snapshot),
            gpu: gpuMetric(snapshot),
            memory: memoryMetric(snapshot),
            fans: fanMetrics(snapshot),
            display: displayMetric(display)
        )
    }

    static func temperatureLevel(_ value: Double?) -> SystemStatusLevel {
        guard let value, DieTemperatureReading.valid(value) != nil else { return .unavailable }
        return value >= 90 ? .danger : .normal
    }

    static func memoryLevel(_ ratio: Double?, pressureLevel _: Int = 0) -> SystemStatusLevel {
        guard let ratio, ratio.isFinite, (0...1).contains(ratio) else { return .unavailable }
        return ratio >= 0.90 ? .danger : .normal
    }

    static func primaryAlert(temperature: SystemStatusLevel, memory: SystemStatusLevel,
                             fans: [SystemStatusLevel]) -> SystemAlert? {
        // 先严重程度，同级再按温度、内存、风扇排序，避免警告遮住危险。
        for level in [SystemStatusLevel.danger, .warning] {
            if temperature == level { return SystemAlert(source: .temperature, level: level) }
            if memory == level { return SystemAlert(source: .memory, level: level) }
            if fans.contains(level) { return SystemAlert(source: .fan, level: level) }
        }
        return nil
    }

    static func fanRatio(currentRPM: Int?, maximumRPM: Int?) -> Double? {
        guard let currentRPM, let maximumRPM, (0...20_000).contains(currentRPM),
              (2...20_000).contains(maximumRPM), currentRPM <= maximumRPM else { return nil }
        return Double(currentRPM) / Double(maximumRPM)
    }

    static func fanLevel(currentRPM: Int?, maximumRPM: Int?) -> SystemStatusLevel {
        guard let currentRPM, (0...20_000).contains(currentRPM) else { return .unavailable }
        if currentRPM == 0 { return .normal }
        guard let ratio = fanRatio(currentRPM: currentRPM, maximumRPM: maximumRPM) else { return .unavailable }
        if ratio > 0.90 { return .danger }
        if ratio >= 0.80 { return .warning }
        return .normal
    }

    static func displayMetric(_ snapshot: SystemDisplayMetricInput) -> SystemStatusMetric<Int> {
        if snapshot.available {
            return SystemStatusMetric(value: snapshot.percent, level: .normal,
                                      displayText: snapshot.percent.map { "\($0)%" } ?? "亮度控制可用")
        }
        // 未接外屏的提示也会提到 DDC/CI，须先识别真实断开，不能误判为已连接但亮度不可读。
        if snapshot.displayIndex == nil && snapshot.name == "未检测到外接显示器" {
            return SystemStatusMetric(value: nil, level: .disconnected, displayText: "未连接")
        }
        if snapshot.name.contains("正在检测") {
            return SystemStatusMetric(value: nil, level: .unavailable, displayText: "正在检测")
        }
        if snapshot.displayIndex != nil || snapshot.status.contains("亮度") || snapshot.status.contains("DDC") {
            return SystemStatusMetric(value: nil, level: .unavailable, displayText: "亮度控制不可用")
        }
        return SystemStatusMetric(value: nil, level: .disconnected, displayText: "未连接")
    }

    private static func temperatureMetric(_ snapshot: TemperatureSnapshot?) -> SystemStatusMetric<Double> {
        let value = snapshot.flatMap { [DieTemperatureReading.valid($0.cpuHottest), DieTemperatureReading.valid($0.gpuHottest)].compactMap { $0 }.max() }
        return SystemStatusMetric(value: value, level: temperatureLevel(value),
                                  displayText: value.map { "\(Int($0.rounded()))°C" } ?? "不可用")
    }

    private static func cpuMetric(_ snapshot: TemperatureSnapshot?) -> SystemStatusMetric<Double> {
        guard let value = snapshot?.cpuUsage else {
            return SystemStatusMetric(value: nil, level: .unavailable, displayText: "不可用")
        }
        return SystemStatusMetric(value: value, level: .normal,
                                  displayText: "\(Int((value * 100).rounded()))%")
    }

    private static func gpuMetric(_ snapshot: TemperatureSnapshot?) -> SystemStatusMetric<Double> {
        guard let value = DieTemperatureReading.valid(snapshot?.gpuAverage) else {
            return SystemStatusMetric(value: nil, level: .unavailable, displayText: "不可用")
        }
        return SystemStatusMetric(value: value, level: temperatureLevel(value),
                                  displayText: "\(Int(value.rounded()))°C")
    }

    private static func memoryMetric(_ snapshot: TemperatureSnapshot?) -> SystemStatusMetric<Double> {
        guard let snapshot, snapshot.memoryTotalBytes > 0, let used = snapshot.memoryUsedBytes else {
            return SystemStatusMetric(value: nil, level: .unavailable, displayText: "不可用")
        }
        let ratio = Double(used) / Double(snapshot.memoryTotalBytes)
        return SystemStatusMetric(value: ratio, level: memoryLevel(ratio, pressureLevel: snapshot.memoryPressureLevel),
                                  displayText: "\(Int((ratio * 100).rounded()))%")
    }

    private static func fanMetrics(_ snapshot: TemperatureSnapshot?) -> [SystemStatusMetric<Int>] {
        guard let snapshot else {
            return [SystemStatusMetric(value: nil, level: .unavailable, displayText: "不可用")]
        }
        guard !snapshot.fans.isEmpty else {
            return [SystemStatusMetric(value: nil, level: .unavailable, displayText: "不可用")]
        }
        return snapshot.fans.sorted { $0.index < $1.index }.map { fan in
            let text = fan.currentRPM == 0 ? "停转" : "\(fan.currentRPM.formatted()) RPM"
            return SystemStatusMetric(value: fan.currentRPM,
                                      level: fanLevel(currentRPM: fan.currentRPM, maximumRPM: fan.maximumRPM),
                                      displayText: text)
        }
    }
}
