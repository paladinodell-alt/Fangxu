import Foundation

/// 宿主与 IslandKit 之间的强类型便签操作契约（替代裸 JSON Data）。
public struct NotesCommand: Equatable, Sendable, Codable {
  public enum Operation: String, Equatable, Sendable, Codable {
    case add
    case rename
    case complete
    case create
    case update
    case delete
  }

  public struct Content: Equatable, Sendable, Codable {
    public var title: String
    public var body: String
    public init(title: String, body: String) {
      self.title = title
      self.body = body
    }
  }

  public let request: String
  public let operation: Operation
  public let id: UUID?
  public let title: String?
  public let expectedTitle: String?
  public let content: Content?
  public let expectedContent: Content?

  public init(
    request: String,
    operation: Operation,
    id: UUID? = nil,
    title: String? = nil,
    expectedTitle: String? = nil,
    content: Content? = nil,
    expectedContent: Content? = nil
  ) {
    self.request = request
    self.operation = operation
    self.id = id
    self.title = title
    self.expectedTitle = expectedTitle
    self.content = content
    self.expectedContent = expectedContent
  }
}

/// 强类型额度窗口读数。
public struct HostQuotaWindow: Equatable, Sendable {
  public enum Kind: String, Equatable, Sendable {
    case session
    case weekly
  }

  public let kind: Kind
  public let remainingPercent: Double
  public let resetsAt: Date?

  public init(kind: Kind, remainingPercent: Double, resetsAt: Date? = nil) {
    self.kind = kind
    self.remainingPercent = remainingPercent
    self.resetsAt = resetsAt
  }
}

/// Independent, timestamped Antigravity quota source; compact has its own stricter verification.
public struct AntigravityReminderWindow: Equatable, Sendable {
  public enum Group: String, Equatable, Sendable {
    case claudeGPT = "Claude/GPT"
    case gemini = "Gemini"

    var displayPrefix: String { (self == .claudeGPT ? "Claude 与 GPT" : "Gemini") + " · " }

    func select<Value>(_ readings: [String: Value]) -> [String: Value] {
      readings.reduce(into: [:]) { output, entry in
        if entry.key.hasPrefix(displayPrefix) {
          output[String(entry.key.dropFirst(displayPrefix.count))] = entry.value
        }
      }
    }

    static func modelGroup(_ model: String) -> Self? {
      // Model paths may include a provider namespace; a known model family
      // must start the final component, not occur inside an unrelated name.
      let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased().split(separator: "/").last.map(String.init) ?? ""
      if name == "claude" || name.hasPrefix("claude-") || name == "gpt" || name.hasPrefix("gpt-") { return .claudeGPT }
      if name == "gemini" || name.hasPrefix("gemini-") { return .gemini }
      return nil
    }
  }

  public let group: Group
  public let kind: HostQuotaWindow.Kind
  public let remainingPercent: Double
  public let readAt: Date
  public let resetsAt: Date?

  public init(group: Group, kind: HostQuotaWindow.Kind, remainingPercent: Double,
              readAt: Date, resetsAt: Date? = nil) {
    self.group = group
    self.kind = kind
    self.remainingPercent = remainingPercent
    self.readAt = readAt
    self.resetsAt = resetsAt
  }

  public var sourceKey: String {
    "Antigravity " + group.rawValue + " " + (kind == .weekly ? "每周" : "5 小时")
  }

  public func isCurrent(at now: Date) -> Bool {
    remainingPercent.isFinite && (0...100).contains(remainingPercent)
      && now.timeIntervalSince(readAt) >= 0 && now.timeIntervalSince(readAt) <= 600
      && (resetsAt.map { $0 > now } ?? true)
  }

  /// Group/window identities keep Claude/GPT and Gemini independent; invalid,
  /// stale, expired and duplicate older readings cannot manufacture reminders.
  static func displayReadings(_ rows: [Self], now: Date) -> (remaining: [String: Double], resets: [String: Date]) {
    let known = readings(rows, now: now)
    var values = [String: Double](), dates = [String: Date]()
    for group in [Group.claudeGPT, .gemini] {
      for label in ["5 小时", "每周"] {
        let original = "Antigravity " + group.rawValue + " " + label
        let display = group.displayPrefix + label
        values[display] = known.remaining[original]
        dates[display] = known.resets[original]
      }
    }
    return (values, dates)
  }

  static func readings(_ rows: [Self], now: Date) -> (remaining: [String: Double], resets: [String: Date]) {
    var latest = [String: Self]()
    for row in rows where row.isCurrent(at: now) {
      if let existing = latest[row.sourceKey], existing.readAt >= row.readAt { continue }
      latest[row.sourceKey] = row
    }
    return (latest.mapValues(\.remainingPercent), latest.compactMapValues(\.resetsAt))
  }
}

/// 强类型重置卡条目。
public struct HostResetCard: Equatable, Sendable {
  public let type: String
  public let expiresAt: Date?

  public init(type: String, expiresAt: Date? = nil) {
    self.type = type
    self.expiresAt = expiresAt
  }
}

/// 宿主推送给 IslandKit Store 的强类型额度与用量摘要（不再通过弱类型字典拆包）。
public struct HostStoreDigest: Equatable, Sendable {
  public let codexStale: Bool
  public let codexCredentialGeneration: UInt64?
  public let codexWindows: [HostQuotaWindow]
  public let codexCreditsBalance: Double?
  public let codexResetCount: Int?
  public let codexResetCards: [HostResetCard]

  public let geminiStale: Bool
  public let geminiWindows: [HostQuotaWindow]
  public let antigravityReminderWindows: [AntigravityReminderWindow]?

  public let deepSeekToday: Int64?

  public init(
    codexStale: Bool = true,
    codexCredentialGeneration: UInt64? = nil,
    codexWindows: [HostQuotaWindow] = [],
    codexCreditsBalance: Double? = nil,
    codexResetCount: Int? = nil,
    codexResetCards: [HostResetCard] = [],
    geminiStale: Bool = true,
    geminiWindows: [HostQuotaWindow] = [],
    antigravityReminderWindows: [AntigravityReminderWindow]? = nil,
    deepSeekToday: Int64? = nil
  ) {
    self.codexStale = codexStale
    self.codexCredentialGeneration = codexCredentialGeneration
    self.codexWindows = codexWindows
    self.codexCreditsBalance = codexCreditsBalance
    self.codexResetCount = codexResetCount
    self.codexResetCards = codexResetCards
    self.geminiStale = geminiStale
    self.geminiWindows = geminiWindows
    self.antigravityReminderWindows = antigravityReminderWindows
    self.deepSeekToday = deepSeekToday
  }
}

/// 宿主向 IslandKit 投递的统一快照信封：Store 走强类型 storeDigest，Deck 渐进过渡 rawPayload。
public struct HostSnapshot {
  public let storeDigest: HostStoreDigest
  public let rawPayload: [String: Any]

  public var isEmpty: Bool { rawPayload.isEmpty }

  public init(storeDigest: HostStoreDigest, rawPayload: [String: Any]) {
    self.storeDigest = storeDigest
    self.rawPayload = rawPayload
  }
}
