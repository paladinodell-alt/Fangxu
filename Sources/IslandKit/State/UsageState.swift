import Foundation
import SwiftUI

// MARK: - Shared Observable State

final class UnifiedUsageState: ObservableObject {
  static let shared = UnifiedUsageState()
  static let rateHistoryWindowSeconds: TimeInterval = 5 * 60
  static let maxRateHistoryPoints = 60

  @Published private(set) var snapshot: UnifiedUsageSnapshot = .empty
  @Published private(set) var rateHistory: [UnifiedRateHistoryPoint] = []
  @Published var rateMode: UnifiedRateMode = .speed
  @Published var breakdownMode: UnifiedBreakdownMode = .tools

  init() {}

  /// Entry point for `IslandDeck.ingest(_:)`.
  func ingest(_ data: [String: Any]) {
    let now = Date()
    if Thread.isMainThread {
      apply(data, now: now)
    } else {
      DispatchQueue.main.async { [weak self] in
        self?.apply(data, now: now)
      }
    }
  }

  /// Synchronous projection & history update (also directly testable with synthetic clocks).
  func apply(_ data: [String: Any], now: Date) {
    let next = UnifiedUsageProjection.project(data, now: now)
    if next != snapshot {
      snapshot = next
    }
    recordRateSample(from: next.liveRate, now: now)
  }

  func toggleRateMode() {
    rateMode = rateMode == .speed ? .burn : .speed
  }

  func reset() {
    snapshot = .empty
    rateHistory = []
    rateMode = .speed
    breakdownMode = .tools
  }

  private func recordRateSample(from liveRate: UnifiedLiveRate, now: Date) {
    let nowTs = now.timeIntervalSince1970
    let cutoff = nowTs - Self.rateHistoryWindowSeconds
    var pruned = rateHistory.filter { $0.at >= cutoff && $0.at <= nowTs }

    if liveRate.isLive, let speed = liveRate.speed, let burn = liveRate.burn,
      speed.isFinite, burn.isFinite
    {
      let point = UnifiedRateHistoryPoint(at: nowTs, speed: speed, burn: burn)
      if let last = pruned.last, abs(last.at - nowTs) < 0.001 {
        pruned[pruned.count - 1] = point
      } else {
        pruned.append(point)
      }
      if pruned.count > Self.maxRateHistoryPoints {
        pruned = Array(pruned.suffix(Self.maxRateHistoryPoints))
      }
    }

    if pruned != rateHistory {
      rateHistory = pruned
    }
  }
}
