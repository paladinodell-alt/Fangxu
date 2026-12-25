// MARK: - 功能模块：倒计时设置
// 职责：持久化目标日期与开始日期，按日历计算剩余天数，供菜单栏胶囊与贴边栏倒计时卡共用。
// 主要入口：X100CountdownSettings.targetDate / setTargetDay / remainingDays
// 数据与边界：保存在 UserDefaults；修改目标日期时保持起始日不晚于目标日。
// 维护索引：../../docs/功能索引.md

import Foundation

enum X100CountdownSettings {
    private static let targetKey = "x100.customCountdownTarget.v1"
    private static let startKey = "x100.customCountdownStart.v1"

    private static func storedTimestamp(forKey key: String) -> Double? {
        guard let raw = UserDefaults.standard.object(forKey: key) else { return nil }
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return value.isFinite && value > 0 ? value : nil
        }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let value = Double(trimmed),
                  value.isFinite, value > 0 else { return nil }
            return value
        }
        return nil
    }

    static func targetDate(now: Date = Date()) -> Date {
        if let stored = storedTimestamp(forKey: targetKey) {
            return Date(timeIntervalSince1970: stored)
        }
        let target = Calendar.current.date(byAdding: .day, value: 30, to: now)
            ?? now.addingTimeInterval(30 * 86_400)
        setTarget(target, now: now)
        return target
    }

    static func startDate(now: Date = Date()) -> Date {
        if let stored = storedTimestamp(forKey: startKey) {
            return Date(timeIntervalSince1970: stored)
        }
        return now
    }

    static func setTarget(_ target: Date, now: Date = Date()) {
        UserDefaults.standard.set(target.timeIntervalSince1970, forKey: targetKey)
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: startKey)
    }

    // Target is a calendar date, not a fixed 24-hour interval. Never silently
    // substitute today's date for a past or malformed selection.
    static func validatedTargetDay(_ date: Date, now: Date = Date(),
                                   calendar: Calendar = .autoupdatingCurrent) -> Date? {
        guard date.timeIntervalSinceReferenceDate.isFinite, now.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let day = calendar.startOfDay(for: date)
        guard day >= calendar.startOfDay(for: now),
              let nextDay = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
        let end = nextDay.addingTimeInterval(-1)
        return end >= now ? end : nil
    }

    @discardableResult
    static func setTargetDay(_ date: Date, now: Date = Date()) -> Bool {
        guard let target = validatedTargetDay(date, now: now) else { return false }
        setTarget(target, now: now)
        return true
    }

    static func remainingDays(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let todayStart = calendar.startOfDay(for: now)
        let targetStart = calendar.startOfDay(for: targetDate(now: now))
        let days = calendar.dateComponents([.day], from: todayStart, to: targetStart).day ?? 0
        return max(0, days)
    }

    static func elapsedDays(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let targetStart = calendar.startOfDay(for: targetDate(now: now))
        let startStart = min(calendar.startOfDay(for: startDate(now: now)), targetStart)
        let effectiveTodayStart = min(calendar.startOfDay(for: now), targetStart)
        let days = calendar.dateComponents([.day], from: startStart, to: effectiveTodayStart).day ?? 0
        return max(0, days)
    }

    static func cycleDays(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let targetStart = calendar.startOfDay(for: targetDate(now: now))
        let startStart = min(calendar.startOfDay(for: startDate(now: now)), targetStart)
        let days = calendar.dateComponents([.day], from: startStart, to: targetStart).day ?? 0
        return max(1, days)
    }
}

// MARK: - 功能注释：通用线性进度条
// 绘制受约束的比例和可选渐变，不自行决定告警等级。
