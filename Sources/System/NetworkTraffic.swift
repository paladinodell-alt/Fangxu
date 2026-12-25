import Foundation
import Darwin
import SystemConfiguration

struct HostNetworkCounters: Equatable {
    let received: UInt64
    let sent: UInt64
    static func read(interface: String) -> Self? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var item = head
        while let current = item {
            let value = current.pointee
            if String(cString: value.ifa_name) == interface,
               value.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
               let data = value.ifa_data?.assumingMemoryBound(to: if_data.self) {
                return Self(received: UInt64(data.pointee.ifi_ibytes), sent: UInt64(data.pointee.ifi_obytes))
            }
            item = value.ifa_next
        }
        return nil
    }
}

struct HostNetworkRate {
    private var previous: (String, TimeInterval, HostNetworkCounters)?
    mutating func reset() { previous = nil }
    mutating func sample(interface: String, time: TimeInterval, counters: HostNetworkCounters) -> (down: Double, up: Double)? {
        defer { previous = (interface, time, counters) }
        guard let old = previous, old.0 == interface, time > old.1,
              time - old.1 <= 10, counters.received >= old.2.received,
              counters.sent >= old.2.sent else { return nil }
        return (Double(counters.received - old.2.received) / (time - old.1),
                Double(counters.sent - old.2.sent) / (time - old.1))
    }
    static func format(_ bytes: Double) -> String {
        guard bytes.isFinite, bytes >= 0 else { return "—" }
        if bytes >= 1_000_000 { return String(format: "%.1f MB/s", bytes / 1_000_000) }
        if bytes >= 1_000 { return String(format: "%.1f KB/s", bytes / 1_000) }
        return String(format: "%.0f B/s", bytes)
    }
}


struct HostNetworkLink {
    let interface: String
    let kind: String

    static func primary() -> Self? {
        let store = SCDynamicStoreCreate(nil, "Fangxu passive network" as CFString, nil, nil)
        let ipv4 = store.flatMap { SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv4" as CFString) as? [String: Any] }
        let ipv6 = store.flatMap { SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv6" as CFString) as? [String: Any] }
        guard let interface = (ipv4?["PrimaryInterface"] ?? ipv6?["PrimaryInterface"]) as? String else { return nil }
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        let match = interfaces.first { (SCNetworkInterfaceGetBSDName($0) as String?) == interface }
        let type = match.flatMap { SCNetworkInterfaceGetInterfaceType($0) as String? }
        let kind = type == (kSCNetworkInterfaceTypeIEEE80211 as String) ? "Wi-Fi · 已连接" :
            (type == (kSCNetworkInterfaceTypeEthernet as String) ? "以太网 · 已连接" : "网络 · 已连接")
        return Self(interface: interface, kind: kind)
    }
}
