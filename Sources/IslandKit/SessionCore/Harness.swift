import Foundation

enum HarnessRoute: String, Codable {
  case cloud = "云端"
}

extension Item {
  var displayAgent: String {
    guard agent == "DSH", let route else { return agentName(agent) }
    return agentName(agent) + " · " + route.rawValue
  }
  mutating func identify(_ source: Obj, at observedAt: Date? = nil) {
    // Explicit unknown provider is evidence too; it must not be replaced
    // by an older disk row. No provider field is not evidence of a switch.
    guard let rawProvider = source["provider"] as? String else { return }
    let provider = rawProvider.lowercased()
    let stamp = observedAt ?? date
    guard stamp >= (routeObservedAt ?? .distantPast) else { return }
    routeObservedAt = stamp
    let value = publicModel(source["model"] as? String ?? "")
    route = provider == "deepseek" ? .cloud : nil
    model = route == .cloud ? value : ""
  }
}

// Recent session metadata only. The application owns billing, daily aggregates and model history.
struct HarnessSession {
  private var seeded = false
  private var hasConfig = false
  private var jobLabels: [String: String] = [:]
  private var activeJobOrder: [String] = []
  private var turnSteps: [(callId: String, label: String, done: Bool)] = []
  private var pendingToolIDs = Set<String>()
  private var pendingAnonymousTools = 0
  private var hasPendingTools: Bool { !pendingToolIDs.isEmpty || pendingAnonymousTools > 0 }
  private(set) var hasTurn = false
  var item: Item
  init(id: String, date: Date) {
    item = Item(id: "dsh-" + id, agent: "DSH", title: "DeepSeek Harness", date: date)
  }

  private mutating func syncTasksAndJobs() {
    let recent = turnSteps.suffix(6)
    item.tasks = recent.isEmpty ? nil : recent.map { ($0.done ? "✓ " : "◉ ") + $0.label }
    // Tool titles are presented independently. Do not expose tool arguments
    // as a supposed reasoning summary after execution.
    item.compactProgress = nil
    let jobs = activeJobOrder.compactMap { jobLabels[$0] }.map { String($0.prefix(60)) }
    item.jobs = jobs.isEmpty ? nil : Array(jobs.prefix(3))
  }

  mutating func consume(_ row: Obj) {
    guard let type = row["type"] as? String else { return }
    let d = row["data"] as? Obj ?? [:]
    let observedAt = SessionWork.eventDate(row["time"])
    if type == "session" {
      if let id = row["id"] as? String, !id.isEmpty { item.id = "dsh-" + PublicSourceSafety.fileKey(id) }
      seeded = row["isSeeded"] as? Bool ?? false
      return
    }
    if type == "session/end-seed" { seeded = false; return }
    if type == "request/header", let h = d["header"] as? Obj, let c = h["config"] as? Obj {
      hasConfig = true
      if !seeded { item.identify(c, at: observedAt ?? item.routeObservedAt ?? .distantPast) }
      return
    }
    guard !seeded else { return }
    switch type {
    case "session/title": item.title = "DeepSeek 会话"
    case "user/message":
      item.activity = nil
    case "turn/start":
      pendingToolIDs.removeAll(keepingCapacity: true)
      pendingAnonymousTools = 0
      item.observeWork("turn/start", at: observedAt)
      hasTurn = true
      item.phase = .busy
      item.tool = ""
      turnSteps.removeAll(keepingCapacity: true)
      item.tasks = nil
      // New request identity is unknown until its actual header or assistant
      // source arrives; a previously configured provider is not current proof.
      hasConfig = false
      item.route = nil
      item.model = ""
      item.routeObservedAt = observedAt ?? item.routeObservedAt ?? .distantPast
    case "turn/end":
      pendingToolIDs.removeAll(keepingCapacity: true)
      pendingAnonymousTools = 0
      item.work = nil
      item.workObservedAt = observedAt
      item.phase = .done
      item.tool = ""
      for i in turnSteps.indices { turnSteps[i].done = true }
      syncTasksAndJobs()
    case "turn/error":
      pendingToolIDs.removeAll(keepingCapacity: true)
      pendingAnonymousTools = 0
      item.work = nil
      item.workObservedAt = observedAt
      item.phase = .failed
      item.tool = ""
      syncTasksAndJobs()
    case "tool/call":
      let name = d["name"] as? String ?? ""
      let callId = d["callId"] as? String ?? ""
      if callId.isEmpty { pendingAnonymousTools += 1 }
      else { pendingToolIDs.insert(callId) }
      item.observeWork("tool/call", at: observedAt)
      let desc = (label: "执行工具", isPoll: name == "job_wait")
      item.tool = desc.label
      if !desc.label.isEmpty {
        if desc.isPoll, let last = turnSteps.last, last.done, last.label == desc.label {
          turnSteps[turnSteps.count - 1] = (callId, desc.label, false)
        } else {
          turnSteps.append((callId: callId, label: desc.label, done: false))
          if turnSteps.count > 6 { turnSteps.removeFirst(turnSteps.count - 6) }
        }
        syncTasksAndJobs()
      }
    case "tool/result":
      let msg = d["message"] as? Obj
      let callId = (msg?["toolCallId"] as? String) ?? ((msg?["source"] as? Obj)?["callId"] as? String)
        ?? (d["callId"] as? String) ?? ""
      var resolvedID: String?
      if !callId.isEmpty {
        if pendingToolIDs.remove(callId) != nil { resolvedID = callId }
      } else if pendingAnonymousTools > 0 {
        pendingAnonymousTools -= 1
        if pendingAnonymousTools == 0 { resolvedID = "" }
      } else if pendingToolIDs.count == 1, let only = pendingToolIDs.first {
        // Legacy ID-less result may resolve only one unambiguous call.
        pendingToolIDs.remove(only)
        resolvedID = only
      }
      item.work = hasPendingTools ? .tool : nil
      item.workObservedAt = observedAt
      if let resolvedID, let idx = turnSteps.lastIndex(where: { $0.callId == resolvedID && !$0.done }) {
        turnSteps[idx].done = true
        syncTasksAndJobs()
      }
    case "job/registered":
      if let jid = d["jobId"] as? String, !jid.isEmpty {
        jobLabels[jid] = "后台任务"
        if !activeJobOrder.contains(jid) { activeJobOrder.append(jid) }
        syncTasksAndJobs()
      }
    case "job/settled":
      if let jid = d["jobId"] as? String {
        activeJobOrder.removeAll { $0 == jid }
        jobLabels.removeValue(forKey: jid)
        syncTasksAndJobs()
      }
    case "request/context":
      if d["provider"] != nil || !hasConfig { item.identify(d, at: observedAt ?? item.routeObservedAt ?? .distantPast) }
    case "assistant/message", "assistant/attempt":
      if !hasPendingTools {
        item.work = nil
        item.workObservedAt = observedAt
      }
      if let msg = d["message"] as? Obj {
        if let source = msg["source"] as? Obj { item.identify(source, at: observedAt ?? item.routeObservedAt ?? .distantPast) }
      }
    default: break
    }
  }
}

// 账本由宿主读取；灵动岛仅接收当前快照。
struct HostCloudSnapshot {
  var today: Int64?
}
