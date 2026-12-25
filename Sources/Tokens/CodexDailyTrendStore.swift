// MARK: - 功能模块：Codex 逐日 Token 趋势存储
// 职责：持久化 Codex 每日真实 Token 总量（保留最近 366 天），向贴边栏提供近 7 天趋势和当月累计。
// 主要入口：CodexDailyTrendStore.update / recordedDays
// 数据与边界：沿用既有 UserDefaults 键 `x100.codexTokenDailyTrend.v1` 及编码结构，只保存真实读数。
// 维护索引：../../docs/功能索引.md

import Foundation

struct CodexDailyTokenPoint: Codable {
    let dayKey: String
    var value: Int64
}

final class CodexDailyTrendStore {
    private static let storageKey = "x100.codexTokenDailyTrend.v1"
    private let defaults: UserDefaults
    private var points: [CodexDailyTokenPoint] = []
    private var maintainedDay: String?
    private var projectionCache: (day:String,zone:String,scopes:[String:[String:Int64]],values:[String:Int64])?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([CodexDailyTokenPoint].self, from: data) {
            points = decoded
        }
    }

    var recordedDays: [String: Int64] {
        Dictionary(points.filter { $0.value >= 0 }.map { ($0.dayKey, $0.value) }, uniquingKeysWith: max)
    }

    /// The legacy trend is the already recorded pre-resume base. Event-ledger
    /// scope bins are disjoint, durable and idempotent; never write their sum
    /// back into the legacy trend, or a restart would count that delta twice.
    func recordedDays(scopedTotals: [String: [String:Int64]], now: Date = Date()) -> [String:Int64] {
        let day = dayKey(now), zone = TimeZone.autoupdatingCurrent.identifier
        if let cached = projectionCache, cached.day == day, cached.zone == zone, cached.scopes == scopedTotals {
            return cached.values
        }
        let validKeys = Set((0..<366).compactMap {
            Calendar.current.date(byAdding:.day,value:-$0,to:now).map(dayKey)
        })
        var result = recordedDays.filter { validKeys.contains($0.key) }
        var invalid = Set<String>()
        for days in scopedTotals.values {
            for (day,value) in days where validKeys.contains(day) {
                guard !invalid.contains(day), value >= 0 else { invalid.insert(day); result[day]=nil; continue }
                let sum = (result[day] ?? 0).addingReportingOverflow(value)
                guard !sum.overflow else { invalid.insert(day);result[day]=nil;continue }
                result[day] = sum.partialValue
            }
        }
        projectionCache=(day,zone,scopedTotals,result)
        return result
    }

    func update(todayTotal: Int64, now: Date = Date()) {
        let key = dayKey(now)
        guard todayTotal >= 0 else { return }
        let clamped = todayTotal
        if maintainedDay == key, points.first(where: { $0.dayKey == key })?.value == clamped { return }
        projectionCache=nil
        if let index = points.firstIndex(where: { $0.dayKey == key }) {
            points[index].value = clamped
        } else {
            points.append(CodexDailyTokenPoint(dayKey: key, value: clamped))
        }
        let validKeys = Set((0..<366).compactMap {
            Calendar.current.date(byAdding: .day, value: -$0, to: now).map(dayKey)
        })
        points = points
            .filter { validKeys.contains($0.dayKey) }
            .sorted { $0.dayKey < $1.dayKey }
        if let data = try? JSONEncoder().encode(points) {
            defaults.set(data, forKey: Self.storageKey)
            maintainedDay = key
        }
    }

    private func dayKey(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}
