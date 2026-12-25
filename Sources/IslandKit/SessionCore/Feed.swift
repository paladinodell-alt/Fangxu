import Darwin
import CoreFoundation
import Foundation
import SQLite3
import CryptoKit

let home = FileManager.default.homeDirectoryForCurrentUser
let fm = FileManager.default
#if ISLAND_TEST
let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
#else
let base = (fm.urls(for:.applicationSupportDirectory,in:.userDomainMask).first ?? home.appendingPathComponent("Library/Application Support",isDirectory:true))
  .appendingPathComponent(ProductIdentity.applicationSupportDirectoryName,isDirectory:true).appendingPathComponent("Island",isDirectory:true)
#endif
let agents = ["Codex", "DSH", "Antigravity"]
func agentName(_ id: String) -> String { id == "DSH" ? "DeepSeek Harness" : id }
let bundles = [
  "Codex": "com.openai.codex", "DSH": "com.deepseek.dsh", "Antigravity": "com.google.antigravity",
]
typealias Obj = [String: Any]
func object(_ data: Data) -> Obj { (try? JSONSerialization.jsonObject(with: data) as? Obj) ?? [:] }
func modified(_ u: URL) -> Date {
  (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    ?? .distantPast
}
func files(_ u: URL) -> [URL] {
  (try? fm.contentsOfDirectory(
    at: u.resolvingSymlinksInPath(), includingPropertiesForKeys: [.contentModificationDateKey],
    options: .skipsHiddenFiles)) ?? []
}
func publicModel(_ raw: String) -> String { PublicModelIdentity.normalize(raw) ?? "" }
func safeTitle(_ t: String) -> String {
  let line = t.split(separator: "\n").first.map(String.init) ?? ""
  return String(line.prefix(100))
}
enum Phase: String, Codable {
  case busy = "进行中"
  case ready = "等待输入"
  case done = "已完成"
  case failed = "出错"
  case approve = "需要审批"
  case ask = "需要回答"
  var waiting: Bool { self == .approve || self == .ask }
}
struct SessionGoal: Equatable, Codable {
  enum Status: String, Codable {
    case active, paused, blocked, complete
    case usageLimited = "usage_limited"
    case budgetLimited = "budget_limited"
    var title: String {
      switch self {
      case .active: return "进行中"
      case .paused: return "已暂停"
      case .blocked: return "已受阻"
      case .complete: return "已完成"
      case .usageLimited: return "额度受限"
      case .budgetLimited: return "预算受限"
      }
    }
  }
  let objective: String
  let status: Status
  let used: Int64?
  let budget: Int64?
  var tokenLabel: String? {
    guard let used, used >= 0 else { return nil }
    if let budget, budget > 0 { return "\(used.formatted()) / \(budget.formatted()) tokens" }
    return "\(used.formatted()) tokens"
  }
}

// A transient hint only. Phase remains authoritative for routing and notifications.
enum SessionWork: String, Codable {
  case thinking = "思考中"
  case tool = "执行工具"
  case compact = "上下文压缩"

  // Outer nil is an unrecognized/no-op event. Inner nil is an observed
  // transition out of a work subtype; newer token/metadata updates are not.
  static func transition(_ event: String?) -> Self?? {
    switch event {
    case "reasoning", "agent_reasoning", "reasoning_start", "thinking": return .some(.thinking)
    case "PreToolUse", "exec_command_begin", "local_shell_call", "web_search_call",
         "function_call", "custom_tool_call", "tool/call": return .some(.tool)
    case "PreCompact", "context_compaction_started": return .some(.compact)
    case "PostCompact", "context_compacted", "PostToolUse", "exec_command_end",
         "function_call_output", "custom_tool_call_output", "tool/result", "reasoning_end",
         "agent_message", "task_started", "turn_started", "user_message", "turn_aborted",
         "task_complete", "turn_complete", "error", "message", "SessionStart",
         "session.start", "UserPromptSubmit", "turn/start": return .some(nil)
    default: return nil
    }
  }

  static func next(_ event: String?, previous: Self?) -> Self? {
    if let transition = transition(event) { return transition }
    return previous
  }

  /// Source event times, never the polling time or a generic file mtime.
  static func eventDate(_ raw: Any?) -> Date? {
    if let text = raw as? String {
      let iso = ISO8601DateFormatter()
      iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      if let date = iso.date(from: text) { return date }
      iso.formatOptions = [.withInternetDateTime]
      return iso.date(from: text)
    }
    if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      let value = number.doubleValue
      guard value.isFinite && value > 0 else { return nil }
      return Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value)
    }
    return nil
  }
}

struct Item: Identifiable, Equatable, Codable {
  var id: String, agent: String, title: String
  var phase: Phase = .ready
  // Optional for old local wire records; only the low-sensitivity classification
  // of a waiting approval is carried, never its command arguments.
  var approvalHighRisk: Bool?
  var date = Date()
  var cwd = "", tool = "", model = "", detail = ""
  var route: HarnessRoute?
  var routeObservedAt: Date?
  var tokens: Int?
  // Last request only. Cumulative billing tokens are never a window occupancy.
  var recentContextFraction: Double?
  static func contextFraction(_ info: Obj) -> Double? {
    guard let limit = info["model_context_window"] as? Int, limit > 0,
      let recent = info["last_token_usage"] as? Obj,
      let count = recent["total_tokens"] as? Int, count >= 0, count <= limit else { return nil }
    return Double(count) / Double(limit)
  }
  var thread: String?
  var codexDirectory: String?
  var bundle: String?
  var activity: String?
  var firstPrompt: String?
  var firstRequestPreview: String?
  var branch: String?
  var effort: String?
  var speed: Double?
  var speedObservedAt: Date?
  var compactProgress: String?
  var compactProgressObservedAt: Date?
  var turnBoundaryAt: Date?
  var goal: SessionGoal?
  var tasks: [String]?
  var children: [String]?
  var jobs: [String]?
  var subagent: Bool?
  var parentID: String?
  var cue: String?
  var work: SessionWork?
  // The most recent recognized transition, including an explicit clear.
  // Optional for compatibility with old bridge/extension payloads.
  var workObservedAt: Date?
  mutating func observeWork(_ event: String?, at time: Date?) {
    if let event, ["task_started", "turn_started", "user_message", "UserPromptSubmit",
     "SessionStart", "session.start", "turn/start", "turn_complete", "task_complete", "turn_aborted", "error"].contains(event) {
      if let time, time >= (turnBoundaryAt ?? .distantPast) {
        turnBoundaryAt = time
        if speedObservedAt.map({ $0 < time }) ?? true { speed = nil; speedObservedAt = nil }
        if compactProgressObservedAt.map({ $0 < time }) ?? true { compactProgress = nil; compactProgressObservedAt = nil }
      } else if time == nil {
        speed = nil; speedObservedAt = nil; compactProgress = nil; compactProgressObservedAt = nil
      }
    }
    guard let transition = SessionWork.transition(event) else { return }
    work = transition
    workObservedAt = time
  }
  mutating func adoptMoreRecentWork(from other: Item) {
    guard phase == .busy, other.phase == .busy else { return }
    if let time = other.workObservedAt {
      guard time <= max(date, other.date), date.timeIntervalSince(time) <= 1800,
            workObservedAt.map({ $0 < time }) ?? true else { return }
    } else {
      // Older integrations may lack a source timestamp. Only adopt positive
      // work evidence from a newer row, never mistake nil for an explicit end.
      guard workObservedAt == nil, other.date > date, other.work != nil else { return }
    }
    work = other.work
    workObservedAt = other.workObservedAt
    if other.work != nil && !other.tool.isEmpty { tool = other.tool }
  }
  mutating func adoptCompactEvidence(from other: Item) {
    if let boundary = other.turnBoundaryAt, boundary > (turnBoundaryAt ?? .distantPast) {
      turnBoundaryAt = boundary
    }
    let boundary = turnBoundaryAt ?? .distantPast
    if agent == "DSH", other.agent == "DSH" {
      if let observed = other.routeObservedAt, observed >= boundary,
         observed > (routeObservedAt ?? .distantPast) {
        route = other.route; model = other.model; routeObservedAt = observed
      }
      if let observed = routeObservedAt, phase == .busy, observed < boundary {
        route = nil; model = ""; routeObservedAt = nil
      }
    }
    if let sample = other.speedObservedAt, sample >= boundary, sample >= (speedObservedAt ?? .distantPast) {
      speed = other.speed; speedObservedAt = sample
    }
    if let sample = speedObservedAt, sample < boundary { speed = nil; speedObservedAt = nil }
    if let sample = other.compactProgressObservedAt, sample >= boundary, sample >= (compactProgressObservedAt ?? .distantPast) {
      compactProgress = other.compactProgress; compactProgressObservedAt = sample
    }
    if let sample = compactProgressObservedAt, sample < boundary {
      compactProgress = nil; compactProgressObservedAt = nil
    }
  }
  var project: String?
  var silent: Bool?
  var origin: String?
  var started: Date?
}
func readDB(_ path: String, _ sql: String, authorizedRoot: URL, bindings: [String] = [], _ visit: ([String]) -> Void) {
  var db: OpaquePointer?
  var stmt: OpaquePointer?
  defer {
    sqlite3_finalize(stmt)
    sqlite3_close(db)
  }
  let root = authorizedRoot.standardizedFileURL
  let file = URL(fileURLWithPath:path).standardizedFileURL
  guard root.path == root.resolvingSymlinksInPath().path,
        file.path.hasPrefix(root.path + "/"), file.path == file.resolvingSymlinksInPath().path else { return }
  var info=stat()
  guard lstat(root.path,&info)==0, info.st_uid==getuid(), info.st_mode & S_IFMT==S_IFDIR, info.st_mode & 0o022==0 else { return }
  for name in [file.path,file.path+"-wal",file.path+"-shm"] {
    if lstat(name,&info) != 0 {
      guard name != file.path, errno == ENOENT else { return }
      continue
    }
    guard info.st_mode & S_IFMT==S_IFREG,info.st_uid==getuid(),info.st_nlink==1,info.st_mode & 0o022==0,
          URL(fileURLWithPath:name).standardizedFileURL.path == URL(fileURLWithPath:name).resolvingSymlinksInPath().path else { return }
  }

  let immutable = !fm.fileExists(atPath: file.path + "-wal")
  let address = immutable ? file.absoluteString + "?mode=ro&immutable=1" : file.path
  guard sqlite3_open_v2(address, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK
  else { return }
  sqlite3_busy_timeout(db, 100)
  guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
  for (index,value) in bindings.enumerated() {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    guard sqlite3_bind_text(stmt,Int32(index + 1),value,-1,transient) == SQLITE_OK else { return }
  }
  while sqlite3_step(stmt) == SQLITE_ROW {
    visit(
      (0..<sqlite3_column_count(stmt)).map { i in
        sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
      })
  }
}
private enum CodexText {
  static let tailBytes = 262_144
  static let backChunkBytes = 262_144
  static let backMaxBytes = 4 * 1024 * 1024
  static let maxFragmentBytes = 2 * 1024 * 1024
  static let userMessageMarker = Data("\"user_message\"".utf8)
  static let roleMarker = Data("\"role\"".utf8)
  static let userMarker = Data("\"user\"".utf8)

  static let myRequestRegex = try? NSRegularExpression(
    pattern: #"(?mi)^[ \t]*##[ \t]*my[ \t]+request(?:\s+for\s+codex)?[ \t]*:[ \t]*"#
  )
  static let pairedSystemBlockRegex = try? NSRegularExpression(
    pattern:
      #"(?is)<(codex_internal_context|environment_context|instructions|user_instructions|permissions\s+instructions|collaboration_mode|personality_spec|system-reminder|system_instruction|system|turn_aborted|app-context|ide_context|attached_file|attachment|local_image)\b[^>]*>.*?</\1\s*>"#
  )
  static let unclosedSystemBlockRegex = try? NSRegularExpression(
    pattern:
      #"(?is)<(codex_internal_context|environment_context|instructions|user_instructions|permissions\s+instructions|collaboration_mode|personality_spec|system-reminder|system_instruction|turn_aborted|app-context|ide_context)\b[^>]*>.*$"#
  )
  static let pairedImageRegex = try? NSRegularExpression(
    pattern: #"(?is)<image\b[^>]*>(?:\s*\[(?:image|attachment)[^\]]*\]\s*)?</image\s*>"#
  )
  static let standaloneMediaTagRegex = try? NSRegularExpression(
    pattern: #"(?i)</?(?:image|local_image|attachment|attached_file)\b[^>]*>"#
  )
  static let markdownImageRegex = try? NSRegularExpression(
    pattern: #"!\[[^\]]*\]\([^)]*\)"#
  )
  static let mediaPlaceholderRegex = try? NSRegularExpression(
    pattern: #"(?i)\[(?:image|attachment|pasted text)(?:\s*#\d+|\s+\d+)?(?:\s*:[^\]]*)?\]"#
  )
  static let fileURLRegex = try? NSRegularExpression(
    pattern: #"(?i)file://[^\s"'<>）)】\]，,。；;]+"#
  )
  static let localPathRegex = try? NSRegularExpression(
    pattern:
      #"(?<![A-Za-z0-9_])(?:@?/(?:Users|private|var|tmp|Volumes|Applications|Library|System|opt|etc)/[^\s"'<>）)】\]，,。；;]+|@?~/[^\s"'<>）)】\]，,。；;]+)"#
  )
  static let multiSpaceRegex = try? NSRegularExpression(pattern: #"[ \t]{2,}"#)
  static let metadataLinePrefixes = [
    "## active file:", "## open tabs:", "## my selection:", "# context from my ide setup:",
    "# agents.md", "agents.md instructions", "image:", "images:", "attachment:", "attached file:",
    "local image:", "file:", "path:",
  ]

  static func replace(_ regex: NSRegularExpression?, in text: String, with template: String = "")
    -> String
  {
    guard let regex else { return text }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
  }
}

func codexToolName(_ raw: String) -> String {
  let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return "" }
  let lower = trimmed.lowercased()
  switch lower {
  case "exec", "exec_command", "shell_command", "shell", "local_shell", "local_shell_call",
    "container.exec", "write_stdin", "bash", "zsh", "sh":
    return "exec"
  default:
    if lower.hasSuffix(".exec_command") || lower.hasSuffix(".exec") { return "exec" }
    return trimmed
  }
}

func codexUserActivity(_ raw: String) -> String? { nil }

private func fileStampAndSize(_ u: URL) -> (Date, UInt64) {
  let vals = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
  let date = vals?.contentModificationDate ?? .distantPast
  let size = UInt64(max(0, vals?.fileSize ?? 0))
  return (date, size)
}

private func readCodexTail(_ url: URL, limit: Int = CodexText.tailBytes) -> (
  entries: [Obj], startOffset: UInt64, firstLineFragment: Data
) {
  guard let h = try? PublicSourceSafety.openRegular(url) else { return ([], 0, Data()) }
  defer { try? h.close() }
  let end = (try? h.seekToEnd()) ?? 0
  let start = end > UInt64(limit) ? end - UInt64(limit) : 0
  try? h.seek(toOffset: start)
  let data = (try? h.read(upToCount: limit)) ?? Data()
  guard !data.isEmpty else { return ([], start, Data()) }
  if start > 0 {
    if let firstNewline = data.firstIndex(of: 10) {
      let frag =
        firstNewline <= CodexText.maxFragmentBytes ? Data(data[..<firstNewline]) : Data()
      let restStart = data.index(after: firstNewline)
      let rest = restStart < data.endIndex ? data[restStart...] : Data()
      let entries = rest.split(separator: 10).map { object(Data($0)) }
      return (entries, start, frag)
    }
    let frag = data.count <= CodexText.maxFragmentBytes ? data : Data()
    return ([], start, frag)
  }
  return (data.split(separator: 10).map { object(Data($0)) }, 0, Data())
}

func tail(_ url: URL, limit: Int = 262144) -> [Obj] {
  guard let h = try? PublicSourceSafety.openRegular(url) else { return [] }
  defer { try? h.close() }
  let end = (try? h.seekToEnd()) ?? 0
  try? h.seek(toOffset: end > limit ? end - UInt64(limit) : 0)
  return ((try? h.read(upToCount: limit)) ?? Data()).split(separator: 10).map { object(Data($0)) }
}
enum CodexBranches {
  static let key = "codex.branchDirectories"
  static func canonical(_ raw: String, home: URL) -> URL? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (text.hasPrefix("/") || text.hasPrefix("~/")), !text.contains("\0"),
          !text.contains(where: { $0.isNewline }) else { return nil }
    let url = text.hasPrefix("~/") ? home.appendingPathComponent(String(text.dropFirst(2))) : URL(fileURLWithPath: text)
    let root = url.standardizedFileURL
    guard root.path == root.resolvingSymlinksInPath().path else { return nil }
    guard root.path != "/", (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
          fm.isReadableFile(atPath: root.path),
          ["state_5.sqlite","config.toml","hooks.json","sessions"].contains(where: { fm.fileExists(atPath: root.appendingPathComponent($0).path) })
    else { return nil }
    return root
  }
  static func roots(_ paths: [String], home: URL) -> [URL] {
    var seen = Set<String>()
    let primary = home.appendingPathComponent(".codex")
    return ([primary] + paths.compactMap { canonical($0, home: home) }).filter { root in
      var info = stat()
      guard root.path == root.resolvingSymlinksInPath().path, lstat(root.path,&info)==0, info.st_uid==getuid(), info.st_mode & S_IFMT==S_IFDIR, info.st_mode & 0o022==0 else { return false }
      let identity = "\(info.st_dev):\(info.st_ino)"
      return seen.insert(identity).inserted
    }
  }
  static func id(_ path: String, thread: String) -> String {
    "codex-branch:" + SHA256.hash(data:Data(path.utf8)).map{String(format:"%02x",$0)}.joined() + ":" + thread
  }
}

final class Feed {
  private let home: URL
  private let permit: AgentCollectionPermit?
  private let allowed: () -> Bool
  init(root: URL = FileManager.default.homeDirectoryForCurrentUser,
       permit: AgentCollectionPermit? = nil, allowed: @escaping () -> Bool = { true }) {
    home = root; self.permit = permit; self.allowed = allowed
  }
  private func allowsFile(_ url: URL) -> Bool { allowed() && (permit?.allowsNewFile(url) ?? true) }
  var cache: [String: (Date, Item)] = [:]
  // DSH only shows the twelve newest candidates; do not retain projections from previous pages.
  private(set) var harnessCache: [String: (stamp: Date, size: UInt64, item: Item)] = [:]
  private var codexMeta: [String: (size: UInt64, missScanned: Bool)] = [:]
  private struct AntigravityTranscriptInfo {
    var activity: String?
    var tool: String = ""
    var tasks: [String]?
    var model: String = ""
    var stamp: Date?
    var turnCompleted: Bool = false
    var work: SessionWork?
    var workObservedAt: Date?
    var visibleProgress: String?
    var visibleProgressAt: Date?
    var turnBoundaryAt: Date?
  }
  private var agTranscriptCache: [String: (stamp: Date, size: UInt64, info: AntigravityTranscriptInfo)] = [:]
  var names = [String: String]()
  var indexDate = Date.distantPast
  private var branchFeeds = [String:Feed]()
  func codex(branches: [String]? = nil) -> [Item] {
    guard allowed() else { return [] }
    let paths = branches ?? (home == fm.homeDirectoryForCurrentUser ? UserDefaults.standard.stringArray(forKey: CodexBranches.key) ?? [] : [])
    let roots = CodexBranches.roots(paths, home: home)
    let active = Set(roots.dropFirst().map { $0.path })
    branchFeeds = branchFeeds.filter { active.contains($0.key) }
    guard let first = roots.first else { return [] }
    var items = codexRows(root:first,isDefault:first == home.appendingPathComponent(".codex"))
    for root in roots.dropFirst() {
      guard allowed() else { break }
      let reader = branchFeeds[root.path] ?? Feed(root: home, permit: permit, allowed: allowed)
      branchFeeds[root.path] = reader
      items += reader.codexRows(root: root, isDefault: false)
    }
    return items
  }
  private func codexRows(root: URL, isDefault: Bool) -> [Item] {
    // These are reconstructible file projections, never session data or pending approvals.
    if cache.count > 256 {
      let keep = Set(cache.sorted { $0.value.0 > $1.value.0 }.prefix(192).map(\.key))
      cache = cache.filter { keep.contains($0.key) }
      codexMeta = codexMeta.filter { keep.contains($0.key) }
    }
    var result: [Item] = []
    var children = [String: [String]]()
    guard allowed() else { return [] }
    let afterClause = permit?.earliestNewFile.map { " AND created_at >= \(ceil($0.timeIntervalSince1970))" } ?? ""
    readDB(
      root.appendingPathComponent("state_5.sqlite").path,
      "SELECT id,'','',rollout_path,updated_at,model,tokens_used,created_at,'','',reasoning_effort,source,CASE WHEN json_valid(source) THEN json_extract(source,'$.subagent.thread_spawn.parent_thread_id') END AS parent FROM threads WHERE archived=0 AND (source IN ('vscode','cli','appServer','exec') OR parent IS NOT NULL)" + afterClause + " ORDER BY updated_at DESC LIMIT 24",
      authorizedRoot:root
    ) { r in
      let u = URL(fileURLWithPath: r[3], relativeTo: root.appendingPathComponent("", isDirectory: true)).standardizedFileURL
      guard u.pathExtension == "jsonl", u.lastPathComponent.hasPrefix("rollout-"),
            ["sessions","archived_sessions"].contains(where:{u.path.hasPrefix(root.appendingPathComponent($0).path + "/")}), allowsFile(u) else { return }
      if !isDefault {
        guard u.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              u.pathExtension == "jsonl", (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
      }
      let (stamp, fileSize) = fileStampAndSize(u)
      let key = "codex-" + r[0]
      var s = Item(
        id: key, agent: "Codex",
        title: "Codex 会话",
        date: .distantPast, cwd: "", model: "",
        tokens: nil, thread: r[0])
      switch r[11] {
      case "cli": s.origin = "CLI"
      case "exec": s.origin = "CLI · exec"
      case "vscode": s.origin = "桌面 / IDE"
      case "appServer": s.origin = "App Server"
      default:
        s.subagent = true
        s.origin = "子 Agent"
      }
      s.branch = r[9]
      s.effort = nil
      s.started = Date(timeIntervalSince1970: Double(r[7]) ?? s.date.timeIntervalSince1970)
      let meta = codexMeta[key]
      if let hit = cache[key], hit.0 == stamp, meta?.size == fileSize {
        s.date = hit.1.date
        s.model = hit.1.model
        s.activity = hit.1.activity
        s.tasks = hit.1.tasks
        s.speed = hit.1.speed
        s.speedObservedAt = hit.1.speedObservedAt
        s.compactProgress = hit.1.compactProgress
        s.compactProgressObservedAt = hit.1.compactProgressObservedAt
        s.turnBoundaryAt = hit.1.turnBoundaryAt
        s.children = hit.1.children
        s.jobs = hit.1.jobs
        s.phase = hit.1.phase
        s.work = hit.1.work
        s.workObservedAt = hit.1.workObservedAt
        s.tool = hit.1.tool
        s.tokens = hit.1.tokens ?? s.tokens
        s.recentContextFraction = hit.1.recentContextFraction
      } else {
        let prev = cache[key]?.1
        s.date = prev?.date ?? .distantPast
        s.model = prev?.model ?? ""
        s.activity = prev?.activity
        s.tasks = prev?.tasks
        s.speed = prev?.speed
        s.speedObservedAt = prev?.speedObservedAt
        s.compactProgress = prev?.phase == .busy ? prev?.compactProgress : nil
        s.compactProgressObservedAt = prev?.compactProgressObservedAt
        s.turnBoundaryAt = prev?.turnBoundaryAt
        s.children = prev?.children
        s.jobs = prev?.phase == .busy ? prev?.jobs : nil
        s.phase = prev?.phase ?? .ready
        s.work = prev?.phase == .busy ? prev?.work : nil
        s.workObservedAt = prev?.phase == .busy ? prev?.workObservedAt : nil
        s.tool = prev?.phase == .busy ? (prev?.tool ?? "") : ""
        let tailRead = readCodexTail(u, limit: CodexText.tailBytes)
        for entry in tailRead.entries {
          guard let observed = SessionWork.eventDate(entry["timestamp"]), observed <= Date(),
                permit?.allowsEvent(at:observed) ?? true, let p = entry["payload"] as? Obj else { continue }
          guard let eventType = entry["type"] as? String, ["turn_context","event_msg","response_item"].contains(eventType) else { continue }
          s.date = max(s.date, observed)
          if eventType == "turn_context" { s.model = publicModel(p["model"] as? String ?? ""); continue }
          guard entry["type"] as? String == "event_msg" || entry["type"] as? String == "response_item" else { continue }
          if let speed = p["tokens_per_second"] as? Double, speed.isFinite, speed >= 0,
             let observedAt = SessionWork.eventDate(entry["timestamp"]),
             observedAt >= (s.speedObservedAt ?? .distantPast),
             observedAt >= (s.turnBoundaryAt ?? .distantPast) {
            s.speed = speed
            s.speedObservedAt = observedAt
          }
          let payloadType = p["type"] as? String
          s.observeWork(payloadType, at: SessionWork.eventDate(entry["timestamp"]))
          if payloadType == "exec_command_begin" {
            s.phase = .busy
            s.tool = "exec"
            continue
          }
          if payloadType == "exec_command_end" {
            s.jobs = nil
            continue
          }
          switch payloadType {
          case "task_started", "turn_started":
            s.phase = .busy
            s.tool = ""
            s.jobs = nil
          case "user_message":
            s.phase = .busy
            s.tool = ""
            s.jobs = nil
          case "message": break
          case "local_shell_call":
            s.phase = .busy
            s.tool = "exec"
          case "web_search_call":
            s.phase = .busy
            s.tool = "web_search"
          case "function_call", "custom_tool_call":
            s.phase = .busy
            s.tool = "执行工具"
          case "function_call_output", "custom_tool_call_output":
            s.phase = .busy
          case "task_complete", "turn_complete":
            s.phase = .done
            s.tool = ""
            s.jobs = nil
          case "turn_aborted":
            s.phase = .ready
            s.tool = ""
            s.jobs = nil
          case "error":
            s.phase = .failed
            s.tool = ""
            s.jobs = nil
          case "token_count":
            s.recentContextFraction = (p["info"] as? Obj).flatMap(Item.contextFraction)
            if let info = p["info"] as? Obj, let usage = info["total_token_usage"] as? Obj,
              let n = usage["total_tokens"] as? Int
            {
              s.tokens = n
            }
          default: break
          }
        }
        let missScanned = true
        cache[key] = (stamp, s)
        codexMeta[key] = (fileSize, missScanned)
      }
      guard s.date != .distantPast, permit?.allowsEvent(at:s.date) ?? true else { return }
      if s.phase == .busy && s.date.timeIntervalSinceNow < -1800 {
        s.phase = .ready
        s.work = nil
        s.workObservedAt = nil
        s.tool = ""
        s.jobs = nil
      }
      if !r[12].isEmpty {
        let status = s.phase == .busy ? "处理中" : (s.phase == .done ? "完成" : s.phase.rawValue)
        let step = s.tool.isEmpty ? "" : " ⎿ " + s.tool
        children[r[12], default: []].append("\(s.title) \(status)\(step)")
      }
      if !isDefault {
        s.id = CodexBranches.id(root.path, thread: r[0])
      }
      result.append(s)
    }
    // Goals can change even while the rollout file is unchanged. Read only this page.
    let ids = result.compactMap(\.thread)
    var goals = [String: SessionGoal]()
    if !ids.isEmpty {
      let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
      readDB(root.appendingPathComponent("goals_1.sqlite").path,
        "SELECT thread_id,'',status,tokens_used,token_budget FROM thread_goals WHERE thread_id IN (\(placeholders))",
        authorizedRoot:root, bindings: ids) { row in
        guard let status = SessionGoal.Status(rawValue: row[2]) else { return }
        goals[row[0]] = SessionGoal(objective:"目标",status:status,used:Int64(row[3]),budget:Int64(row[4]))
      }
    }
    for i in result.indices {
      guard let id = result[i].thread else { continue }
      result[i].children = children[id]
      result[i].goal = goals[id]
    }
    return result
  }
  func deepSeek() -> [Item] {
    var paths = Set<String>(), logs = [(url: URL, stamp: Date, size: UInt64)]()
    for relative in [".dsh/sessions"] {
      guard allowed() else { return [] }
      let root = home.appendingPathComponent(relative)
      guard root.path == root.resolvingSymlinksInPath().path else { continue }
      guard paths.insert(root.path).inserted,
        let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                                   options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
      for case let url as URL in entries
      where url.lastPathComponent == "session.v4.jsonl" {
        guard allowsFile(url) else { continue }
        let (stamp, size) = fileStampAndSize(url)
        logs.append((url, stamp, size))
      }
    }
    // Use the enumerated metadata once per file, never perform filesystem work
    // inside the sorting comparator. Do still discover new and modified sessions.
    let candidates = logs.sorted {
      $0.stamp == $1.stamp ? $0.url.path < $1.url.path : $0.stamp > $1.stamp
    }.prefix(12)
    let active = Set(candidates.map { $0.url.path })
    harnessCache = harnessCache.filter { active.contains($0.key) }
    var ids = Set<String>()
    return candidates.compactMap { candidate -> Item? in
      let u = candidate.url, stamp = candidate.stamp
      guard allowsFile(u) else { return nil }
      if let hit = harnessCache[u.path], hit.stamp == stamp, hit.size == candidate.size {
        return hit.item.route == .cloud ? hit.item : nil
      }
      var session = HarnessSession(id: PublicSourceSafety.fileKey(u.deletingLastPathComponent().lastPathComponent), date: .distantPast)
      guard let reader = try? PublicSourceSafety.openRegular(u) else { return nil }
      func consumeScoped(_ event: Obj) {
        if event["type"] as? String != "session" {
          guard let n = event["time"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                n.doubleValue.isFinite else { return }
          let at = Date(timeIntervalSince1970:n.doubleValue / 1000)
          guard at <= Date(), permit?.allowsEvent(at:at) ?? true else { return }
        }
        if let observedAt = SessionWork.eventDate(event["time"]), observedAt <= Date() { session.item.date = max(session.item.date, observedAt) }
        session.consume(event)
      }
      var buf = Data()
      var consumedBytes = 0
      while allowed(), let part = try? reader.read(upToCount: 65536), !part.isEmpty {
        consumedBytes += part.count
        guard consumedBytes <= 64 * 1024 * 1024 else { try? reader.close(); return nil }
        buf.append(part)
        while let i = buf.firstIndex(of: 10) {
          consumeScoped(object(Data(buf[..<i])))
          buf.removeSubrange(...i)
        }
        if buf.count > 1_048_576 { try? reader.close(); return nil }
      }
      // Incomplete final events are not accepted. Retry the file on append.
      try? reader.close()
      guard allowed() else { return nil }
      if !session.hasTurn { session.item.title = "" }
      guard session.hasTurn, session.item.route == .cloud, session.item.date != .distantPast else { return nil }
      harnessCache[u.path] = (stamp, candidate.size, session.item)
      return session.item
    }.filter { ids.insert($0.id).inserted }
  }
  private func readAntigravityTranscript(id: String, source: String) -> AntigravityTranscriptInfo? {
    guard source == "antigravity" || source == "antigravity-cli" else { return nil }
    guard !id.isEmpty, id.utf8.count <= 128, id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
    let url = home.appendingPathComponent(".gemini/\(source)/brain/\(id)/.system_generated/logs/transcript.jsonl")
    let cacheKey = source + ":" + id
    guard allowsFile(url) else { return nil }
    guard let attrs = try? fm.attributesOfItem(atPath: url.path),
          let sizeNum = attrs[.size] as? NSNumber,
          let stamp = attrs[.modificationDate] as? Date else { return nil }
    let size = sizeNum.uint64Value
    if let hit = agTranscriptCache[cacheKey], hit.stamp == stamp, hit.size == size {
      return hit.info
    }
    guard let handle = try? PublicSourceSafety.openRegular(url) else { return nil }
    defer { try? handle.close() }
    let tailLimit: UInt64 = 192 * 1024
    let startOffset = size > tailLimit ? size - tailLimit : 0
    if startOffset > 0 { try? handle.seek(toOffset: startOffset) }
    guard let data = try? autoreleasepool(invoking: { try handle.read(upToCount: Int(min(size, tailLimit))) }), !data.isEmpty else { return nil }
    var slice = data
    if startOffset > 0, let nl = slice.firstIndex(of: 10) {
      slice = slice[slice.index(after: nl)...]
    }
    var info = AntigravityTranscriptInfo()
    info.stamp = nil
    // Transcript stores one PLANNER_RESPONSE batch followed by GENERIC
    // tool results. Track the newest batch only; a metadata-only focus update
    // is not evidence of execution.
    var pendingResults = 0
    var observedCurrentScope = permit?.earliestNewFile == nil
    autoreleasepool {
      for rawLine in slice.split(separator: 10, omittingEmptySubsequences: true) {
        guard let d = try? JSONSerialization.jsonObject(with: Data(rawLine)) as? Obj,
              let type = d["type"] as? String else { continue }
        let observedAt = SessionWork.eventDate(d["created_at"])
        guard let observedAt, observedAt <= Date(), permit?.allowsEvent(at:observedAt) ?? true else { continue }
        observedCurrentScope = true
        info.stamp = max(info.stamp ?? .distantPast, observedAt)
        if type == "USER_INPUT" {
          pendingResults = 0
          info.work = nil
          info.workObservedAt = observedAt
          info.turnBoundaryAt = observedAt
          info.model = ""
          info.turnCompleted = false
        } else if type == "PLANNER_RESPONSE" {
          if let model = d["model"] as? String, !model.isEmpty { info.model = publicModel(model) }
          // A new planner step supersedes an unresolved batch from an older step.
          pendingResults = 0
          info.work = nil
          info.workObservedAt = observedAt
          if let calls = d["tool_calls"] as? [Obj], !calls.isEmpty {
            info.turnCompleted = false
            let actualTool = calls.contains { call in
              guard let name = call["name"] as? String, !name.isEmpty else { return false }
              return name != "update_focus" && name != "update_steps"
            }
            if actualTool {
              pendingResults = calls.count
              info.work = .tool
            }
          } else {
            // Without an explicit terminal state, a planner record alone is not completion evidence.
            }
        } else if type == "GENERIC" {
          info.turnCompleted = false
          // Real current transcript rows expose RUNNING/DONE/ERROR; the
          // terminal result clears only a known outstanding batch.
          if pendingResults > 0 {
            switch d["status"] as? String {
            case "RUNNING":
              info.work = .tool
              info.workObservedAt = observedAt
            case "DONE", "ERROR":
              pendingResults -= 1
              info.work = pendingResults > 0 ? .tool : nil
              info.workObservedAt = observedAt
            default: break
            }
          }
        }
      }
    }
    guard observedCurrentScope else { return nil }
    info.tool = info.work == .tool ? "执行工具" : ""
    if agTranscriptCache.count >= 128, agTranscriptCache[cacheKey] == nil,
       let oldest = agTranscriptCache.min(by: { $0.value.stamp < $1.value.stamp })?.key {
      agTranscriptCache.removeValue(forKey: oldest)
    }
    agTranscriptCache[cacheKey] = (stamp, size, info)
    return info
  }

  func other() -> [Item] {
    var out = [Item]()
    var agChildren = [String: [String]]()
    for dir in ["antigravity-cli", "antigravity"] where permit?.earliestNewFile == nil {
      guard allowed() else { return [] }
      let db = home.appendingPathComponent(".gemini/" + dir + "/conversation_summaries.db")
      if fm.fileExists(atPath: db.path) {
        var matched = false
        func handleRow(_ r: [String]) {
          guard allowed() else { return }
          matched = true
          let convID = r[0]
          let stamp = Date(timeIntervalSince1970: Double(r[2]) ?? 0)
          let state: Phase = r[4].contains("ERROR") ? .failed : (r[3] == "1" ? .busy : .ready)
          var item = Item(
            id: "ag-" + convID, agent: "Antigravity",
            title: "Antigravity 会话",
            phase: state, date: stamp, origin: dir == "antigravity-cli" ? "CLI" : "桌面")
          if let info = readAntigravityTranscript(id: convID, source: dir) {
            if let act = info.activity { item.activity = act }
            if !info.model.isEmpty { item.model = info.model }
            if let tasks = info.tasks { item.tasks = tasks }
            item.compactProgress = info.visibleProgress
            item.compactProgressObservedAt = info.visibleProgressAt
            item.turnBoundaryAt = info.turnBoundaryAt
            if !info.tool.isEmpty { item.tool = info.tool }
            if let transcriptStamp = info.stamp, transcriptStamp > item.date {
              item.date = transcriptStamp
            }
            if state == .busy, let transcriptStamp = info.stamp,
               transcriptStamp >= stamp.addingTimeInterval(-2) {
              item.work = info.work
              item.workObservedAt = info.workObservedAt
            }
            if info.turnCompleted {
              if state == .ready {
                item.phase = .done
              } else if state == .busy, let transcriptStamp = info.stamp, transcriptStamp >= stamp {
                item.phase = .done
              }
            }
            if item.phase != .busy {
              item.work = nil
              // A parsed final planner response is explicit terminal evidence.
              // Preserve its event clock across state-only merge; never
              // substitute generic DB/file mtime for a missing event clock.
              item.workObservedAt = item.phase == .done && info.turnCompleted
                ? info.workObservedAt : nil
            }
          }
          if r.count > 7 && !r[7].isEmpty {
            item.subagent = true
            item.parentID = "ag-" + r[7]
            let labelName = "子任务"
            let status = item.phase == .busy ? "处理中" : (item.phase == .done ? "完成" : item.phase.rawValue)
            let step = item.tool.isEmpty ? "" : " ⎿ " + item.tool
            agChildren[r[7], default: []].append("\(labelName) \(status)\(step)")
          }
          out.append(item)
        }
        readDB(
          db.path,
          "SELECT conversation_id,'',strftime('%s',last_modified_time),not_fully_idle,status,'','',parent_conversation_id,'' FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 20",
          authorizedRoot:db.deletingLastPathComponent(), handleRow
        )
        if !matched {
          readDB(
            db.path,
            "SELECT conversation_id,'',strftime('%s',last_modified_time),not_fully_idle,status FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 20",
            authorizedRoot:db.deletingLastPathComponent(), handleRow
          )
        }
      }
    }
    // On a new-only scope, legacy shared summaries cannot prove the
    // conversation was created after resume. Discover only new transcripts.
    if permit?.earliestNewFile != nil {
      for source in ["antigravity-cli","antigravity"] {
        guard allowed() else { return [] }
        let brain = home.appendingPathComponent(".gemini/" + source + "/brain")
        guard let directories = try? fm.contentsOfDirectory(at:brain, includingPropertiesForKeys:[.isDirectoryKey], options:[.skipsHiddenFiles]) else { continue }
        for directory in directories {
          guard allowed() else { return [] }
          let id = directory.lastPathComponent
          guard !out.contains(where:{ $0.id == "ag-" + id }),
                let info = readAntigravityTranscript(id:id,source:source), let stamp = info.stamp else { continue }
          let recentWork = info.workObservedAt.map { Date().timeIntervalSince($0) >= 0 && Date().timeIntervalSince($0) < 60 } == true
          var item = Item(id:"ag-" + id, agent:"Antigravity", title:"Antigravity 会话",
            phase:info.turnCompleted ? .done : (info.work != nil && recentWork ? .busy : .ready),
            date:stamp, origin:source == "antigravity-cli" ? "CLI" : "桌面")
          if let activity = info.activity { item.activity = activity }
          item.model = info.model; item.tasks = info.tasks; item.tool = info.tool
          item.work = item.phase == .busy ? info.work : nil; item.workObservedAt = info.workObservedAt
          item.compactProgress = info.visibleProgress; item.compactProgressObservedAt = info.visibleProgressAt
          out.append(item)
        }
      }
    }
    for i in out.indices {
      let rawID = out[i].id.replacingOccurrences(of: "ag-", with: "", options: .anchored)
      if let kids = agChildren[rawID], !kids.isEmpty {
        out[i].children = kids
      }
    }
    return out
  }
  private static func boundedFile(_ url: URL, limit: Int) -> Data? {
    guard let handle = try? PublicSourceSafety.openRegular(url) else { return nil }
    defer { try? handle.close() }
    return try? handle.read(upToCount: limit)
  }
  func snapshot(only: String? = nil) -> [Item] {
    guard allowed() else { return [] }
    func selected(_ name: String) -> Bool { (only == nil || only == name) && enabled(name) }
    var items = [String: Item]()
    for s in (selected("Codex") ? codex() : []) + (selected("DSH") ? deepSeek() : [])
      + (selected("Antigravity") ? other() : [])
    { if items[s.id].map({ s.date > $0.date }) ?? true { items[s.id] = s } }
    return items.values.sorted { $0.date > $1.date }
  }
}
