// MARK: - 功能模块：系统传感器采样
// 职责：汇集温度、CPU/GPU 利用率、内存压力与风扇传感器读数。
// 主要入口：MacTemperatureMonitor.read；TemperatureSnapshot
// 数据与边界：SMC 与系统计数只读；不可读明确保留未知，不通过读取函数调速或更改系统设置。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation
import Darwin
import IOKit

// Read-only Apple SMC temperature access. The call layout and sensor mapping are
// derived from the MIT-licensed Stats project (https://github.com/exelban/stats).
// This file deliberately exposes no SMC write or fan-control operation.

struct TemperatureSnapshot {
    struct FanReading {
        let index: Int
        let currentRPM: Int
        let minimumRPM: Int?
        let maximumRPM: Int?
    }

    let cpuAverage: Double?
    let cpuHottest: Double?
    let cpuUsage: Double?
    let gpuAverage: Double?
    let gpuHottest: Double?
    let memoryUsedBytes: UInt64?
    let memoryTotalBytes: UInt64
    let memoryPressureLevel: Int
    let storageUsedBytes: UInt64?
    let storageTotalBytes: UInt64?
    let diskReadBytes: UInt64?
    let diskWrittenBytes: UInt64?
    let batteryCycleCount: Int?
    let power: PowerSnapshot?
    let chargingPower: ChargingPowerSnapshot?
    let swapUsedBytes: UInt64?
    let swapActivityBytes: UInt64?
    let fans: [FanReading]
    let hardwareName: String
    let thermalState: ProcessInfo.ThermalState
    let sampledAt: Date
    var gpuUsage: Double? = nil
    var thermalSampledAt: Date? = nil
    var fansComplete: Bool = true

    var hasSensorValues: Bool { cpuAverage != nil || gpuAverage != nil }

    var memoryPressureName: String {
        switch memoryPressureLevel {
        case 4: return "很高"
        case 2: return "升高"
        case 1: return "正常"
        default: return "未知"
        }
    }

    var summary: String {
        if let cpuUsage, memoryTotalBytes > 0, let memoryUsedBytes {
            let memoryUsage = Double(memoryUsedBytes) / Double(memoryTotalBytes)
            return "CPU \(Int((cpuUsage * 100).rounded()))% · 内存 \(Int((memoryUsage * 100).rounded()))%"
        }
        if let cpuAverage {
            return "CPU \(Int(cpuAverage.rounded()))°C · \(thermalState.displayName)"
        }
        return "温度不可读 · \(thermalState.displayName)"
    }
}

extension ProcessInfo.ThermalState {
    var displayName: String {
        switch self {
        case .nominal: return "正常"
        case .fair: return "偏热"
        case .serious: return "温度较高"
        case .critical: return "温度过高"
        @unknown default: return "未知"
        }
    }
}

// 功能注释：CPU 多探头有效性校验，不平滑或沿用过期温度。
// 实机复现：至少四个性能核探头一起返回精确40°C，而两个能效核探头仍高于52°C。
// 仅排除这个被独立探头佐证的固定值簇；正常40°C、单探头40°C及真实高温均保留。
enum CPUThermalReadings {
    static func validated(_ readings: [String: Double]) -> [String: Double] {
        let valid = readings.filter { $0.value.isFinite && (10...120).contains($0.value) }
        let performance = valid.filter { $0.key.hasPrefix("Tp") }
        let efficiency = valid.filter { $0.key.hasPrefix("Te") }
        let fixedInactiveCluster = performance.count >= 4 && performance.values.allSatisfy { $0 == 40 }
            && efficiency.count >= 2 && efficiency.values.allSatisfy { $0 >= 52 }
        return fixedInactiveCluster ? valid.filter { !$0.key.hasPrefix("Tp") } : valid
    }
}

/// Firmware aggregates are preferred to averaging an arbitrary subset of
/// thermal zones. An idle/gated probe reports sentinel values, not a die at 0°C.
enum DieTemperatureReading {
    static func valid(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (10...120).contains(value) else { return nil }
        return value
    }

    static func resolve(average: Double?, hottest: Double?, fallback: [Double])
        -> (average: Double?, hottest: Double?) {
        let validFallback = fallback.compactMap { valid($0) }
        let measuredAverage = valid(average)
        let measuredMax = valid(hottest)
        let avg = measuredAverage ?? (validFallback.isEmpty ? nil : validFallback.reduce(0, +) / Double(validFallback.count))
        // A legitimate hotspot must not be hidden by an unavailable max key.
        let maxValue = measuredMax ?? validFallback.max()
        return (avg, maxValue)
    }
}

final class MacTemperatureMonitor {
    private let thermalSensorRefreshInterval: TimeInterval = 3
    // M4 / M4 Pro / M4 Max CPU sensors. Missing keys are simply ignored.
    private let fallbackCPUKeys = [
        "Te05", "Te0S", "Te09", "Te0H",
        "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e",
    ]
    // M4 Pro/Max-specific GPU keys plus shared M4 GPU keys.
    private let fallbackGPUKeys = [
        "Tg1U", "Tg1k", "Tg0G", "Tg0H",
        "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k",
    ]

    private let smc = ReadOnlySMC()
    private let usage: SystemUsageReader
    private let powerMonitor = AppleSiliconPowerMonitor()
    private let chargingPowerMonitor = BatteryChargingPowerMonitor()
    private lazy var hardwareName = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
    private var cachedBatteryCycleCount: Int?
    private var lastBatteryCycleReadAt: Date?
    private var cachedCPU: (average: Double?, hottest: Double?) = (nil, nil)
    private var cachedGPU: (average: Double?, hottest: Double?) = (nil, nil)
    private lazy var gpuKeys: [String] = {
        let names = smc.keyNames().filter { $0.hasPrefix("Tg") && $0.utf8.count == 4 }
        return names.isEmpty ? fallbackGPUKeys : names
    }()
    private lazy var cpuKeys: [String] = {
        let names = smc.keyNames().filter { ($0.hasPrefix("Tp") || $0.hasPrefix("Te")) && $0.utf8.count == 4 }
        return names.isEmpty ? fallbackCPUKeys : names
    }()
    private var cachedFans: [TemperatureSnapshot.FanReading] = []
    private var cachedFansComplete = false
    private var lastThermalSensorReadAt: Date?

    /// Diagnostics supply nil: sample real counters without reading or writing production preferences.
    init(diskCounterDefaults: UserDefaults? = .standard) {
        usage = SystemUsageReader(diskCounterDefaults: diskCounterDefaults)
    }

    func read() -> TemperatureSnapshot {
        let now = Date()
        if lastThermalSensorReadAt.map({ !(0..<thermalSensorRefreshInterval).contains(now.timeIntervalSince($0)) }) ?? true {
            let cpuAverage = DieTemperatureReading.valid(smc.value(for: "TCMb"))
            let cpuMax = DieTemperatureReading.valid(smc.value(for: "TCMz"))
            // The aggregate keys provide actual die average/max on verified hardware.
            // Only query the fallback thermal zones when either aggregate is absent.
            var fallbackCPU: [Double] = []
            if cpuAverage == nil || cpuMax == nil {
                let raw = Dictionary(uniqueKeysWithValues: cpuKeys.compactMap { key in smc.value(for: key).map { (key, $0) } })
                fallbackCPU = Array(CPUThermalReadings.validated(raw).values)
            }
            cachedCPU = DieTemperatureReading.resolve(average: cpuAverage, hottest: cpuMax, fallback: fallbackCPU)
            // Per-chip GPU keys are discovered once; don't mix CPU or unrelated sensors.
            // No verified GPU firmware aggregate was present on the target M4 Pro.
            cachedGPU = DieTemperatureReading.resolve(average: nil, hottest: nil, fallback: validReadings(gpuKeys))
            (cachedFans, cachedFansComplete) = readFans()
            lastThermalSensorReadAt = now
        }
        let systemUsage = usage.read()
        let chargingPower = chargingPowerMonitor.read()
        let gpuUsage = readGPUUsage()
        let power = powerMonitor.read()?.validatingActivity(cpu: systemUsage.cpu, gpu: gpuUsage)
        return TemperatureSnapshot(
            cpuAverage: cachedCPU.average,
            cpuHottest: cachedCPU.hottest,
            cpuUsage: systemUsage.cpu,
            gpuAverage: cachedGPU.average,
            gpuHottest: cachedGPU.hottest,
            memoryUsedBytes: systemUsage.memoryUsed,
            memoryTotalBytes: systemUsage.memoryTotal,
            memoryPressureLevel: systemUsage.memoryPressureLevel,
            storageUsedBytes: systemUsage.storageUsed,
            storageTotalBytes: systemUsage.storageTotal,
            diskReadBytes: systemUsage.diskRead,
            diskWrittenBytes: systemUsage.diskWritten,
            batteryCycleCount: batteryCycleCount(),
            power: power,
            chargingPower: chargingPower,
            swapUsedBytes: systemUsage.swapUsed,
            swapActivityBytes: systemUsage.swapActivity,
            fans: cachedFans,
            hardwareName: hardwareName,
            thermalState: ProcessInfo.processInfo.thermalState,
            sampledAt: now,
            gpuUsage: gpuUsage,
            thermalSampledAt: lastThermalSensorReadAt,
            fansComplete: cachedFansComplete
        )
    }

    // Driver-reported device utilization; no inference from temperature or power.
    private func readGPUUsage() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var readings: [Double] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                  let number = stats["Device Utilization %"] as? NSNumber else { continue }
            let percent = number.doubleValue
            if percent.isFinite && (0...100).contains(percent) { readings.append(percent / 100) }
        }
        // The system reader currently targets one integrated Apple GPU; multiple devices are ambiguous.
        return readings.count == 1 ? readings[0] : nil
    }

    private func validReadings(_ keys: [String]) -> [Double] {
        keys.compactMap { key in
            DieTemperatureReading.valid(smc.value(for: key))
        }
    }

    private func readFans() -> ([TemperatureSnapshot.FanReading], Bool) {
        // The existing SMC API only reads keys. FxMx is the hardware maximum;
        // absent / invalid maxima never become an estimated 7,500 RPM.
        let reportedCount = retrySMCValue("FNum").flatMap { value -> Int? in
            guard value.isFinite, (0...8).contains(value), value.rounded() == value else { return nil }
            return Int(value)
        }
        // Enumerate actual indices if FNum is temporarily unavailable; do not
        // assume two fans or treat sparse indices as a contiguous count.
        let knownIndexes = smc.keyNames().compactMap { key -> Int? in
            guard key.count == 4, key.hasPrefix("F"), key.hasSuffix("Ac"),
                  let index = Int(key.dropFirst().dropLast(2)), (0..<8).contains(index) else { return nil }
            return index
        }
        let indexes = reportedCount.map { Array(0..<$0) }
            ?? Array(Set(knownIndexes + cachedFans.map(\.index))).sorted()
        let fresh = indexes.compactMap { index -> TemperatureSnapshot.FanReading? in
            guard let rawCurrent = retrySMCValue("F\(index)Ac"),
                  rawCurrent.isFinite, (0...20_000).contains(rawCurrent) else { return nil }
            let current = Int(rawCurrent.rounded())
            let maximum = smc.value(for: "F\(index)Mx").flatMap { raw -> Int? in
                guard raw.isFinite, (2...20_000).contains(raw) else { return nil }
                let rounded = Int(raw.rounded())
                return rounded >= current ? rounded : nil
            }
            return TemperatureSnapshot.FanReading(index: index, currentRPM: current,
                                                  minimumRPM: nil, maximumRPM: maximum)
        }
        return (fresh, fresh.count == indexes.count)
    }

    private func retrySMCValue(_ key: String) -> Double? {
        for attempt in 0..<3 {
            if let value = smc.value(for: key) { return value }
            if attempt < 2 { usleep(4_000) }
        }
        return nil
    }

    private func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private func batteryCycleCount() -> Int? {
        if let lastBatteryCycleReadAt, Date().timeIntervalSince(lastBatteryCycleReadAt) < (cachedBatteryCycleCount == nil ? 60 : 3600) {
            return cachedBatteryCycleCount
        }
        lastBatteryCycleReadAt = Date()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else {
            cachedBatteryCycleCount = nil
            return nil
        }
        defer { IOObjectRelease(service) }
        guard let property = IORegistryEntryCreateCFProperty(service, "CycleCount" as CFString,
                                                              kCFAllocatorDefault, 0) else {
            cachedBatteryCycleCount = nil
            return nil
        }
        let value = property.takeRetainedValue()
        cachedBatteryCycleCount = (value as? NSNumber)?.intValue
        return cachedBatteryCycleCount
    }
}

/// Stored disk counters retain the pre-existing persistent keys. A nil store
/// is an explicit read-only diagnostic policy, not a new preference domain.
enum SystemDiskCounterAccumulator {
    static func update(read: UInt64?, written: UInt64?, defaults: UserDefaults?) -> (read: UInt64?, written: UInt64?) {
        guard let read, let written else { return (nil, nil) }
        guard let defaults else { return (read, written) }
        let readTotalKey = "systemStatus.diskReadTotal"
        let writtenTotalKey = "systemStatus.diskWrittenTotal"
        let lastReadKey = "systemStatus.diskLastRawRead"
        let lastWrittenKey = "systemStatus.diskLastRawWritten"
        func stored(_ key: String) -> UInt64? {
            guard let number = defaults.object(forKey: key) as? NSNumber else { return nil }
            return UInt64(exactly: number.doubleValue)
        }
        func next(current: UInt64, prior: UInt64?, total: UInt64?) -> UInt64 {
            guard let prior, let total else { return current }
            let delta = current >= prior ? current - prior : current
            let (sum, overflow) = total.addingReportingOverflow(delta)
            // Reject corrupted persisted input, rather than overflow/trap.
            return overflow || UInt64(exactly: Double(sum)) == nil ? current : sum
        }
        let accumulatedRead = next(current: read, prior: stored(lastReadKey), total: stored(readTotalKey))
        let accumulatedWritten = next(current: written, prior: stored(lastWrittenKey), total: stored(writtenTotalKey))
        defaults.set(Double(accumulatedRead), forKey: readTotalKey)
        defaults.set(Double(accumulatedWritten), forKey: writtenTotalKey)
        defaults.set(Double(read), forKey: lastReadKey)
        defaults.set(Double(written), forKey: lastWrittenKey)
        return (accumulatedRead, accumulatedWritten)
    }
}

private final class SystemUsageReader {
    private let diskCounterDefaults: UserDefaults?
    init(diskCounterDefaults: UserDefaults?) { self.diskCounterDefaults = diskCounterDefaults }
    private var previousCPU: host_cpu_load_info?
    private var previousPageouts: UInt64?
    private var cachedStorage: (used: UInt64?, total: UInt64?)?
    private var lastStorageReadAt: Date?
    private var cachedDiskIO: (read: UInt64?, written: UInt64?)?
    private var lastDiskIOReadAt: Date?

    func read() -> (cpu: Double?, memoryUsed: UInt64?, memoryTotal: UInt64,
                    memoryPressureLevel: Int,
                    storageUsed: UInt64?, storageTotal: UInt64?,
                    diskRead: UInt64?, diskWritten: UInt64?,
                    swapUsed: UInt64?, swapActivity: UInt64?) {
        let storage = storageUsage()
        let diskIO = diskIOUsage()
        let memory = readMemory()
        return (readCPU(), memory.used, ProcessInfo.processInfo.physicalMemory, readMemoryPressureLevel(),
                storage.used, storage.total, diskIO.read, diskIO.written,
                readSwapUsed(), memory.pageoutActivity)
    }

    private func storageUsage() -> (used: UInt64?, total: UInt64?) {
        if let lastStorageReadAt, let cachedStorage,
           Date().timeIntervalSince(lastStorageReadAt) < (cachedStorage.used == nil || cachedStorage.total == nil ? 60 : 3600) {
            return cachedStorage
        }
        let storage = readStorage()
        cachedStorage = storage
        lastStorageReadAt = Date()
        return storage
    }

    private func diskIOUsage() -> (read: UInt64?, written: UInt64?) {
        if let lastDiskIOReadAt, let cachedDiskIO,
           Date().timeIntervalSince(lastDiskIOReadAt) < (cachedDiskIO.read == nil || cachedDiskIO.written == nil ? 60 : 86_400) {
            return cachedDiskIO
        }
        let raw = readDiskIO()
        let value = SystemDiskCounterAccumulator.update(read: raw.read, written: raw.written, defaults: diskCounterDefaults)
        cachedDiskIO = value
        lastDiskIOReadAt = Date()
        return value
    }

    private func readCPU() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        defer { previousCPU = info }
        guard let previousCPU else { return nil }

        let user = Double(info.cpu_ticks.0 &- previousCPU.cpu_ticks.0)
        let system = Double(info.cpu_ticks.1 &- previousCPU.cpu_ticks.1)
        let idle = Double(info.cpu_ticks.2 &- previousCPU.cpu_ticks.2)
        let nice = Double(info.cpu_ticks.3 &- previousCPU.cpu_ticks.3)
        let total = user + system + idle + nice
        guard total > 0 else { return nil }
        return max(0, min(1, (user + system + nice) / total))
    }

    private func readMemory() -> (used: UInt64?, pageoutActivity: UInt64?) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (nil, nil) }

        let page = UInt64(vm_page_size)
        let active = UInt64(stats.active_count) * page
        let inactive = UInt64(stats.inactive_count) * page
        let speculative = UInt64(stats.speculative_count) * page
        let wired = UInt64(stats.wire_count) * page
        let compressed = UInt64(stats.compressor_page_count) * page
        let purgeable = UInt64(stats.purgeable_count) * page
        let external = UInt64(stats.external_page_count) * page
        let gross = active &+ inactive &+ speculative &+ wired &+ compressed
        let reclaimable = purgeable &+ external
        let used = gross > reclaimable ? gross - reclaimable : 0
        let currentPageouts = UInt64(stats.pageouts)
        let pageoutActivity: UInt64?
        if let previousPageouts, currentPageouts >= previousPageouts {
            pageoutActivity = (currentPageouts - previousPageouts) * page
        } else {
            pageoutActivity = nil
        }
        previousPageouts = currentPageouts
        return (used, pageoutActivity)
    }

    private func readSwapUsed() -> UInt64? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return UInt64(usage.xsu_used)
    }

    private func readMemoryPressureLevel() -> Int {
        var level:Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size, [1,2,4].contains(level) else { return 0 }
        return Int(level)
    }

    private func readStorage() -> (used: UInt64?, total: UInt64?) {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
              let total = (attributes[.systemSize] as? NSNumber)?.uint64Value,
              let free = (attributes[.systemFreeSize] as? NSNumber)?.uint64Value,
              total > 0 else { return (nil, nil) }
        return (total > free ? total - free : 0, total)
    }

    private func readDiskIO() -> (read: UInt64?, written: UInt64?) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == KERN_SUCCESS else {
            return (nil, nil)
        }
        defer { IOObjectRelease(iterator) }

        var totalRead: UInt64 = 0
        var totalWritten: UInt64 = 0
        var foundRead = false, foundWrite = false, overflowRead = false, overflowWrite = false
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let property = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString,
                                                                  kCFAllocatorDefault, 0) else { continue }
            let statistics = property.takeRetainedValue() as? [String: Any]
            guard let statistics else { continue }
            if let value = (statistics["Bytes (Read)"] as? NSNumber)?.uint64Value {
                let next = totalRead.addingReportingOverflow(value)
                totalRead = next.partialValue; overflowRead = overflowRead || next.overflow; foundRead = true
            }
            if let value = (statistics["Bytes (Write)"] as? NSNumber)?.uint64Value {
                let next = totalWritten.addingReportingOverflow(value)
                totalWritten = next.partialValue; overflowWrite = overflowWrite || next.overflow; foundWrite = true
            }
        }
        return (foundRead && !overflowRead ? totalRead : nil, foundWrite && !overflowWrite ? totalWritten : nil)
    }
}

private enum SMCDataType: String {
    case ui8 = "ui8 "
    case ui16 = "ui16"
    case ui32 = "ui32"
    case sp1e = "sp1e"
    case sp3c = "sp3c"
    case sp4b = "sp4b"
    case sp5a = "sp5a"
    case spa5 = "spa5"
    case sp69 = "sp69"
    case sp78 = "sp78"
    case sp87 = "sp87"
    case sp96 = "sp96"
    case spb4 = "spb4"
    case spf0 = "spf0"
    case flt = "flt "
    case fpe2 = "fpe2"
}

private enum SMCCommand: UInt8 {
    case kernelIndex = 2
    case readBytes = 5
    case readKeyByIndex = 8
    case readKeyInfo = 9
}

private struct SMCKeyData {
    typealias Bytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                       UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                       UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                       UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

    struct Version {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    struct LimitData {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    struct KeyInfo {
        var dataSize: IOByteCount32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    var key: UInt32 = 0
    var version = Version()
    var limitData = LimitData()
    var keyInfo = KeyInfo()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: Bytes = (0, 0, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0)
}

private struct SMCValue {
    let key: String
    var dataSize: UInt32 = 0
    var dataType = ""
    var bytes = [UInt8](repeating: 0, count: 32)
}

final class ReadOnlySMC {
    private var connection: io_connect_t = 0
    private var knownKeys: [String]?
    private var cachedKeyInfo: [String: SMCKeyData.KeyInfo] = [:]

    /// Enumerate names once, not values or additional polls. Bounded for unknown machines.
    func keyNames() -> [String] {
        if let knownKeys { return knownKeys }
        guard let count = value(for: "#KEY"), count.isFinite, (1...4096).contains(count) else {
            knownKeys = []
            return []
        }
        var names = Set<String>()
        for index in 0..<Int(count) {
            var input = SMCKeyData(), output = SMCKeyData()
            input.data8 = SMCCommand.readKeyByIndex.rawValue
            input.data32 = UInt32(index)
            if call(SMCCommand.kernelIndex.rawValue, input: &input, output: &output) == kIOReturnSuccess,
               output.result == 0 {
                let name = fourCharacterString(output.key)
                if name.utf8.count == 4 { names.insert(name) }
            }
        }
        let sorted = names.sorted()
        knownKeys = sorted
        return sorted
    }

    init() {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSMC"), &iterator) == kIOReturnSuccess else { return }
        let device = IOIteratorNext(iterator)
        IOObjectRelease(iterator)
        guard device != 0 else { return }
        defer { IOObjectRelease(device) }
        guard IOServiceOpen(device, mach_task_self_, 0, &connection) == kIOReturnSuccess else {
            connection = 0
            return
        }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    func value(for key: String) -> Double? {
        guard connection != 0, key.utf8.count == 4 else { return nil }
        var value = SMCValue(key: key)
        // 全 0 字节也是合法读数，例如 Apple Silicon 风扇停转时 F0Ac/F1Ac 返回 0 RPM。
        guard read(&value) == kIOReturnSuccess, value.dataSize > 0 else { return nil }

        let expected: UInt32 = value.dataType == SMCDataType.ui8.rawValue ? 1 :
            ([SMCDataType.ui32.rawValue, SMCDataType.flt.rawValue].contains(value.dataType) ? 4 : 2)
        guard value.dataSize == expected else { return nil }
        let signed = Double(Int16(bitPattern: uint16(value.bytes[0], value.bytes[1])))
        switch value.dataType {
        case SMCDataType.ui8.rawValue:
            return Double(value.bytes[0])
        case SMCDataType.ui16.rawValue:
            return Double(uint16(value.bytes[0], value.bytes[1]))
        case SMCDataType.ui32.rawValue:
            return Double(uint32(value.bytes[0], value.bytes[1], value.bytes[2], value.bytes[3]))
        case SMCDataType.sp1e.rawValue: return signed / 16384
        case SMCDataType.sp3c.rawValue: return signed / 4096
        case SMCDataType.sp4b.rawValue: return signed / 2048
        case SMCDataType.sp5a.rawValue: return signed / 1024
        case SMCDataType.sp69.rawValue: return signed / 512
        case SMCDataType.sp78.rawValue: return signed / 256
        case SMCDataType.sp87.rawValue: return signed / 128
        case SMCDataType.sp96.rawValue: return signed / 64
        case SMCDataType.spa5.rawValue: return signed / 32
        case SMCDataType.spb4.rawValue: return signed / 16
        case SMCDataType.spf0.rawValue: return signed
        case SMCDataType.fpe2.rawValue:
            return Double((Int(value.bytes[0]) << 6) + (Int(value.bytes[1]) >> 2))
        case SMCDataType.flt.rawValue:
            var floatValue: Float = 0
            withUnsafeMutableBytes(of: &floatValue) { destination in
                destination.copyBytes(from: value.bytes.prefix(MemoryLayout<Float>.size))
            }
            return floatValue.isFinite ? Double(floatValue) : nil
        default:
            return nil
        }
    }

    private func read(_ value: inout SMCValue) -> kern_return_t {
        var input = SMCKeyData()
        var output = SMCKeyData()
        input.key = fourCharacterCode(value.key)
        let info: SMCKeyData.KeyInfo
        if let cached = cachedKeyInfo[value.key] {
            info = cached
        } else {
            input.data8 = SMCCommand.readKeyInfo.rawValue
            let result = call(SMCCommand.kernelIndex.rawValue, input: &input, output: &output)
            guard result == kIOReturnSuccess, output.result == 0 else { return kIOReturnNotFound }
            info = output.keyInfo
            guard info.dataSize > 0, info.dataSize <= UInt32(value.bytes.count) else { return kIOReturnBadArgument }
            cachedKeyInfo[value.key] = info
        }
        value.dataSize = UInt32(info.dataSize)
        value.dataType = fourCharacterString(info.dataType)
        input.keyInfo = info
        input.data8 = SMCCommand.readBytes.rawValue
        output = SMCKeyData()
        let result = call(SMCCommand.kernelIndex.rawValue, input: &input, output: &output)
        guard result == kIOReturnSuccess, output.result == 0 else {
            cachedKeyInfo[value.key] = nil
            return kIOReturnNotFound
        }
        withUnsafeBytes(of: &output.bytes) { source in
            value.bytes.replaceSubrange(0..<Int(value.dataSize), with: source.prefix(Int(value.dataSize)))
        }
        return kIOReturnSuccess
    }

    private func call(_ index: UInt8, input: inout SMCKeyData, output: inout SMCKeyData) -> kern_return_t {
        var outputSize = MemoryLayout<SMCKeyData>.stride
        let result = IOConnectCallStructMethod(connection, UInt32(index), &input, MemoryLayout<SMCKeyData>.stride, &output, &outputSize)
        return result == KERN_SUCCESS && outputSize != MemoryLayout<SMCKeyData>.stride ? KERN_FAILURE : result
    }

    private func fourCharacterCode(_ string: String) -> UInt32 {
        string.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func fourCharacterString(_ code: UInt32) -> String {
        String(bytes: [UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff), UInt8((code >> 8) & 0xff), UInt8(code & 0xff)], encoding: .ascii) ?? ""
    }

    private func uint16(_ a: UInt8, _ b: UInt8) -> UInt16 {
        (UInt16(a) << 8) | UInt16(b)
    }

    private func uint32(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> UInt32 {
        (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
    }
}
