import SwiftUI
import Combine
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import Darwin

// MARK: - Models

struct FileFingerprint: Equatable, Sendable {
    let exists: Bool
    let sha256: String
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let inode: UInt64
    let device: UInt64
    let mode: UInt16

    static let missing = FileFingerprint(
        exists: false,
        sha256: "",
        size: 0,
        modificationSeconds: 0,
        modificationNanoseconds: 0,
        inode: 0,
        device: 0,
        mode: 0
    )
}

enum CodexHookIssueCode: String, Codable, Sendable {
    case codexDirectorySymlink
    case codexDirectoryNotDirectory
    case codexDirectoryUnreadable
    case codexDirectoryCreationFailed
    case hooksFileSymlink
    case hooksFileNotRegular
    case hooksFileUnreadable
    case invalidUTF8
    case invalidJSON
    case duplicateJSONKey
    case rootNotObject
    case hooksNotObject
    case eventNotArray
    case hookGroupNotObject
    case hookListNotArray
    case hookNotObject
    case externalModification
    case previewStale
    case binaryUnavailable
    case backupCreationFailed
    case writeFailed
    case rollbackRejected
    case rollbackBackupUnavailable
    case rollbackBackupInvalid
    case rollbackWriteFailed
}

func hookErrorMessage(_ code: CodexHookIssueCode) -> String {
    switch code {
    case .codexDirectorySymlink:
        return "公开版 CodexQuota 是符号链接，已拒绝读写。"
    case .codexDirectoryNotDirectory:
        return "公开版 CodexQuota 不是目录，已拒绝读写。"
    case .codexDirectoryUnreadable:
        return "无法读取 公开版 CodexQuota 目录。"
    case .codexDirectoryCreationFailed:
        return "无法创建 公开版 CodexQuota 目录。"
    case .hooksFileSymlink:
        return "hooks.json 是符号链接，已拒绝读写。"
    case .hooksFileNotRegular:
        return "hooks.json 不是普通文件，已拒绝读写。"
    case .hooksFileUnreadable:
        return "无法读取 hooks.json。"
    case .invalidUTF8:
        return "hooks.json 不是有效的 UTF-8 文本。"
    case .invalidJSON:
        return "hooks.json 不是有效的 JSON。"
    case .duplicateJSONKey:
        return "hooks.json 含有重复的 JSON 键。"
    case .rootNotObject:
        return "hooks.json 顶层必须是 JSON 对象。"
    case .hooksNotObject:
        return "hooks 字段必须是 JSON 对象。"
    case .eventNotArray:
        return "已知 hook 事件的值必须是数组。"
    case .hookGroupNotObject:
        return "hook 分组必须是 JSON 对象。"
    case .hookListNotArray:
        return "hook 分组内的 hooks 必须是数组。"
    case .hookNotObject:
        return "hook 条目必须是 JSON 对象。"
    case .externalModification:
        return "检测到 hooks.json 被外部修改，已拒绝写入。"
    case .previewStale:
        return "预览已过期，请重新诊断后再试。"
    case .binaryUnavailable:
        return "方序可执行文件已不可用，未写入 Hook；请重新诊断。"
    case .backupCreationFailed:
        return "无法创建备份，未写入任何更改。"
    case .writeFailed:
        return "写入 hooks.json 失败。"
    case .rollbackRejected:
        return "当前 hooks.json 与上次写入结果不一致，已拒绝回滚。"
    case .rollbackBackupUnavailable:
        return "找不到可用的备份文件。"
    case .rollbackBackupInvalid:
        return "备份文件无效，已拒绝回滚。"
    case .rollbackWriteFailed:
        return "回滚 hooks.json 失败。"
    }
}

func hookError(_ code: CodexHookIssueCode, _ message: String? = nil) -> CodexHookError {
    CodexHookError(code: code, message: message ?? hookErrorMessage(code))
}

struct CodexHookError: Error, Equatable, LocalizedError, Sendable {
    let code: CodexHookIssueCode
    let message: String

    var errorDescription: String? {
        message
    }
}

enum CodexHookEventState: String, Codable, Sendable {
    case blocked
    case willAdd
    case willAppend
    case willMigrate
    case alreadyRegistered
    case permissionRequestPreserved
}

struct CodexHookEventDiagnosis: Equatable, Sendable, Codable {
    let event: String
    let state: CodexHookEventState
    let hasNexusHook: Bool
    let foreignHookCount: Int
    let willChange: Bool
}

struct CodexHookBaseline: Equatable, Sendable {
    let fingerprint: FileFingerprint
    let previewDigest: String
    let changedEvents: [String]
}

struct CodexHookDiagnosis: Equatable, Sendable {
    let fileExists: Bool
    let pathSafe: Bool
    let parseable: Bool
    let issue: CodexHookIssueCode?
    let issueMessage: String?
    let binaryExists: Bool
    let binaryExecutable: Bool
    let events: [CodexHookEventDiagnosis]
    let changedEvents: [String]
    let permissionRequestPreserved: Bool
    let otherRootKeyCount: Int
    let unknownHookEventCount: Int
    let totalForeignHookCount: Int
    let baseline: CodexHookBaseline?

    var hasPendingChanges: Bool {
        issue == nil && !changedEvents.isEmpty
    }

    var canApply: Bool {
        binaryExecutable && issue == nil && baseline != nil && !changedEvents.isEmpty
    }
}

struct CodexHookAppliedChange: Equatable, Sendable {
    let backupName: String?
    let before: FileFingerprint
    let after: FileFingerprint
    let changedEvents: [String]
    let createdFile: Bool
    let permissionRequestPreserved: Bool
}

// MARK: - Report

struct CodexHookReportChecks: Codable, Equatable, Sendable {
    let fileExists: Bool
    let pathSafe: Bool
    let parseable: Bool
    let binaryExists: Bool
    let binaryExecutable: Bool
}

struct CodexHookReportSummary: Codable, Equatable, Sendable {
    let knownEventCount: Int
    let pendingEventCount: Int
    let pendingEvents: [String]
    let registeredEventCount: Int
    let preservedPermissionRequest: Bool
    let totalForeignHookCount: Int
    let otherRootKeyCount: Int
    let unknownHookEventCount: Int
}

struct CodexHookReport: Codable, Equatable, Sendable {
    let schema: String
    let generatedAt: String
    let target: String
    let overallStatus: String
    let issueCode: String?
    let checks: CodexHookReportChecks
    let summary: CodexHookReportSummary
    let events: [CodexHookEventDiagnosis]

    func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }
}
