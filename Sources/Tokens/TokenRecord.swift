// MARK: - 功能模块：Token 数据结构
// 职责：定义提供方、单次用量与逐日聚合的可编码记录。
// 主要入口：TokenRecord；DailyTokenUsage；TokenProvider
// 数据与边界：仅定义数据契约；实际读取、去重与持久化由对应服务负责。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation


/// Reject unrepresentable counts before committing them. A saturated number
/// would be fabricated accounting rather than an observed total.
enum TokenCountMath {
    static func sum<S: Sequence>(_ values: S) -> Int64? where S.Element == Int64 {
        var result: Int64 = 0
        for value in values {
            guard value >= 0 else { return nil }
            let (next, overflow) = result.addingReportingOverflow(value)
            guard !overflow else { return nil }
            result = next
        }
        return result
    }
    static func adjusted(_ value: Int64, by delta: Int64) -> Int64? {
        let (next, overflow) = value.addingReportingOverflow(delta)
        return !overflow && next >= 0 ? next : nil
    }
}

enum TokenProvider: String, Codable {
    case codex
    case deepSeek
}

struct TokenRecord: Codable, Equatable, Identifiable {
    let id: String
    let provider: TokenProvider
    let inputTokens: Int64
    let outputTokens: Int64
    let taskID: String?
    let recordedAt: Date

    var totalTokens: Int64 { max(0, inputTokens) + max(0, outputTokens) }
}

struct DailyTokenUsage: Codable, Equatable {
    var inputTokens: Int64 = 0
    var outputTokens: Int64 = 0

    var totalTokens: Int64 { max(0, inputTokens) + max(0, outputTokens) }
}

struct ConsumptionRateSampler {
    private var previous: [String: Int64] = [:]
    private var lastSample: TimeInterval?
    private var increments: [(time: TimeInterval, tokens: Double)] = []
    mutating func observe(_ totals: [String: Int64], at now: TimeInterval) -> Double? {
        guard now.isFinite else { return nil }
        let valid = totals.filter { $0.value >= 0 }
        defer { previous = valid; lastSample = now }
        guard let lastSample, now > lastSample, now - lastSample <= 40 else {
            increments.removeAll(); return nil
        }
        var delta = 0.0
        for (key, value) in valid {
            if let old = previous[key], value >= old { delta += Double(value - old) }
        }
        increments.removeAll { $0.time <= now - 30 }
        if delta > 0 { increments.append((now, delta)) }
        return increments.reduce(0) { $0 + $1.tokens } * 2
    }
}
