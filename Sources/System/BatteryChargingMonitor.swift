// MARK: - 功能模块：电池充放电功率
// 职责：通过电源管理信息读取真实充电功率、放电状态与预计时间。
// 主要入口：BatteryChargingPowerMonitor.read
// 数据与边界：只读系统电源状态；外接电源与正在充电分别判断，缺失读数保持未知。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation
import IOKit
import IOKit.ps

struct HostBatteryReading: Equatable {
    let percent: Int
    let isExternalConnected: Bool?
    let isCharging: Bool?
}

struct ChargingPowerSnapshot {
    let isExternalConnected: Bool?
    let isCharging: Bool?
    let batteryWatts: Double?
    /// Rated adapter capacity, never evidence of current consumption.
    let adapterWatts: Int?
    /// Measured external input; absent telemetry remains nil.
    let adapterInputWatts: Double?
    /// Signed battery flow: positive into the battery, negative discharge.
    let batteryNetWatts: Double?
    let systemWatts: Double?
    let systemPowerSource: SystemPowerReading.Source?
    let batteryPercent: Int?

    init(
        isExternalConnected: Bool?,
        isCharging: Bool?,
        batteryWatts: Double?,
        adapterWatts: Int?,
        systemWatts: Double?,
        batteryPercent: Int? = nil,
        adapterInputWatts: Double? = nil,
        batteryNetWatts: Double? = nil,
        systemPowerSource: SystemPowerReading.Source? = nil
    ) {
        self.isExternalConnected = isExternalConnected
        self.isCharging = isCharging
        self.batteryWatts = batteryWatts
        self.adapterWatts = adapterWatts
        self.adapterInputWatts = adapterInputWatts
        self.batteryNetWatts = batteryNetWatts
        self.systemWatts = systemWatts
        self.systemPowerSource = systemPowerSource
        self.batteryPercent = batteryPercent
    }

}

// 功能注释：整机负载与电源输入分别处理，遥测功率单位为mW。
// 优先采用SystemLoad；缺失时按“输入−电池充入功率”计算，电池放电为负值。
// 外接输入不能单独冒充整机负载；没有完整依据时保留未知，不使用CPU/GPU功耗补齐。
enum SystemPowerReading {
    enum Source: String, Equatable { case batterySystemLoad, derivedBatteryFlow, smcPSTR }
    struct Reading: Equatable { let watts: Double; let source: Source }

    static func milliwatts(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue / 1_000
        return value.isFinite && abs(value) < 500 ? value : nil
    }

    static func batteryFlow(telemetry: [String: Any]?, voltageMillivolts: Int64?,
                            currentMilliamps: Int64?) -> Double? {
        if let value = milliwatts(telemetry?["BatteryPower"]) { return value }
        guard let voltageMillivolts, voltageMillivolts > 0, let currentMilliamps else { return nil }
        let value = Double(voltageMillivolts) * Double(currentMilliamps) / 1_000_000
        return value.isFinite && abs(value) < 500 ? value : nil
    }

    static func adapterInput(telemetry: [String: Any]?, externalConnected: Bool?) -> Double? {
        guard let externalConnected else { return nil }
        if !externalConnected { return 0 }
        guard let value = milliwatts(telemetry?["SystemPowerIn"]), value >= 0 else { return nil }
        return value
    }

    static func directSMC(_ watts: Double?) -> Double? {
        // PSTR is an actual SMC whole-system sensor. Zero from an unsupported
        // desktop sensor is not a verified load; never use rated adapter power.
        guard let watts, watts.isFinite, watts > 0, watts < 500 else { return nil }
        return watts
    }

    /// PSTR is the responsive SMC whole-system sensor. During verified charging,
    /// prefer BMS direct load / measured flow estimate to exclude battery charge.
    static func preferred(smcWatts: Double?, battery: Reading?, isCharging: Bool?) -> Reading? {
        if isCharging == true, let battery { return battery }
        if let value = directSMC(smcWatts) { return Reading(watts: value, source: .smcPSTR) }
        return battery
    }

    static func resolve(telemetry: [String: Any]?, externalConnected: Bool?,
                        voltageMillivolts: Int64?, currentMilliamps: Int64?) -> Double? {
        measured(telemetry: telemetry, externalConnected: externalConnected,
                 voltageMillivolts: voltageMillivolts, currentMilliamps: currentMilliamps)?.watts
    }

    static func measured(telemetry: [String: Any]?, externalConnected: Bool?,
                        voltageMillivolts: Int64?, currentMilliamps: Int64?) -> Reading? {
        func validLoad(_ watts: Double) -> Double? {
            watts.isFinite && watts >= 0 && watts < 500 ? watts : nil
        }
        if let load = milliwatts(telemetry?["SystemLoad"]), let valid = validLoad(load) {
            return Reading(watts: valid, source: .batterySystemLoad)
        }
        let battery = batteryFlow(telemetry: telemetry, voltageMillivolts: voltageMillivolts,
                                  currentMilliamps: currentMilliamps)
        guard let externalConnected else { return nil }
        if externalConnected {
            guard let input = adapterInput(telemetry: telemetry, externalConnected: true), let battery else { return nil }
            return validLoad(input - battery).map { Reading(watts: $0, source: .derivedBatteryFlow) }
        }
        guard let battery, battery <= 0 else { return nil }
        return validLoad(-battery).map { Reading(watts: $0, source: .derivedBatteryFlow) }
    }
}

final class BatteryChargingPowerMonitor {
    private lazy var smc = ReadOnlySMC()
    private func fallbackSMCSystemWatts() -> SystemPowerReading.Reading? {
        SystemPowerReading.directSMC(smc.value(for: "PSTR")).map { .init(watts: $0, source: .smcPSTR) }
    }

    func readSystemWatts() -> Double? { readSystemReading()?.watts }

    func readSystemReading() -> SystemPowerReading.Reading? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return fallbackSMCSystemWatts() }
        defer { IOObjectRelease(service) }
        let charging = boolProperty("IsCharging", service: service)
        // Live visible-system polling normally only needs one SMC sensor and
        // one charging-state read. BMS fields are fetched when needed.
        if charging != true, let system = fallbackSMCSystemWatts() { return system }
        let external = boolProperty("ExternalConnected", service: service)
        let voltage = int64Property("Voltage", service: service)
            ?? int64Property("AppleRawBatteryVoltage", service: service)
        let current = int64Property("InstantAmperage", service: service)
            ?? int64Property("Amperage", service: service)
        let telemetry = property("PowerTelemetryData", service: service) as? [String: Any]
        let bms = SystemPowerReading.measured(telemetry: telemetry, externalConnected: external,
                                             voltageMillivolts: voltage, currentMilliamps: current)
        return bms ?? fallbackSMCSystemWatts()
    }

    func read() -> ChargingPowerSnapshot? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else {
            guard let system = fallbackSMCSystemWatts() else { return nil }
            return ChargingPowerSnapshot(isExternalConnected:nil,isCharging:nil,batteryWatts:nil,
                                         adapterWatts:nil,systemWatts:system.watts,systemPowerSource:system.source)
        }
        defer { IOObjectRelease(service) }

        let hostBattery = readInternalBatteryFromIOPS()
        let external = boolProperty("ExternalConnected", service: service) ?? hostBattery?.isExternalConnected
        let charging = boolProperty("IsCharging", service: service) ?? hostBattery?.isCharging
        let voltageMillivolts = int64Property("Voltage", service: service)
            ?? int64Property("AppleRawBatteryVoltage", service: service)
        let currentMilliamps = int64Property("InstantAmperage", service: service)
            ?? int64Property("Amperage", service: service)
        let telemetry = property("PowerTelemetryData", service: service) as? [String: Any]
        let batteryFlow = SystemPowerReading.batteryFlow(telemetry: telemetry,
            voltageMillivolts: voltageMillivolts, currentMilliamps: currentMilliamps)
        let watts: Double?
        if external == true, charging == true, let batteryFlow, (0..<300).contains(batteryFlow) {
            watts = batteryFlow
        } else {
            watts = nil
        }

        let batteryPercent = hostBattery?.percent ?? smartBatteryPercent(service: service)
        let bms = SystemPowerReading.measured(telemetry: telemetry, externalConnected: external,
            voltageMillivolts: voltageMillivolts, currentMilliamps: currentMilliamps)
        let smcWatts = charging == true && bms != nil ? nil : fallbackSMCSystemWatts()?.watts
        let system = SystemPowerReading.preferred(smcWatts: smcWatts, battery: bms, isCharging: charging)

        return ChargingPowerSnapshot(isExternalConnected: external,
                                     isCharging: charging,
                                     batteryWatts: watts,
                                     adapterWatts: adapterWattage(service: service),
                                     systemWatts: system?.watts,
                                     batteryPercent: batteryPercent,
                                     adapterInputWatts: SystemPowerReading.adapterInput(telemetry: telemetry, externalConnected: external),
                                     batteryNetWatts: batteryFlow,
                                     systemPowerSource: system?.source)
    }

    /// 独立只读采样：优先通过公开 IOKit IOPS 读取内置电池，不碰外置 UPS；无内置电池时返回 nil。
    func readHostBattery() -> HostBatteryReading? {
        if let iops = readInternalBatteryFromIOPS() {
            return iops
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let percent = smartBatteryPercent(service: service) else { return nil }
        return HostBatteryReading(
            percent: percent,
            isExternalConnected: boolProperty("ExternalConnected", service: service),
            isCharging: boolProperty("IsCharging", service: service)
        )
    }

    private func readInternalBatteryFromIOPS() -> HostBatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else {
                continue
            }
            if let present = (description[kIOPSIsPresentKey] as? NSNumber)?.boolValue, !present {
                continue
            }
            let current = (description[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue
            let maximum = (description[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue
            guard let percent = Self.safeBatteryPercent(current: current, maximum: maximum) else {
                continue
            }
            let powerSourceState = description[kIOPSPowerSourceStateKey] as? String
            let externalConnected: Bool?
            if powerSourceState == kIOPSACPowerValue {
                externalConnected = true
            } else if powerSourceState == kIOPSBatteryPowerValue {
                externalConnected = false
            } else {
                externalConnected = nil
            }
            let charging = (description[kIOPSIsChargingKey] as? NSNumber)?.boolValue
            return HostBatteryReading(
                percent: percent,
                isExternalConnected: externalConnected,
                isCharging: charging
            )
        }
        return nil
    }

    private func smartBatteryPercent(service: io_registry_entry_t) -> Int? {
        if let installed = boolProperty("BatteryInstalled", service: service), !installed {
            return nil
        }
        if let current = int64Property("CurrentCapacity", service: service),
           let maximum = int64Property("MaxCapacity", service: service),
           let percent = Self.safeBatteryPercent(current: Double(current), maximum: Double(maximum)) {
            return percent
        }
        if let current = int64Property("AppleRawCurrentCapacity", service: service),
           let maximum = int64Property("AppleRawMaxCapacity", service: service),
           let percent = Self.safeBatteryPercent(current: Double(current), maximum: Double(maximum)) {
            return percent
        }
        return nil
    }

    static func safeBatteryPercent(current: Double?, maximum: Double?) -> Int? {
        guard let current, let maximum, current.isFinite, maximum.isFinite, maximum > 0, current >= 0 else {
            return nil
        }
        let ratio = (current / maximum) * 100
        guard ratio.isFinite else { return nil }
        return Int(Swift.max(0, Swift.min(100, ratio.rounded())))
    }

    private func adapterWattage(service: io_registry_entry_t) -> Int? {
        for key in ["AdapterDetails", "AppleRawAdapterDetails"] {
            guard let dictionary = property(key, service: service) as? [String: Any] else { continue }
            for wattKey in ["Watts", "AdapterWattage", "MaxPower"] {
                if let value = dictionary[wattKey] as? NSNumber, value.intValue > 0 {
                    return value.intValue
                }
            }
        }
        return nil
    }

    private func boolProperty(_ key: String, service: io_registry_entry_t) -> Bool? {
        (property(key, service: service) as? NSNumber)?.boolValue
    }

    private func int64Property(_ key: String, service: io_registry_entry_t) -> Int64? {
        guard let number = property(key, service: service) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
              number.doubleValue >= Double(Int64.min), number.doubleValue < Double(Int64.max),
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        return number.int64Value
    }

    private func property(_ key: String, service: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
