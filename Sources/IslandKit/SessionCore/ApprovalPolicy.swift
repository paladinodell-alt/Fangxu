import Foundation

struct ApprovalPolicy {
  static func shouldNotify(
    agent: String,
    phase: Phase,
    mode: String,
    front: String?,
    locked: Bool,
    quietLock: Bool,
    quietMirror: Bool,
    mirrored: Bool
  ) -> Bool {
    if (locked && quietLock) || (mirrored && quietMirror) { return false }
    switch phase {
    case .busy, .ready:
      return false
    case .done, .failed, .ask, .approve:
      break
    }
    let isFront = front.map { $0.caseInsensitiveCompare(agent) == .orderedSame } ?? false
    if agent.caseInsensitiveCompare("Codex") == .orderedSame && phase == .approve {
      switch mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case "完全静默", "silent":
        return false
      case "通知我", "notify":
        return true
      case "跟随焦点", "follow focus", "follow_focus", "followfocus":
        return !isFront
      default:
        return !isFront
      }
    }
    return true
  }

  static func verify() -> [String] {
    struct NotifyCase {
      let name: String
      let agent: String
      let phase: Phase
      let mode: String
      let front: String?
      let locked: Bool
      let quietLock: Bool
      let quietMirror: Bool
      let mirrored: Bool
      let expected: Bool
    }
    let notifyCases: [NotifyCase] = [
      .init(
        name: "codex_follow_front", agent: "Codex", phase: .approve, mode: "跟随焦点", front: "Codex",
        locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: false),
      .init(
        name: "codex_follow_bg", agent: "Codex", phase: .approve, mode: "跟随焦点",
        front: "Antigravity", locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: true),
      .init(
        name: "codex_follow_en_nil", agent: "Codex", phase: .approve, mode: "follow focus",
        front: nil, locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: true),
      .init(
        name: "codex_notify_front", agent: "Codex", phase: .approve, mode: "通知我", front: "Codex",
        locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: true),
      .init(
        name: "codex_silent_bg", agent: "Codex", phase: .approve, mode: "完全静默", front: "DSH",
        locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: false),
      .init(
        name: "dsh_approve_front", agent: "DSH", phase: .approve, mode: "完全静默", front: "DSH",
        locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: true),
      .init(
        name: "antigravity_ask_front", agent: "Antigravity", phase: .ask, mode: "跟随焦点",
        front: "Antigravity", locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: true),
      .init(
        name: "antigravity_quiet_lock", agent: "Antigravity", phase: .failed, mode: "通知我",
        front: nil, locked: true, quietLock: true, quietMirror: false, mirrored: false,
        expected: false),
      .init(
        name: "antigravity_lock_allowed", agent: "Antigravity", phase: .done, mode: "通知我",
        front: nil, locked: true, quietLock: false, quietMirror: false, mirrored: false,
        expected: true),
      .init(
        name: "dsh_quiet_mirror", agent: "DSH", phase: .done, mode: "通知我", front: nil,
        locked: false, quietLock: false, quietMirror: true, mirrored: true,
        expected: false),
      .init(
        name: "codex_busy_suppressed", agent: "Codex", phase: .busy, mode: "通知我", front: nil,
        locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: false),
      .init(
        name: "antigravity_ready_suppressed", agent: "Antigravity", phase: .ready, mode: "通知我",
        front: nil, locked: false, quietLock: false, quietMirror: false, mirrored: false,
        expected: false),
    ]
    var failures: [String] = []
    for c in notifyCases {
      let actual = shouldNotify(
        agent: c.agent, phase: c.phase, mode: c.mode, front: c.front, locked: c.locked,
        quietLock: c.quietLock, quietMirror: c.quietMirror, mirrored: c.mirrored)
      if actual != c.expected { failures.append(c.name) }
    }
    return failures
  }
}
