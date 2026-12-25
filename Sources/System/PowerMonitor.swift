// MARK: - 功能模块：Apple Silicon 功耗读取
// 职责：读取系统能耗计数并整理 CPU/GPU/整机相关功耗快照。
// 主要入口：AppleSiliconPowerMonitor.read
// 数据与边界：系统计数读取与差分采样只读；未知值不填零，首次基线不当成一个有效区间。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation

// Read-only Apple Silicon energy counters. The channel selection and energy-unit
// conversion follow the MIT-licensed Stats project (https://github.com/exelban/stats).

private typealias IOReportSubscriptionRef = OpaquePointer

@_silgen_name("IOReportCopyChannelsInGroup")
private func IOReportCopyChannelsInGroup(
    _ group: CFString?, _ subgroup: CFString?, _ a: UInt64, _ b: UInt64, _ c: UInt64
) -> Unmanaged<CFDictionary>?

@_silgen_name("IOReportCreateSubscription")
private func IOReportCreateSubscription(
    _ allocator: UnsafeMutableRawPointer?,
    _ channels: CFMutableDictionary?,
    _ subscribedChannels: UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?,
    _ options: UInt64,
    _ extra: CFTypeRef?
) -> IOReportSubscriptionRef?

@_silgen_name("IOReportCreateSamples")
private func IOReportCreateSamples(
    _ subscription: IOReportSubscriptionRef?, _ channels: CFMutableDictionary?, _ extra: CFTypeRef?
) -> Unmanaged<CFDictionary>?

@_silgen_name("IOReportChannelGetGroup")
private func IOReportChannelGetGroup(_ channel: CFDictionary) -> Unmanaged<CFString>?

@_silgen_name("IOReportChannelGetChannelName")
private func IOReportChannelGetChannelName(_ channel: CFDictionary) -> Unmanaged<CFString>?

@_silgen_name("IOReportChannelGetUnitLabel")
private func IOReportChannelGetUnitLabel(_ channel: CFDictionary) -> Unmanaged<CFString>?

@_silgen_name("IOReportSimpleGetIntegerValue")
private func IOReportSimpleGetIntegerValue(_ channel: CFDictionary, _ index: Int32) -> Int64

struct PowerSnapshot {
    /// Measured chip-component subtotal only, never whole-machine power.
    let totalWatts: Double?
    let cpuWatts: Double?
    let gpuWatts: Double?

    /// A frozen energy counter during observed activity is unavailable, not
    /// evidence that the active processor really used zero power (e.g. OS changes).
    func validatingActivity(cpu: Double?, gpu: Double?) -> Self {
        let cpuFrozen = cpuWatts == 0 && (cpu ?? 0) > 0.01
        let gpuFrozen = gpuWatts == 0 && (gpu ?? 0) > 0.01
        return Self(totalWatts: cpuFrozen || gpuFrozen ? nil : totalWatts,
                    cpuWatts: cpuFrozen ? nil : cpuWatts, gpuWatts: gpuFrozen ? nil : gpuWatts)
    }
}

/// A cumulative energy reading with its own unit and identity. A missing or
/// reset channel is not zero. Compare integers before converting to floating point.
struct PowerEnergyCounter: Equatable {
    let name: String
    let unit: String
    let value: Int64

    var joulesPerUnit: Double? {
        switch unit {
        case "J": return 1
        case "mJ": return 1e-3
        case "uJ", "µJ", "μJ": return 1e-6
        case "nJ": return 1e-9
        default: return nil
        }
    }

    func watts(since previous: Self, seconds: TimeInterval) -> Double? {
        guard seconds.isFinite, seconds > 0.2, seconds <= 60,
              name == previous.name, unit == previous.unit,
              let scale = joulesPerUnit, previous.value >= 0, value >= previous.value else { return nil }
        let watts = Double(value - previous.value) * scale / seconds
        return watts.isFinite && (0..<500).contains(watts) ? watts : nil
    }
}

struct EnergyPowerSampler {
    private var previous: [String: PowerEnergyCounter]?
    private var previousUptime: TimeInterval?
    private var previousWall: Date?

    /// Prefer a whole-chip domain channel over per-die representations of the same domain.
    /// Do not sum the per-core accounting duplicates, "GPU" PMGR and "GPU Energy" AGX.
    private static func domain(_ name: String) -> String? {
        let normalized: String
        if name.hasPrefix("DIE_"), let split = name.dropFirst(4).firstIndex(of: "_"),
           name[name.index(name.startIndex, offsetBy: 4)..<split].allSatisfy(\.isNumber) {
            normalized = String(name[name.index(after: split)...])
        } else { normalized = name }
        if normalized == "CPU Energy" { return "cpu" }
        if normalized == "GPU Energy" { return "gpu" }
        let part = normalized.hasSuffix(" Energy") ? String(normalized.dropLast(7)) : normalized
        if part.hasPrefix("ANE") && part.dropFirst(3).allSatisfy({ $0.isNumber || $0 == "_" }) { return "ane" }
        if part.hasPrefix("DRAM") && part.dropFirst(4).allSatisfy({ $0.isNumber || $0 == "_" }) { return "ram" }
        if part.hasPrefix("DCS") && part.dropFirst(3).allSatisfy({ $0.isNumber || $0 == "_" }) { return "dcs" }
        return nil
    }

    mutating func observe(_ readings: [PowerEnergyCounter], uptime: TimeInterval, wall: Date) -> PowerSnapshot? {
        guard uptime.isFinite else { return nil }
        // More than one entry with the same exact domain name is ambiguous.
        // Keep an explicit invalid sentinel so it cannot silently disappear from a subtotal.
        var current: [String: PowerEnergyCounter] = [:]
        for counter in readings where Self.domain(counter.name) != nil {
            if current[counter.name] != nil {
                current[counter.name] = PowerEnergyCounter(name: counter.name, unit: "", value: -1)
            } else {
                current[counter.name] = counter
            }
        }
        defer { previous = current; previousUptime = uptime; previousWall = wall }
        guard let previous, let previousUptime, let previousWall else { return nil }
        let elapsed = uptime - previousUptime
        let wallElapsed = wall.timeIntervalSince(previousWall)
        // Reject gaps/sleep or wall clock changes; actual power uses monotonic time.
        guard elapsed > 0.2, elapsed <= 60, abs(wallElapsed - elapsed) <= 5 else { return nil }

        func watts(_ domain: String) -> Double? {
            func selected(_ readings: [String: PowerEnergyCounter]) -> [String] {
                let names = readings.keys.filter { Self.domain($0) == domain }
                let exact = ["cpu":"CPU Energy", "gpu":"GPU Energy", "ane":"ANE", "ram":"DRAM", "dcs":"DCS"][domain]
                if let exact, names.contains(exact) { return [exact] }
                let aggregate = names.filter { !$0.hasPrefix("DIE_") }
                return (aggregate.isEmpty ? names : aggregate).sorted()
            }
            let keys = selected(current)
            guard !keys.isEmpty, keys == selected(previous) else { return nil }
            var sum = 0.0
            for key in keys {
                guard let value = current[key], let old = previous[key],
                      let delta = value.watts(since: old, seconds: elapsed) else { return nil }
                sum += delta
            }
            return sum.isFinite && (0..<500).contains(sum) ? sum : nil
        }

        let cpu = watts("cpu"), gpu = watts("gpu")
        let components = [cpu, gpu, watts("ane"), watts("ram"), watts("dcs")]
        let subtotal = components.allSatisfy { $0 != nil } ? components.compactMap { $0 }.reduce(0, +) : nil
        guard cpu != nil || gpu != nil || subtotal != nil else { return nil }
        return PowerSnapshot(totalWatts: subtotal.flatMap { (0..<500).contains($0) ? $0 : nil },
                             cpuWatts: cpu, gpuWatts: gpu)
    }
}

final class AppleSiliconPowerMonitor {
    private var channels: CFMutableDictionary?
    private var subscription: IOReportSubscriptionRef?
    private var sampler = EnergyPowerSampler()

    init() {
        guard let copied = IOReportCopyChannelsInGroup("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return }
        guard let mutable = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, CFDictionaryGetCount(copied), copied) else { return }
        var subscribed: Unmanaged<CFMutableDictionary>?
        subscription = IOReportCreateSubscription(nil, mutable, &subscribed, 0, nil)
        channels = subscribed?.takeRetainedValue()
    }

    deinit {
        if let subscription { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(subscription)).release() }
    }

    func read() -> PowerSnapshot? {
        guard let subscription, let channels,
              let sample = IOReportCreateSamples(subscription, channels, nil)?.takeRetainedValue(),
              let dictionary = sample as? [String: Any],
              let channelList = dictionary["IOReportChannels"] as? NSArray else {
            // A failed snapshot cannot bridge a gap on the next poll.
            sampler = EnergyPowerSampler()
            return nil
        }
        let uptime = ProcessInfo.processInfo.systemUptime, wall = Date()
        var readings: [PowerEnergyCounter] = []
        let items = channelList as CFArray
        for index in 0..<CFArrayGetCount(items) {
            let pointer = CFArrayGetValueAtIndex(items, index)
            let item = unsafeBitCast(pointer, to: CFDictionary.self)
            guard IOReportChannelGetGroup(item)?.takeUnretainedValue() as String? == "Energy Model",
                  let name = IOReportChannelGetChannelName(item)?.takeUnretainedValue() as String?,
                  let unit = IOReportChannelGetUnitLabel(item)?.takeUnretainedValue() as String? else { continue }
            readings.append(PowerEnergyCounter(name: name, unit: unit, value: IOReportSimpleGetIntegerValue(item, 0)))
        }
        return sampler.observe(readings, uptime: uptime, wall: wall)
    }
}
