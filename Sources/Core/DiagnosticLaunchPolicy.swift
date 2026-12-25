import Foundation

/// Explicit, fail-closed command-line diagnostic contract. A misspelled or
/// retired diagnostic must not fall through into a running production host.
enum DiagnosticLaunchPolicy {
    static let supported: Set<String> = [
        "--self-test-island", "--preview-island",
        "--self-test-token-boundary", "--self-test-token-large-log",
        "--self-test-token-durable-ledger", "--self-test-system-status", "--self-test-public-work-cursor",
    ]

    static func isDiagnostic(_ arguments: [String]) -> Bool {
        arguments.dropFirst().contains { supported.contains($0) }
    }

    static func unsupported(_ arguments: [String]) -> String? {
        arguments.dropFirst().first { argument in
            let reserved = ["--self-test", "--preview", "--export", "--acceptance-menu",
                            "--diagnose", "--reconcile-token", "--read-antigravity", "--show-window"]
                .contains { argument.hasPrefix($0) }
            return reserved && !supported.contains(argument)
        }
    }
}
