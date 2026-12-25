// MARK: - 功能模块：系统状态趋势存储
// 职责：记录 60 分钟系统传感器历史（CPU/GPU 温度与占用、功耗、内存），向系统模块提供近期整机功耗回溯。
// 主要入口：StatusTrendStore.update / recentSystemPower；StatusFanDisplay.ratio
// 数据与边界：只记录真实采样，不跨缺失区间插值或连线；仅使用硬件实测风扇上限，缺失时不显示比例。
// 维护索引：../../docs/功能索引.md

import Foundation

/// 单次系统状态多通道采样点。各通道独立保存，不混用旧版最高温度汇总。
struct StatusTrendSample: Codable {
    let timestamp: TimeInterval
    let values: [String: Double]

    init(_ snapshot: TemperatureSnapshot) {
        timestamp = snapshot.sampledAt.timeIntervalSince1970
        var result: [String: Double] = [:]
        func add(_ key: String, _ value: Double?) {
            if let value, value.isFinite, value >= 0 { result[key] = value }
        }
        add("cpuTemperature", snapshot.cpuAverage)
        add("gpuTemperature", snapshot.gpuAverage)
        add("cpuUsage", snapshot.cpuUsage.map { $0 * 100 })
        add("gpuUsage", snapshot.gpuUsage.map { $0 * 100 })
        add("cpuPower", snapshot.power?.cpuWatts)
        add("gpuPower", snapshot.power?.gpuWatts)
        // CPU + GPU 功耗不等于整机功耗，缺失时保持未知，绝不回退相加。
        add("systemPower", snapshot.chargingPower?.systemWatts)
        if let charging = snapshot.chargingPower {
            if let isCharging = charging.isCharging { add("chargingPower", isCharging ? charging.batteryWatts : 0) }
            if let externalConnected = charging.isExternalConnected {
                add("adapterPower", externalConnected ? charging.adapterInputWatts : 0)
            }
        }
        if snapshot.memoryTotalBytes > 0 {
            add("memory", snapshot.memoryUsedBytes.map { Double($0) / Double(snapshot.memoryTotalBytes) * 100 })
        }
        values = result
    }

    init(timestamp: TimeInterval, values: [String: Double]) {
        self.timestamp = timestamp
        self.values = values.filter { $0.value.isFinite && $0.value >= 0 }
    }
}

/// 近 60 分钟传感器采样窗口与口径版本迁移规则。
struct StatusTrendHistory {
    private(set) var samples: [StatusTrendSample] = []

    static let cpuSamplingVersion = 2
    static let systemPowerSamplingVersion = 2
    static let sensorSamplingVersion = 1

    mutating func append(_ sample: StatusTrendSample) {
        guard sample.timestamp.isFinite else { return }
        if let last = samples.last, sample.timestamp < last.timestamp { return }
        if samples.last?.timestamp == sample.timestamp { samples.removeLast() }
        samples.append(sample)
        samples.removeAll { $0.timestamp < sample.timestamp - 3600 }
        if samples.count > 1800 { samples.removeFirst(samples.count - 1800) }
    }

    /// 历史迁移仅清除口径已修正的旧通道，保留其他温度、功耗与使用率记录。
    static func restored(_ samples: [StatusTrendSample], cpuVersion: Int,
                         systemPowerVersion: Int = StatusTrendHistory.systemPowerSamplingVersion,
                         sensorVersion: Int = StatusTrendHistory.sensorSamplingVersion) -> [StatusTrendSample] {
        let resetCPU = cpuVersion < cpuSamplingVersion
        let resetPower = systemPowerVersion < systemPowerSamplingVersion
        let resetSensor = sensorVersion < sensorSamplingVersion
        guard resetCPU || resetPower || resetSensor else { return samples }
        return samples.map { sample in
            StatusTrendSample(timestamp: sample.timestamp, values: sample.values.filter {
                !((resetCPU && $0.key == "cpuTemperature") || (resetPower && $0.key == "systemPower") || (resetSensor && ["cpuTemperature","gpuTemperature","cpuPower","gpuPower","systemPower","adapterPower"].contains($0.key)))
            })
        }
    }

    static func reading(_ samples: [StatusTrendSample], at time: TimeInterval) -> StatusTrendSample {
        if let exact = samples.first(where: { abs($0.timestamp - time) < 0.001 }) { return exact }
        guard let a = samples.last(where: { $0.timestamp < time }),
              let b = samples.first(where: { $0.timestamp > time }),
              b.timestamp - a.timestamp <= 120 else { return StatusTrendSample(timestamp: time, values: [:]) }
        let fraction = (time - a.timestamp) / (b.timestamp - a.timestamp)
        var values: [String: Double] = [:]
        for (key, start) in a.values {
            if let end = b.values[key] { values[key] = start + (end - start) * fraction }
        }
        return StatusTrendSample(timestamp: time, values: values)
    }

    static func connects(_ a: StatusTrendSample, _ b: StatusTrendSample, key: String) -> Bool {
        b.timestamp > a.timestamp && b.timestamp - a.timestamp <= 120 && a.values[key] != nil && b.values[key] != nil
    }
}

/// 风扇转速显示比例计算；仅用于展示，不参与告警判断。
enum StatusFanDisplay {
    static func ratio(_ fan: TemperatureSnapshot.FanReading?) -> Double? {
        guard let fan else { return nil }
        return SystemStatusResolver.fanRatio(currentRPM: fan.currentRPM, maximumRPM: fan.maximumRPM)
    }
}

/// 系统状态历史持久化与真实近期功耗回溯。
final class StatusTrendStore {
    private var history = StatusTrendHistory()
    private let defaults: UserDefaults
    private let historyKey = "x100.systemStatus.channelHistory.v1"
    private let cpuSamplingKey = "x100.systemStatus.cpuTemperatureSamplingVersion"
    private let powerSamplingKey = "x100.systemStatus.systemPowerSamplingVersion"
    private let sensorSamplingKey = "systemStatus.sensorSamplingVersion"
    private var restored = false
    private var lastSaved: TimeInterval = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func update(_ snapshot: TemperatureSnapshot?) {
        restoreIfNeeded()
        guard let snapshot else { return }
        let sample = StatusTrendSample(snapshot)
        history.append(sample)
        if sample.timestamp - lastSaved >= 15 {
            lastSaved = sample.timestamp
            if let data = try? JSONEncoder().encode(history.samples) {
                defaults.set(data, forKey: historyKey)
                defaults.set(StatusTrendHistory.cpuSamplingVersion, forKey: cpuSamplingKey)
                defaults.set(StatusTrendHistory.systemPowerSamplingVersion, forKey: powerSamplingKey)
                defaults.set(StatusTrendHistory.sensorSamplingVersion, forKey: sensorSamplingKey)
            }
        }
    }

    /// 返回最近 5 分钟内最近一次有效的整机功耗采样，用于瞬时读数不可用时的回退显示。
    func recentSystemPower(endingAt date: Date) -> (watts: Double, sampledAt: Date)? {
        restoreIfNeeded()
        let now = date.timeIntervalSince1970
        guard let sample = history.samples.last(where: {
            $0.timestamp <= now && now - $0.timestamp <= 300 && $0.values["systemPower"] != nil
        }), let watts = sample.values["systemPower"] else { return nil }
        return (watts, Date(timeIntervalSince1970: sample.timestamp))
    }

    private func restoreIfNeeded() {
        guard !restored else { return }
        restored = true
        guard let data = defaults.data(forKey: historyKey),
              let saved = try? JSONDecoder().decode([StatusTrendSample].self, from: data) else { return }
        let migrated = StatusTrendHistory.restored(
            saved,
            cpuVersion: defaults.integer(forKey: cpuSamplingKey),
            systemPowerVersion: defaults.integer(forKey: powerSamplingKey),
            sensorVersion: defaults.integer(forKey: sensorSamplingKey)
        )
        let now = Date().timeIntervalSince1970
        for item in migrated where item.timestamp >= now - 3600 && item.timestamp <= now {
            history.append(StatusTrendSample(timestamp: item.timestamp, values: item.values))
        }
    }
}
