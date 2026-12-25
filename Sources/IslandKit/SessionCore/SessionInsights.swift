import Foundation
import SwiftUI

// MARK: - 2. Lightweight Read-Only Git Diff Summary (审批/会话轻量 Diff 速览)

enum SessionHealthAnalyzer {
  static let stallThreshold: TimeInterval = 240  // 4 minutes without new event while busy

  // Retain actual request/window evidence on Item, but do not infer context
  // occupancy or warnings from cumulative billed tokens.
  static func stallDuration(for item: Item, now: Date = Date()) -> TimeInterval? {
    guard item.phase == .busy, (item.speed ?? 0) <= 0 else { return nil }
    let idle = now.timeIntervalSince(item.date)
    return idle >= stallThreshold ? idle : nil
  }

  static func formatIdleMinutes(_ seconds: TimeInterval) -> String {
    let mins = max(1, Int(seconds / 60))
    if mins >= 60 { return "\(mins / 60)h\(mins % 60)m" }
    return "\(mins)m"
  }


}
