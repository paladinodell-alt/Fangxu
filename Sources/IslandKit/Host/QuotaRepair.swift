import Foundation

/// Results of the user's one-shot quota checks. Only verified new reads are healthy.
public enum QuotaRepairStatus: String, Equatable, Sendable {
    case idle, checking, healthy, partial, trustRequired, setupRequired, signInRequired, missingCLI, untrustedCLI, workspaceMissing, unsafeWorkspace, failed
}
public struct QuotaRepairResult: Equatable, Sendable {
    public var status: QuotaRepairStatus
    public var detail: String
    public var verifiedAt: Date?
    public init(_ status: QuotaRepairStatus = .idle, detail: String = "等待首次匹配", verifiedAt: Date? = nil) {
        self.status = status; self.detail = detail; self.verifiedAt = verifiedAt
    }
}
public struct QuotaRepairReport: Equatable, Sendable {
    public var codex: QuotaRepairResult
    public var antigravity: QuotaRepairResult
    public var mode: QuotaRepairMode?
    public var actionNotice: String?
    public var setupDirectory: String?
    public init(codex: QuotaRepairResult = .init(), antigravity: QuotaRepairResult = .init(),
                mode: QuotaRepairMode? = nil, actionNotice: String? = nil, setupDirectory: String? = nil) {
        self.codex = codex; self.antigravity = antigravity; self.mode = mode; self.actionNotice = actionNotice; self.setupDirectory = setupDirectory
    }
    public var isChecking: Bool { codex.status == .checking || antigravity.status == .checking }
}
public enum QuotaRepairMode: String, Equatable, Sendable { case match, repair }
