import Foundation

/// Machine-readable reminder identity/condition is separate from its existing display text.
enum CeremonyWarningCondition: Equatable {
  case quotaUsedAtLeast(source: String, threshold: Double)
  case balanceBelow(source: String, threshold: Double)
}

struct QuotaNotice: Equatable {
  let message: String
  let sound: String
  var sourceKey: String? = nil
  var warningCondition: CeremonyWarningCondition? = nil
}

final class QuotaMonitor {
  private let getFlag: (String) -> Bool
  private let getNum: (String) -> Int
  private let getStr: (String) -> String
  private let getLead: (String) -> TimeInterval
  private var initialized = false
  private var prevRem: [String: Double] = [:]
  private var prevExp: Date?
  private var lowBalAlerted: Bool?
  private var codexGeneration: UInt64?
  private var resetCardBaseline = false
  private var fired: Set<TimeInterval> = []

  init(
    getFlag: @escaping (String) -> Bool = flag,
    getNum: @escaping (String) -> Int = num,
    getStr: @escaping (String) -> String = str,
    getLead: @escaping (String) -> TimeInterval = lead
  ) {
    self.getFlag = getFlag
    self.getNum = getNum
    self.getStr = getStr
    self.getLead = getLead
  }

  /// Opaque process-local identity epoch; no account identifier or secret leaves the host.
  @discardableResult
  func observeCodexGeneration(_ generation: UInt64?) -> Bool {
    guard let generation else { return false }
    defer { codexGeneration = generation }
    guard let previous = codexGeneration, previous != generation else { return false }
    prevRem = prevRem.filter { !$0.key.hasPrefix("Codex ") }
    lowBalAlerted = nil
    prevExp = nil
    fired.removeAll()
    resetCardBaseline = true
    return true
  }

  func update(
    remaining: [String: Double], balance: Double?, cardExpiry: Date?, now: Date,
    special: Bool = false, muted: Bool = false, thresholds: [Double]? = nil, reminders: [TimeInterval]? = nil
  ) -> [QuotaNotice] {
    // A discontinuity in an unverified source means its next good reading
    // establishes a silent baseline, while independent sources retain theirs.
    prevRem = prevRem.filter { key, _ in
      remaining[key].map { $0.isFinite && (0...100).contains($0) } ?? false
    }
    if balance?.isFinite != true { lowBalAlerted = nil }
    guard !muted else { return [] }
    let lb = Double(getStr("lowBalance").trimmingCharacters(in: .whitespaces))
    let levels = (thresholds ?? [Double(getNum("threshold"))]) + [100]
    let times = reminders ?? ([getLead("early")] + (getFlag("secondEnabled") ? [getLead("second")] : []))
    func tone(_ key: String, _ name: String) -> String { getFlag("muteQuota." + key) ? "" : name }
    if !initialized {
      initialized = true
      prevRem = remaining.filter { $0.value.isFinite && (0...100).contains($0.value) }
      prevExp = cardExpiry
      if let lb, lb > 0, let b = balance, b.isFinite { lowBalAlerted = getFlag("warn") && b < lb }
      if let exp = cardExpiry, getFlag("cardExpiry") {
        let left = exp.timeIntervalSince(now)
        fired = Set(times.filter { left <= $0 })
      }
      return []
    }
    var alerts: [QuotaNotice] = []
    for k in remaining.keys.sorted() {
      guard let v = remaining[k], v.isFinite, (0...100).contains(v) else { continue }
      let is5 = k.hasSuffix("5 小时")
      let is7 = k.hasSuffix("每周")
      guard is5 || is7 else { continue }
      if let prev = prevRem[k] {
        let used = 100 - v
        let prevUsed = 100 - prev
        if getFlag("warn"), is5 ? getFlag("warn5") : getFlag("warn7"),
           let crossed = levels.filter({ prevUsed < $0 && used >= $0 }).max() {
          alerts.append(.init(message: "\(k)已用达 \(Int(used.rounded()))%",
            sound: tone("warn", "warnSound"), sourceKey: k,
            warningCondition: .quotaUsedAtLeast(source: k, threshold: crossed)))
        }
        if getFlag("refill"), is5 ? getFlag("refill5") : getFlag("refill7"), v - prev > 15 {
          alerts.append(.init(message: "\(k)额度已刷新至剩余 \(Int(v.rounded()))%",
            sound: tone("refill", "refreshedSound"), sourceKey: k))
        }
      }
      prevRem[k] = v
    }
    if let lb, lb > 0, let b = balance, b.isFinite {
      if getFlag("warn"), b < lb {
        if lowBalAlerted == false {
          alerts.append(.init(message: "余额低于阈值（当前 \(String(format: "%.2f", b))）",
            sound: tone("warn", "warnSound"), sourceKey: "balance:Codex",
            warningCondition: .balanceBelow(source: "balance:Codex", threshold: lb)))
        }
        lowBalAlerted = true
      } else {
        lowBalAlerted = false
      }
    }
    if resetCardBaseline {
      if let exp = cardExpiry {
        prevExp = exp
        fired = Set(times.filter { exp.timeIntervalSince(now) <= $0 })
        resetCardBaseline = false
      }
      return alerts
    }
    if let exp = cardExpiry {
      if exp > now, prevExp != exp, getFlag("cardArrival") {
        alerts.append(.init(message: "新重置卡已到账", sound: tone("cardArrival", "cardSound")))
      }
      if prevExp != exp { fired.removeAll() }
      let left = exp.timeIntervalSince(now)
      let due = times.filter { $0 > 0 && left > 0 && left <= $0 && !fired.contains($0) }
      if getFlag("cardExpiry"), let nearest = due.min() {
        fired.formUnion(due)
        let unit = nearest >= 86400 ? "\(Int(nearest / 86400)) 天" : "\(Int(nearest / 3600)) 小时"
        alerts.append(.init(message: "重置卡将在 \(unit)内过期", sound: tone("cardExpiry","warnSound")))
      }
    } else if special, let pe = prevExp, getFlag("specialReset"), now < pe {
      alerts.append(.init(message: "重置卡已触发特别重置", sound: tone("refill", "refreshedSound")))
    }
    // A missing read is not a new card or a confirmed reset.
    if cardExpiry != nil || special || (prevExp.map { $0 <= now } ?? false) {
      prevExp = cardExpiry
    }
    return alerts
  }

  static func runSelfTests() {
    let flags: [String: Bool] = [
      "warn": true, "warn5": true, "warn7": true, "refill": true, "refill5": true, "refill7": true,
      "cardArrival": true, "cardExpiry": true, "secondEnabled": true, "specialReset": true,
    ]
    let leads: [String: TimeInterval] = ["early": 3600, "second": 600]
    let m = QuotaMonitor(
      getFlag: { flags[$0] ?? false }, getNum: { $0 == "threshold" ? 80 : 0 },
      getStr: { $0 == "lowBalance" ? "10" : "" }, getLead: { leads[$0] ?? 0 })
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let exp = t0.addingTimeInterval(7200)
    precondition(
      m.update(remaining: ["Pro 5 小时": 50, "Pro 每周": 60], balance: 20, cardExpiry: nil, now: t0)
        .isEmpty)
    precondition(
      m.update(remaining: ["Pro 5 小时": 50, "Pro 每周": 60], balance: 20, cardExpiry: nil, now: t0)
        .isEmpty)
    let a1 = m.update(
      remaining: ["Pro 5 小时": 15, "Pro 每周": 80], balance: 5, cardExpiry: exp, now: t0)
    precondition(a1.map(\.sound) == ["warnSound", "refreshedSound", "warnSound", "cardSound"])
    precondition(
      m.update(remaining: ["Pro 5 小时": 15, "Pro 每周": 80], balance: 5, cardExpiry: exp, now: t0)
        .isEmpty)
    precondition(
      m.update(
        remaining: ["Pro 5 小时": 15, "Pro 每周": 80], balance: 5, cardExpiry: exp,
        now: t0.addingTimeInterval(4000)
      ).map(\.sound) == ["warnSound"])
    precondition(
      m.update(
        remaining: ["Pro 5 小时": 15, "Pro 每周": 80], balance: 5, cardExpiry: exp,
        now: t0.addingTimeInterval(6800)
      ).map(\.sound) == ["warnSound"])
    precondition(
      m.update(
        remaining: ["Pro 5 小时": 15, "Pro 每周": 80], balance: 5, cardExpiry: exp,
        now: t0.addingTimeInterval(6900)
      ).isEmpty)
    precondition(
      m.update(
        remaining: ["Pro 5 小时": 15, "Pro 每周": 80], balance: 5, cardExpiry: nil,
        now: t0.addingTimeInterval(7000), special: true
      ).map(\.sound) == ["refreshedSound"])
    let multi = QuotaMonitor(getFlag: { flags[$0] ?? ($0 == "muteQuota.refill") })
    func sample(_ value: Double, _ offset: Double) -> [QuotaNotice] {
      multi.update(remaining:["Codex 5 小时":value],balance:nil,cardExpiry:exp,
        now:t0.addingTimeInterval(offset),thresholds:[60,80,95],reminders:[6000,4000,1000])
    }
    precondition(sample(90,0).isEmpty)
    precondition(sample(35,10).map(\.sound) == ["warnSound"])
    precondition(sample(2,20).count == 1)
    precondition(sample(0,30).count == 1 && sample(0,31).isEmpty)
    precondition(sample(100,40).map(\.sound) == [""])
    precondition(sample(100,1300).count == 1 && sample(100,3200).count == 1)
    precondition(sample(100,6300).count == 1 && sample(100,6400).isEmpty)
    var expiryEnabled = true
    let transient = QuotaMonitor(getFlag: { $0 == "cardExpiry" ? expiryEnabled : flags[$0] ?? false },
      getNum: { $0 == "threshold" ? 80 : 0 }, getLead: { leads[$0] ?? 0 })
    func read(_ t: Double, _ expiry: Date?, remaining:Double = 55, muted:Bool = false) -> [String] {
      transient.update(remaining:["Pro 每周":remaining],balance:nil,cardExpiry:expiry,
        now:t0.addingTimeInterval(t), muted:muted).map(\.sound)
    }
    precondition(read(0,exp).isEmpty && read(4000,exp) == ["warnSound"])
    precondition(read(4100,nil).isEmpty && read(4200,exp).isEmpty)
    expiryEnabled = false
    precondition(read(6650,exp).isEmpty)
    expiryEnabled = true
    precondition(read(6700,exp) == ["warnSound"] && read(6720,exp).isEmpty)
    precondition(read(6800,exp,remaining:5,muted:true).isEmpty)
    precondition(read(6850,exp,remaining:5) == ["warnSound"] && read(6900,exp,remaining:5).isEmpty)
    let isolated = QuotaMonitor(getFlag: { flags[$0] ?? false },
      getNum: { _ in 80 }, getStr: { $0 == "lowBalance" ? "10" : "" })
    let c = "Codex 5 小时", g = "Antigravity Gemini 5 小时"
    let other = "Antigravity Claude/GPT 5 小时"
    func update(_ readings: [String: Double], _ balance: Double? = nil) -> [QuotaNotice] {
      isolated.update(remaining: readings, balance: balance, cardExpiry: nil, now: t0)
    }
    precondition(!isolated.observeCodexGeneration(1))
    precondition(update([c:90,g:90,other:90], 20).isEmpty)
    precondition(update([c:5,g:5,other:90], 5).count == 3)
    // No repeated low-balance warning, stale-window recovery or cross-source alert after an outage.
    precondition(update([other:90]).isEmpty)
    precondition(update([c:100,g:5,other:90], 5).isEmpty)
    precondition(update([c:100,g:5,other:90], 5).isEmpty)
    precondition(update([c:5,g:5,other:90], 20).map(\.sourceKey) == [c])
    // Direct account switch without missing snapshot; unrelated AG still alerts.
    precondition(isolated.observeCodexGeneration(2))
    precondition(update([c:100,g:100,other:5], 5).compactMap(\.sourceKey) == [other,g])
    precondition(update([c:100,g:100,other:5], 5).isEmpty)
    precondition(!isolated.observeCodexGeneration(2))
    precondition(update([c:5,g:100,other:5], 20).map(\.sourceKey) == [c])
    precondition(update([c:5,g:100,other:5], 5).map(\.sourceKey) == ["balance:Codex"])
    print("PASS source discontinuity, direct account switch, balance baseline and independent alert isolation")
    print("Transient missing card, re-enable and post-quiet alert regression passed")
    print("Multiple thresholds, exhaustion, mute and three expiry reminders passed")
  }
}
