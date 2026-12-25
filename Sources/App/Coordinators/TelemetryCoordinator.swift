import Foundation

/// 负责系统传感器（温度/风扇/CPU/GPU/内存/存储）、整机功耗、主电池与网络速率采样。
final class TelemetryCoordinator {
    let temperatureMonitor = MacTemperatureMonitor()
    let statusTrendStore = StatusTrendStore()
    private let powerMonitor = BatteryChargingPowerMonitor()

    private let temperatureQueue = DispatchQueue(label: "com.codex.x100.temperature", qos: .utility)
    private let powerQueue = DispatchQueue(label: "app.telemetry.system-power", qos: .utility)
    private let runtimeLog: RuntimeLogStore

    var isSystemSuspended: () -> Bool = { false }
    var isDockVisible: () -> Bool = { false }
    var onScheduleReconsider: () -> Void = {}
    var onFlushDock: () -> Void = {}

    private(set) var latestTemperature: TemperatureSnapshot?
    private var isTemperatureReading = false

    private var networkRate = HostNetworkRate()
    private var networkSampledAt: TimeInterval = 0
    private var cachedNetwork: [String: String] = [:]

    private var powerRequestedAt: TimeInterval?
    private var powerReading: (reading: SystemPowerReading.Reading?, sampledAt: TimeInterval)?
    private var lastValidPower: (watts: Double, sampledAt: Date)?
    private var powerInFlight = false

    private var hostBatteryRequestedAt: TimeInterval?
    private var hostBatteryReading: (reading: HostBatteryReading?, sampledAt: TimeInterval)?
    private var hostBatteryInFlight = false
    private var hostBatterySampleDate: Date?

    init(runtimeLog: RuntimeLogStore) {
        self.runtimeLog = runtimeLog
    }

    var hasSystemAlert: Bool {
        SystemStatusResolver.resolve(temperature: latestTemperature).primaryAlert != nil
    }

    func refreshTemperature() {
        guard !isSystemSuspended(), !isTemperatureReading else { return }
        isTemperatureReading = true
        temperatureQueue.async { [weak self] in
            guard let self else { return }
            let snapshot = autoreleasepool { self.temperatureMonitor.read() }
            DispatchQueue.main.async {
                self.isTemperatureReading = false
                self.latestTemperature = snapshot
                self.onScheduleReconsider()
                guard !self.isSystemSuspended() else { return }
                self.statusTrendStore.update(snapshot)
                if snapshot.hasSensorValues {
                    let fanText = snapshot.fans.map { "风扇\($0.index + 1) \($0.currentRPM)RPM" }.joined(separator: " · ")
                    self.runtimeLog.appendChanged(key: "temperature", "温度监控：\(snapshot.summary)\(fanText.isEmpty ? "" : " · \(fanText)")")
                } else {
                    self.runtimeLog.appendChanged(key: "temperature", "温度传感器暂不可读 · 系统热状态：\(snapshot.thermalState.displayName)")
                }
            }
        }
    }

    func networkStatus() -> [String: String] {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - networkSampledAt >= 2 else { return cachedNetwork }
        networkSampledAt = now
        guard let link = HostNetworkLink.primary() else {
            networkRate.reset()
            cachedNetwork = ["connection": "未连接"]
            return cachedNetwork
        }
        var reading = ["connection": link.kind, "interface": link.interface]
        if let counters = HostNetworkCounters.read(interface: link.interface) {
            if let rate = networkRate.sample(interface: link.interface, time: now, counters: counters) {
                reading["down"] = HostNetworkRate.format(rate.down)
                reading["up"] = HostNetworkRate.format(rate.up)
            }
        } else {
            networkRate.reset()
        }
        cachedNetwork = reading
        return reading
    }

    private func liveSystemWatts() -> SystemPowerReading.Reading? {
        guard !isSystemSuspended() else {
            powerReading = nil
            lastValidPower = nil
            powerRequestedAt = nil
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !powerInFlight, powerRequestedAt.map({ now - $0 >= 0.98 }) ?? true {
            powerInFlight = true
            powerRequestedAt = now
            powerQueue.async { [weak self] in
                guard let self else { return }
                let reading = self.powerMonitor.readSystemReading()
                let sampledAt = ProcessInfo.processInfo.systemUptime
                let sampleDate = Date()
                DispatchQueue.main.async {
                    self.powerInFlight = false
                    guard !self.isSystemSuspended(), self.isDockVisible() else { return }
                    let previous = self.powerReading?.reading
                    let expired = self.powerReading.map { sampledAt - $0.sampledAt > 2.5 } ?? false
                    if let reading { self.lastValidPower = (reading.watts, sampleDate) }
                    self.powerReading = (reading, sampledAt)
                    if previous != reading || (expired && reading != nil) { self.onFlushDock() }
                }
            }
        }
        guard let reading = powerReading, now - reading.sampledAt <= 2.5 else { return nil }
        return reading.reading
    }

    private func fallbackHostBattery() -> HostBatteryReading? {
        guard !isSystemSuspended() else {
            hostBatteryReading = nil
            hostBatterySampleDate = nil
            hostBatteryRequestedAt = nil
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !hostBatteryInFlight, hostBatteryRequestedAt.map({ now - $0 >= 5.0 }) ?? true {
            hostBatteryInFlight = true
            hostBatteryRequestedAt = now
            powerQueue.async { [weak self] in
                guard let self else { return }
                let reading = self.powerMonitor.readHostBattery()
                let sampledAt = ProcessInfo.processInfo.systemUptime
                let sampleDate = Date()
                DispatchQueue.main.async {
                    self.hostBatteryInFlight = false
                    guard !self.isSystemSuspended(), self.isDockVisible() else { return }
                    let previous = self.hostBatteryReading?.reading
                    let expired = self.hostBatteryReading.map { sampledAt - $0.sampledAt > 30 } ?? false
                    self.hostBatteryReading = (reading, sampledAt)
                    self.hostBatterySampleDate = sampleDate
                    if previous != reading || (expired && reading != nil) { self.onFlushDock() }
                }
            }
        }
        guard let cached = hostBatteryReading, now - cached.sampledAt <= 30 else { return nil }
        return cached.reading
    }

    func systemStatusDictionary() -> [String: Any] {
        let snapshot = latestTemperature
        let now = Date()
        let suspended = isSystemSuspended()
        let systemFresh = !suspended && (snapshot.map { (0...60).contains(now.timeIntervalSince($0.sampledAt)) } ?? false)
        let thermalDate = snapshot?.thermalSampledAt ?? snapshot?.sampledAt
        let thermalFresh = !suspended && (thermalDate.map { (0...60).contains(now.timeIntervalSince($0)) } ?? false)
        let status = SystemStatusResolver.resolve(temperature: snapshot)
        var result: [String: Any] = [
            "title": status.healthTitle,
            "summary": status.healthSummary,
            "level": status.healthLevel.rawValue,
            "systemSampledAt": snapshot?.sampledAt.timeIntervalSince1970 as Any? ?? NSNull(),
            "systemStale": !systemFresh,
            "thermalSampledAt": thermalDate?.timeIntervalSince1970 as Any? ?? NSNull(),
            "thermalStale": !thermalFresh
        ]
        let batteryPercent: Int?
        let externalPowerConnected: Bool?
        let charging: Bool?
        let batteryDate: Date?
        if systemFresh, let chargingPower = snapshot?.chargingPower,
           chargingPower.batteryPercent != nil || chargingPower.isExternalConnected != nil || chargingPower.isCharging != nil {
            batteryDate = snapshot?.sampledAt
            batteryPercent = chargingPower.batteryPercent
            externalPowerConnected = chargingPower.isExternalConnected
            charging = chargingPower.isCharging
        } else if let hostBattery = fallbackHostBattery() {
            batteryDate = hostBatterySampleDate
            batteryPercent = hostBattery.percent
            externalPowerConnected = hostBattery.isExternalConnected
            charging = hostBattery.isCharging
        } else {
            batteryDate = nil
            batteryPercent = nil
            externalPowerConnected = nil
            charging = nil
        }
        result["batterySampledAt"] = batteryDate?.timeIntervalSince1970 as Any? ?? NSNull()
        result["batteryStale"] = suspended || !(batteryDate.map { (0...60).contains(now.timeIntervalSince($0)) } ?? false)
        result["batteryPercent"] = batteryPercent as Any? ?? NSNull()
        result["externalPowerConnected"] = externalPowerConnected as Any? ?? NSNull()
        result["charging"] = charging as Any? ?? NSNull()
        let live = liveSystemWatts()
        let watts = live?.watts
        result["systemPowerSource"] = live.map { $0.source.rawValue } as Any? ?? NSNull()
        var values = snapshot.map { StatusTrendSample($0).values } ?? [:]
        result["peakTemperature"] = status.temperature.value as Any? ?? NSNull()
        values["systemPower"] = watts
        if watts == nil, !isSystemSuspended(),
           let previous = [lastValidPower, statusTrendStore.recentSystemPower(endingAt: now)]
            .compactMap({ $0 }).filter({ (0...15).contains(now.timeIntervalSince($0.sampledAt)) })
            .max(by: { $0.sampledAt < $1.sampledAt }) {
            result["previousSystemPower"] = [
                "watts": previous.watts,
                "time": previous.sampledAt.formatted(date: .omitted, time: .standard)
            ] as [String: Any]
        }
        if snapshot != nil || watts != nil || result["previousSystemPower"] != nil { result["values"] = values }
        guard let snapshot else { return result }
        result["fansComplete"] = snapshot.fansComplete
        result["fans"] = snapshot.fans.sorted { $0.index < $1.index }.map { fan -> [String: Any] in
            let percent = StatusFanDisplay.ratio(fan).map { Int(($0 * 100).rounded()) }
            let level = SystemStatusResolver.fanLevel(currentRPM: fan.currentRPM, maximumRPM: fan.maximumRPM)
            return [
                "index": fan.index,
                "rpm": fan.currentRPM,
                "maximumRPM": fan.maximumRPM as Any? ?? NSNull(),
                "percent": percent as Any? ?? NSNull(),
                "level": level.rawValue
            ]
        }
        result["storage"] = [
            "used": snapshot.storageUsedBytes as Any? ?? NSNull(),
            "total": snapshot.storageTotalBytes as Any? ?? NSNull(),
            "read": snapshot.diskReadBytes as Any? ?? NSNull(),
            "written": snapshot.diskWrittenBytes as Any? ?? NSNull()
        ]
        result["batteryCycles"] = snapshot.batteryCycleCount as Any? ?? NSNull()
        result["memoryPressure"] = snapshot.memoryPressureName
        return result
    }
}
