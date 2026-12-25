import Foundation

// MARK: - 1. Approval Risk Analyzer (高危命令标红)

struct ApprovalRiskAssessment: Equatable {
  let label: String
  let reason: String
}

enum ApprovalRiskAnalyzer {
  private static let rules: [(pattern: String, reason: String)] = [
    (#"(?:^|[\s;&|])rm\s+[^\n]*(?:-[a-zA-Z]*[rRfF]|--recursive|--force)"#, "递归或强制删除文件"),
    (#"(?:^|[\s;&|])(?:rmdir|unlink|shred|srm)\b"#, "删除文件或目录"),
    (#"(?:^|[\s;&|])git\s+reset\s+--hard\b"#, "硬重置将丢弃未提交改动"),
    (#"(?:^|[\s;&|])git\s+push\s+[^\n]*(?:--force(?:-with-lease)?|-f\b)"#, "强制推送远端分支"),
    (#"(?:^|[\s;&|])git\s+clean\s+[^\n]*-[a-zA-Z]*f"#, "强制清理未跟踪文件"),
    (#"(?:^|[\s;&|])git\s+(?:checkout|restore)\s+--\s*\."#, "丢弃工作区全部改动"),
    (#"(?:^|[\s;&|])git\s+branch\s+-D\b"#, "强制删除本地分支"),
    (#"(?:^|[\s;&|])sudo\b"#, "管理员提权命令"),
    (#"/Applications/[^\s]+\.app\b"#, "写入系统应用程序目录"),
    (#"(?:^|[\s;&|])(?:launchctl|diskutil|mkfs|dd\s+if=|nvram|csrutil)\b"#, "系统级配置或磁盘操作"),
    (#"(?:^|[\s;&|])(?:pkill\s+-9|killall|kill\s+-9)\b"#, "强制终止进程"),
    (#"(?:^|[\s;&|])chmod\s+[^\n]*777\b"#, "放开全局写权限"),
    (#"(?:^|[\s;&|])defaults\s+delete\b"#, "删除系统偏好配置"),
    (#"\b(?:DROP\s+TABLE|DROP\s+DATABASE|TRUNCATE\s+TABLE|DELETE\s+FROM)\b"#, "破坏性数据库操作"),
  ]

  private static let compiled = rules.compactMap { rule -> (NSRegularExpression, String)? in
    guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else { return nil }
    return (regex, rule.reason)
  }

  /// Classify only in the local producer before discarding waiting-event
  /// arguments. No command/paths/reason crosses the observational bridge.
  static func observe(_ input: Obj, tool: String) -> Bool {
    let args = input["tool_input"] as? Obj
    let command: String
    if let raw = args?["command"] as? String { command = String(raw.prefix(16_384)) }
    else if let raw = args?["command"] as? [String] {
      command = raw.prefix(64).map { String($0.prefix(256)) }.joined(separator: " ")
    } else { command = "" }
    let paths = ["file_path", "path", "target_path", "TargetFile"].compactMap {
      (args?[$0] as? String).map { String($0.prefix(512)) }
    }
    let detail = (input["detail"] as? String).map { String($0.prefix(16_384)) } ?? ""
    return assess(detail: ([command, detail] + paths).joined(separator: "\n"), tool: tool) != nil
  }

  static func isHighRisk(_ item: Item) -> Bool {
    item.approvalHighRisk == true || assess(detail: item.detail, tool: item.tool) != nil
  }

  static func assess(detail: String, tool: String = "") -> ApprovalRiskAssessment? {
    let command = detail.first == "{" ? object(Data(detail.utf8))["command"] as? String : nil
    let combined = [tool, command ?? "", detail].filter { !$0.isEmpty }.joined(separator: "\n")
    guard !combined.isEmpty else { return nil }
    let range = NSRange(combined.startIndex..<combined.endIndex, in: combined)
    for (regex, reason) in compiled {
      if regex.firstMatch(in: combined, range: range) != nil {
        return ApprovalRiskAssessment(label: "高危", reason: reason)
      }
    }
    return nil
  }
}

