import Darwin
import Foundation

// 本机只读状态套接字：父目录只允许当前用户访问，不接受或转发任何审批决定。
#if ISLAND_TEST
  let socketDir = "/tmp/IslandQA-" + UUID().uuidString
#else
  let socketDir = "/tmp/FangxuPublic-" + String(getuid())
#endif
let socketName = socketDir + "/events.sock"
private var clientSocketName: String {
#if ISLAND_TEST
  ProcessInfo.processInfo.environment["ISLAND_TEST_SOCKET"] ?? socketName
#else
  socketName
#endif
}
func endpoint(_ fd: Int32, bindServer: Bool, path: String = socketName) -> Bool {
  guard path.utf8.count < 104 else { return false }
  var addr = sockaddr_un()
  addr.sun_family = sa_family_t(AF_UNIX)
  addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
  _ = withUnsafeMutableBytes(of: &addr.sun_path) { dst in
    path.utf8CString.withUnsafeBytes { src in memcpy(dst.baseAddress!, src.baseAddress!, src.count)
    }
  }
  let n = socklen_t(MemoryLayout<sockaddr_un>.size)
  return withUnsafePointer(to: &addr) { p in
    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
      bindServer ? Darwin.bind(fd, ptr, n) == 0 : Darwin.connect(fd, ptr, n) == 0
    }
  }
}
func put(_ data: Data, _ fd: Int32) -> Bool {
  let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
  do {
    try h.write(contentsOf: data + Data([10]))
    return true
  } catch { return false }
}
func receive(_ fd: Int32) -> Data? {
  var buf = Data()
  var block = [UInt8](repeating: 0, count: 4096)
  while buf.count < 65536 {
    let count = Darwin.read(fd, &block, min(block.count, 65536 - buf.count))
    guard count > 0 else { return nil }
    buf.append(contentsOf: block.prefix(count))
    if let end = buf.firstIndex(of: 10) { return Data(buf.prefix(upTo: end)) }
  }
  return nil
}
func timeout(_ fd: Int32, _ seconds: Int) {
  var t = timeval(tv_sec: seconds, tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout.size(ofValue: t)))
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, socklen_t(MemoryLayout.size(ofValue: t)))
}
// Only bounded state observations cross the local bridge; no response text.
func eventMessage(_ item: Item) -> Data? {
  guard let data = try? JSONEncoder().encode(item), data.count < 64000 else { return nil }
  return data
}

func cli(_ agent: String) -> Int32 {
  guard agents.contains(agent) else { return 3 }
  // The CLI shares the app preference domain. A disabled source is a no-op
  // observation, not an error for the invoking provider. No contents parsed.
  #if !ISLAND_TEST
  // When the executable runs inside its own app bundle, the standard
  // domain already is the product domain; adding it as a suite is invalid.
  // Outside the bundle, select the explicit domain, never fall back to an
  // unrelated process domain if lookup fails.
  let hookDefaults: UserDefaults? = Bundle.main.bundleIdentifier == ProductIdentity.bundleIdentifier
    ? .standard : UserDefaults(suiteName: ProductIdentity.bundleIdentifier)
  if let source = AgentCollectionSource(rawValue: agent),
     hookDefaults.map({ AgentCollectionPolicy(defaults:$0, initializeSelection:false).isEnabled(source) }) != true {
    // Drain bounded chunks to avoid breaking a host writing a hook envelope.
    var remaining = 16 * 1024 * 1024
    while remaining > 0,
          let block = try? FileHandle.standardInput.read(upToCount: min(65536, remaining)), !block.isEmpty {
      remaining -= block.count
    }
    return 0
  }
  #endif
  let maximumInput = 16 * 1024 * 1024
  var input = Data()
  do {
    while let block = try FileHandle.standardInput.read(upToCount: min(65536, maximumInput + 1 - input.count)), !block.isEmpty {
      input.append(block)
      guard input.count <= maximumInput else { return 3 }
    }
  } catch { return 3 }
  let v = object(input)
  guard !v.isEmpty else { return 3 }
  let event =
    ProcessInfo.processInfo.environment["ISLAND_EVENT"] ?? v["hook_event_name"] as? String ?? v[
      "event"] as? String ?? ""
  let parent =
    v["session_id"] as? String ?? v["conversation_id"] as? String ?? v["id"] as? String
    ?? UUID().uuidString
  let childEvent = event == "SubagentStart" || event == "SubagentStop"
  let sid = childEvent ? (v["agent_id"] as? String ?? "") : parent
  guard !sid.isEmpty && (!childEvent || sid != parent) else { return 3 }
  var phase: Phase
  switch event {
  case "PermissionRequest", "approval": phase = .approve
  case "question": phase = .ask
  case "PostInvocation", "Stop", "SessionEnd", "session.stop", "SubagentStop", "done": phase = .done
  case "error": phase = .failed
  case "Notification", "Interrupt", "idle": phase = .ready
  case "context_limit", "burst": phase = .busy
  case "PreInvocation", "SessionStart", "PostCompact", "PreCompact", "SubagentStart",
    "UserPromptSubmit", "PostToolUse", "PreToolUse", "session.start", "busy":
    phase = .busy
  default: return 3
  }
  let tool = phase == .busy ? "执行工具" : ""
  let detail = ""
  let title = agent
  var session = Item(
    id: (agent == "Antigravity" ? "ag" : agent.lowercased()) + "-" + sid, agent: agent,
    title: safeTitle(title), phase: phase, cwd: "", tool: tool,
    detail: detail, tokens: v["tokens"] as? Int,
    thread: agent == "Codex" ? sid : nil)
  if phase == .approve {
    session.approvalHighRisk = nil
  }
  session.observeWork(event, at: session.date)
  if agent == "DSH" { session.identify(v); guard session.route == .cloud else { return 0 } }
  if agent == "DSH" && v["origin"] as? String == "CLI" { session.origin = "CLI" }
  if childEvent {
    session.subagent = true
    session.parentID = agent.lowercased() + "-" + parent
  }

  if event == "context_limit" || event == "PreCompact" {
    session.cue = event == "PreCompact" ? "compact" : "contextSound"
  }
  if event == "burst" { session.cue = "burstSound" }
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  defer { if fd >= 0 { close(fd) } }
  // Legacy synchronous PermissionRequest and DSH callbacks still invoke
  // this executable. Even an unavailable bridge must decline any decision.
  let waitingObservation = phase.waiting
  guard fd >= 0 else { return waitingObservation ? 0 : 2 }
  if waitingObservation {
    // Do not queue behind a hung/full local observer before the host shows
    // its own approval dialog. Failure to send a notification is not a denial.
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return 0 }
    guard endpoint(fd, bindServer: false,
      path: clientSocketName)
    else { return 0 }
    guard fcntl(fd, F_SETFL, flags) == 0 else { return 0 }
  } else {
    guard endpoint(fd, bindServer: false,
      path: clientSocketName)
    else { return 2 }
  }
  var peer: uid_t = 0
  var group: gid_t = 0
  guard getpeereid(fd, &peer, &group) == 0, peer == getuid()
  else { return waitingObservation ? 0 : 2 }
  timeout(fd, waitingObservation ? 1 : 2)
  // ACK is an internal receipt, not an approval. Never emit a result to stdout,
  // including when an older or malicious peer replies with an "answer".
  guard let msg = eventMessage(session), put(msg, fd), receive(fd) != nil
  else { return waitingObservation ? 0 : 4 }

  return 0
}
final class Bridge {
  var onItem: ((Item) -> Void)?
  func start() -> Bool {
    _ = mkdir(socketDir, 0o700)
    var st = stat()
    guard lstat(socketDir, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFDIR,
      st.st_mode & 0o077 == 0
    else { return false }
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    guard server >= 0 else { return false }
    var listening = false
    defer { if !listening { close(server) } }
    if !endpoint(server, bindServer: true) {
      let probe = socket(AF_UNIX, SOCK_STREAM, 0)
      guard probe >= 0 else { return false }
      defer { close(probe) }
      if endpoint(probe, bindServer: false) || errno != ECONNREFUSED { return false }
      unlink(socketName)
      guard endpoint(server, bindServer: true) else { return false }
    }
    chmod(socketName, 0o600)
    guard listen(server, 16) == 0 else { unlink(socketName); return false }
    listening = true
    DispatchQueue.global(qos: .utility).async { [self] in
      defer { close(server) }
      while true {
        let fd = accept(server, nil, nil)
        if fd < 0 { break }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
          close(fd)
          continue
        }
        DispatchQueue.global(qos: .utility).async { self.handle(fd) }
      }
    }
    return true
  }
  func handle(_ fd: Int32) {
    timeout(fd, 3)
    guard let data = receive(fd), let s = try? JSONDecoder().decode(Item.self, from:data),
          let source = AgentCollectionSource(rawValue:s.agent), s.id.utf8.count <= 160,
          s.agent != "DSH" || s.route == .cloud else { close(fd); return }
#if !ISLAND_TEST
    guard let permit = AgentCollectionPolicy.shared.permit(source) else { close(fd); return }
#endif
    var event = Item(id:s.id, agent:s.agent, title:agentName(s.agent), phase:s.phase,
                     date:Date(), tool:s.work == .tool ? "执行工具" : "",
                     model: publicModel(s.model), tokens:s.tokens.flatMap { $0 >= 0 ? $0 : nil })
    event.work = s.work
    event.workObservedAt = s.work != nil ? Date() : nil
    event.route = s.agent == "DSH" ? .cloud : nil
    event.approvalHighRisk = nil
    DispatchQueue.main.async {
#if !ISLAND_TEST
      guard AgentCollectionPolicy.shared.permits(permit) else { return }
#endif
      self.onItem?(event)
    }
    _ = put(Data("ok".utf8), fd)
    close(fd)
  }
}
