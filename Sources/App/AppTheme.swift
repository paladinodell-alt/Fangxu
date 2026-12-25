// MARK: - 功能模块：夜间固定主题（合并版）
// 职责：合并版固定使用深色外观（AppTheme.isDay 恒为 false），不自动切换日夜、不启动主题定时器、不写入日夜偏好。
// 主要入口：AppTheme.setMode / startAutomaticSwitching / synchronizeAppearance
// 数据与边界：保持纯黑/Liquid Glass 等外观选项不受影响；不改动原应用偏好与数据。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import AppKit
import QuartzCore

enum AppAppearanceMode: String, CaseIterable {
    case automatic, day, night

    var segmentIndex: Int { Self.allCases.firstIndex(of: self)! }

    func isDay(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        switch self {
        case .automatic: return AppAppearanceSchedule.isDay(at: date, calendar: calendar)
        case .day: return true
        case .night: return false
        }
    }
}

enum AppAppearanceSchedule {
    static func isDay(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        let hour = calendar.component(.hour, from: date)
        return hour >= 9 && hour < 18
    }

    // MARK: - 功能注释：nextTransition
    // 按本地日历寻找下一次 09:00 或 18:00，避免用固定秒数跨越夏令时。
    static func nextTransition(after date: Date, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        [9, 18].compactMap { hour in
            calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: 0, second: 0),
                              matchingPolicy: .nextTime)
        }.min()
    }
}

/// Changes presentation only. No account, document, hardware or motion settings are touched.
enum AppTheme {
    static let preferenceKey = "nexus.appearanceMode"
    static let didChange = Notification.Name("AppAppearanceDidChange")
    private static let roots = NSHashTable<NSView>.weakObjects()
    private static var appliedDay: Bool?
    static var mode: AppAppearanceMode { .night }
    static var isDay: Bool { false }
    static var appearance: NSAppearance? { NSAppearance(named: .darkAqua) }

    // Old native white / light-gray surfaces, fitted to the current Aurora layout.
    static let dayColors: [UInt32: UInt32] = [
        0x0F171B:0xF9FCFE, 0x0B1117:0xECF3F7,
        0x1D2B32:0xFFFFFF, 0x293A42:0xE6EBF2,
        0x34464D:0xBBC7D5, 0xDFEDE7:0x0B2D42,
        0x90A9AE:0x546E80, 0xA8D5C9:0x256C66,
        0xAAA7CF:0x696394, 0xCFD8E6:0x405776,
        0xEBEEF4:0x253248, 0x919AA9:0x637188,
        0x191C22:0xFAFBFE, 0x242A34:0xD4DDE9,
        0x10151D:0xF1F4F9, 0x1D2B2F:0xFEFFFF,
        0x172029:0xF6F8FC, 0x243237:0xE2EDEB,
        0x1B252D:0xF7F9FC, 0x1A242C:0xEEF2F7,
        0x243A3B:0xE2EEEB, 0x19282F:0xEEF5F4,
        0x1A272A:0xFFFFFE, 0x172127:0xF3F6FA,
        0x727D8B:0x67758A, 0xD5DEEC:0x385171,
        0xDEE6F2:0x304A6D, 0xE9EFF8:0x294464,
        0xF3F6FC:0x233F60, 0xE49DAB:0xAE435C,
        0x7197AA:0x3B6A83, 0xD7B98A:0x8C6225,
    ]
    static func rawColor(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255)/255,
                green: CGFloat((hex >> 8) & 255)/255,
                blue: CGFloat(hex & 255)/255, alpha: alpha)
    }
    static func color(dark: UInt32, day: UInt32) -> NSColor {
        NSColor(name: nil) { _ in rawColor(isDay ? day : dark) }
    }
    static func register(_ root: NSView) {
        roots.add(root)
        root.appearance = appearance
    }

    // MARK: - 功能注释：setMode
    // 合并版固定深色外观，不写入日夜偏好，也不启动或重排自动切换定时器。
    static func setMode(_ mode: AppAppearanceMode) {
        _ = mode
        synchronizeAppearance(previousDay: appliedDay ?? false)
    }

    // MARK: - 功能注释：startAutomaticSwitching
    // 合并版不再自动切换日夜，也不注册系统通知或主题定时器。
    static func startAutomaticSwitching() {
        appliedDay = false
    }

    // MARK: - 功能注释：synchronizeAppearance
    // 合并版固定深色外观（isDay 恒为 false），不调度主题定时器。
    static func synchronizeAppearance(previousDay: Bool? = nil) {
        let day = isDay
        let wasDay = previousDay ?? appliedDay ?? day
        appliedDay = day
        guard wasDay != day else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        var seenViews = Set<ObjectIdentifier>(), seenLayers = Set<ObjectIdentifier>()
        func layer(_ node: CALayer) {
            guard seenLayers.insert(ObjectIdentifier(node)).inserted else { return }
            if node.name != "nexus.fixedWhite" {
                node.backgroundColor = remap(node.backgroundColor, fromDay: wasDay)
                node.borderColor = remap(node.borderColor, fromDay: wasDay)
            }
            // Shadow black and alpha masks are physical rendering, not surface colors.
            if let gradient = node as? CAGradientLayer {
                gradient.colors = gradient.colors?.map { value in
                    guard CFGetTypeID(value as CFTypeRef) == CGColor.typeID else { return value }
                    let cg = value as! CGColor
                    return remap(cg, fromDay: wasDay) ?? cg
                }
            }
            if let shape = node as? CAShapeLayer {
                shape.fillColor = remap(shape.fillColor, fromDay: wasDay)
                shape.strokeColor = remap(shape.strokeColor, fromDay: wasDay)
            }
            node.sublayers?.forEach(layer)
        }
        func view(_ node: NSView) {
            guard seenViews.insert(ObjectIdentifier(node)).inserted else { return }
            if node.appearance != nil { node.appearance = appearance }
            if let backing = node.layer { layer(backing) }
            node.needsDisplay = true; node.needsLayout = true
            node.subviews.forEach(view)
        }
        NSApp.appearance = appearance
        for root in roots.allObjects { view(root) }
        for window in NSApp.windows {
            window.appearance = appearance
            if let content = window.contentView { view(content) }
        }
        CATransaction.commit()
        NotificationCenter.default.post(name: didChange, object: nil)
    }
    /// Exact palette mapping, including opacity. Never transforms RGB lighting choices.
    static func remap(_ cg: CGColor?, fromDay: Bool) -> CGColor? {
        guard let cg, let rgb = NSColor(cgColor: cg)?.usingColorSpace(.sRGB) else { return cg }
        let extra: [(UInt32, UInt32)] = [(0xFFFFFF,0x243044),(0x010101,0xDCE3ED),(0x000000,0xFCFCFC)]
        let pairs = dayColors.map { ($0.key,$0.value) } + extra
        for (night, day) in pairs {
            let source = rawColor(fromDay ? day : night)
            if abs(rgb.redComponent-source.redComponent) < 0.001 &&
               abs(rgb.greenComponent-source.greenComponent) < 0.001 &&
               abs(rgb.blueComponent-source.blueComponent) < 0.001 {
                return rawColor(fromDay ? night : day, alpha: rgb.alphaComponent).cgColor
            }
        }
        return cg
    }
}
