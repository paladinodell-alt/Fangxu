import SwiftUI
import Combine
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import Darwin

// MARK: - Service

final class CodexHookService {
    let homeDirectory: URL
    let binaryPath: String

    init(
        homeDirectory: URL = base.deletingLastPathComponent(),
        binaryPath: String = CodexHookConstants.binaryPath
    ) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.binaryPath = binaryPath
    }

    var codexDirectoryURL: URL {
        homeDirectory.appendingPathComponent("CodexQuota", isDirectory: true)
    }

    var hooksFileURL: URL {
        codexDirectoryURL.appendingPathComponent("hooks.json", isDirectory: false)
    }

    func diagnose() -> CodexHookDiagnosis {
        let binary = binaryStatus()
        do {
            let directoryFD = try openExistingCodexDirectory()
            defer {
                if let directoryFD {
                    close(directoryFD)
                }
            }
            let inspection = inspect(codexDirectoryFD: directoryFD)
            return makeDiagnosis(inspection, binary: binary)
        } catch let error as CodexHookError {
            var inspection = Inspection()
            inspection.issue = error.code
            inspection.issueMessage = error.message
            inspection.pathSafe = error.code != .codexDirectorySymlink &&
                error.code != .codexDirectoryNotDirectory
            return makeDiagnosis(inspection, binary: binary)
        } catch {
            var inspection = Inspection()
            inspection.issue = .codexDirectoryUnreadable
            inspection.issueMessage = hookErrorMessage(.codexDirectoryUnreadable)
            inspection.pathSafe = false
            return makeDiagnosis(inspection, binary: binary)
        }
    }

    func apply(expected baseline: CodexHookBaseline) throws -> CodexHookAppliedChange? {
        guard binaryStatus().executable else { throw hookError(.binaryUnavailable) }
        let directoryFD = try openOrCreateCodexDirectory()
        defer { close(directoryFD) }

        let locked = flock(directoryFD, LOCK_EX | LOCK_NB) == 0
        guard locked else { throw hookError(.externalModification) }
        defer {
            if locked {
                _ = flock(directoryFD, LOCK_UN)
            }
        }

        let inspection = inspect(codexDirectoryFD: directoryFD)
        if let issue = inspection.issue {
            throw hookError(issue, inspection.issueMessage)
        }
        guard let fingerprint = inspection.fingerprint,
              let previewDigest = inspection.previewDigest else {
            throw hookError(.previewStale)
        }
        guard fingerprint == baseline.fingerprint else {
            throw hookError(.externalModification)
        }
        guard previewDigest == baseline.previewDigest,
              inspection.changedEvents == baseline.changedEvents else {
            throw hookError(.previewStale)
        }
        guard !inspection.changedEvents.isEmpty else {
            return nil
        }
        // The executable can disappear after a successful preview.
        guard binaryStatus().executable else { throw hookError(.binaryUnavailable) }

        let permissions: mode_t = fingerprint.exists
            ? mode_t(fingerprint.mode & UInt16(0o777))
            : 0o600

        var backupName: String?
        var committed = false

        do {
            if fingerprint.exists {
                backupName = try createBackup(directoryFD: directoryFD, data: inspection.originalBytes)
            }
            let after = try atomicWriteLocked(
                directoryFD: directoryFD,
                data: inspection.planBytes,
                expected: fingerprint,
                permissions: permissions,
                mismatchIssue: .externalModification,
                committed: &committed
            )
            return CodexHookAppliedChange(
                backupName: backupName,
                before: fingerprint,
                after: after,
                changedEvents: inspection.changedEvents,
                createdFile: !fingerprint.exists,
                permissionRequestPreserved: inspection.permissionRequestPreserved
            )
        } catch {
            if !committed, let backupName {
                _ = unlinkatPath(directoryFD: directoryFD, name: backupName)
            }
            if let error = error as? CodexHookError {
                throw error
            }
            throw hookError(.writeFailed)
        }
    }

    func rollback(_ change: CodexHookAppliedChange) throws {
        guard let directoryFD = try openExistingCodexDirectory() else {
            throw hookError(.rollbackRejected)
        }
        defer { close(directoryFD) }

        let locked = flock(directoryFD, LOCK_EX | LOCK_NB) == 0
        guard locked else { throw hookError(.externalModification) }
        defer {
            if locked {
                _ = flock(directoryFD, LOCK_UN)
            }
        }

        let current: FileFingerprint?
        do {
            current = try readHooks(directoryFD: directoryFD).fingerprint
        } catch {
            throw hookError(.rollbackRejected)
        }
        guard let current, current == change.after else {
            throw hookError(.rollbackRejected)
        }

        if change.before.exists {
            guard let backupName = change.backupName,
                  isValidBackupName(backupName) else {
                throw hookError(.rollbackBackupUnavailable)
            }
            let backup: (data: Data, fingerprint: FileFingerprint)
            do {
                backup = try readBackup(directoryFD: directoryFD, name: backupName)
            } catch let error as CodexHookError {
                throw error
            } catch {
                throw hookError(.rollbackBackupInvalid)
            }
            guard backup.fingerprint.sha256 == change.before.sha256,
                  backup.fingerprint.size == change.before.size else {
                throw hookError(.rollbackBackupInvalid)
            }

            let permissions = mode_t(change.before.mode & UInt16(0o777))
            var committed = false
            do {
                _ = try atomicWriteLocked(
                    directoryFD: directoryFD,
                    data: backup.data,
                    expected: change.after,
                    permissions: permissions,
                    mismatchIssue: .rollbackRejected,
                    committed: &committed
                )
            } catch let error as CodexHookError {
                if error.code == .writeFailed {
                    throw hookError(.rollbackWriteFailed)
                }
                throw error
            }
        } else {
            guard unlinkatPath(directoryFD: directoryFD, name: "hooks.json") == 0 else {
                throw hookError(.rollbackWriteFailed)
            }
            guard fsync(directoryFD) == 0 else {
                throw hookError(.rollbackWriteFailed)
            }
        }
    }

    func makeReport(from diagnosis: CodexHookDiagnosis, generatedAt: Date = Date()) -> CodexHookReport {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        let overallStatus: String
        if diagnosis.issue != nil {
            overallStatus = "refused"
        } else if !diagnosis.binaryExecutable {
            overallStatus = "binaryUnavailable"
        } else if diagnosis.events.contains(where: { $0.state == .blocked }) {
            overallStatus = "reviewRequired"
        } else if !diagnosis.changedEvents.isEmpty {
            overallStatus = "repairAvailable"
        } else if diagnosis.permissionRequestPreserved {
            overallStatus = "permissionPreserved"
        } else {
            overallStatus = "healthy"
        }

        let registeredCount = diagnosis.events.filter { $0.hasNexusHook }.count

        return CodexHookReport(
            schema: "nexus-island.codex-hooks-report.v1",
            generatedAt: formatter.string(from: generatedAt),
            target: "~/.codex/hooks.json",
            overallStatus: overallStatus,
            issueCode: diagnosis.issue?.rawValue,
            checks: CodexHookReportChecks(
                fileExists: diagnosis.fileExists,
                pathSafe: diagnosis.pathSafe,
                parseable: diagnosis.parseable,
                binaryExists: diagnosis.binaryExists,
                binaryExecutable: diagnosis.binaryExecutable
            ),
            summary: CodexHookReportSummary(
                knownEventCount: CodexHookConstants.knownEvents.count,
                pendingEventCount: diagnosis.changedEvents.count,
                pendingEvents: diagnosis.changedEvents,
                registeredEventCount: registeredCount,
                preservedPermissionRequest: diagnosis.permissionRequestPreserved,
                totalForeignHookCount: diagnosis.totalForeignHookCount,
                otherRootKeyCount: diagnosis.otherRootKeyCount,
                unknownHookEventCount: diagnosis.unknownHookEventCount
            ),
            events: diagnosis.events
        )
    }

    // MARK: Diagnosis internals

    private struct Inspection {
        var fileExists = false
        var pathSafe = true
        var parseable = false
        var issue: CodexHookIssueCode?
        var issueMessage: String?
        var fingerprint: FileFingerprint?
        var originalBytes = Data()
        var planBytes = Data()
        var previewDigest: String?
        var events: [CodexHookEventDiagnosis] = []
        var changedEvents: [String] = []
        var permissionRequestPreserved = false
        var otherRootKeyCount = 0
        var unknownHookEventCount = 0
        var totalForeignHookCount = 0
    }

    private func inspect(codexDirectoryFD: Int32?) -> Inspection {
        var inspection = Inspection()

        guard let directoryFD = codexDirectoryFD else {
            inspection.fileExists = false
            inspection.pathSafe = true
            inspection.parseable = true
            inspection.fingerprint = .missing
            inspection.originalBytes = Data()
            do {
                try plan(root: .object([:]), into: &inspection)
            } catch let error as CodexHookError {
                inspection.issue = error.code
                inspection.issueMessage = error.message
            } catch {
                inspection.issue = .invalidJSON
                inspection.issueMessage = hookErrorMessage(.invalidJSON)
            }
            return inspection
        }

        let read: (exists: Bool, data: Data, fingerprint: FileFingerprint?)
        do {
            read = try readHooks(directoryFD: directoryFD)
        } catch let error as CodexHookError {
            inspection.issue = error.code
            inspection.issueMessage = error.message
            inspection.fileExists = true
            inspection.pathSafe = error.code != .hooksFileSymlink &&
                error.code != .hooksFileNotRegular
            return inspection
        } catch {
            inspection.issue = .hooksFileUnreadable
            inspection.issueMessage = hookErrorMessage(.hooksFileUnreadable)
            inspection.fileExists = true
            return inspection
        }

        inspection.fileExists = read.exists
        inspection.originalBytes = read.data
        inspection.fingerprint = read.fingerprint ?? .missing
        inspection.pathSafe = true

        if read.exists {
            do {
                var parser = try StrictJSONParser(data: read.data)
                let root = try parser.parse()
                inspection.parseable = true
                try plan(root: root, into: &inspection)
            } catch let failure as JSONParseFailure {
                inspection.parseable = false
                let code: CodexHookIssueCode
                switch failure {
                case .invalidUTF8:
                    code = .invalidUTF8
                case .invalidJSON:
                    code = .invalidJSON
                case .duplicateKey:
                    code = .duplicateJSONKey
                }
                inspection.issue = code
                inspection.issueMessage = hookErrorMessage(code)
            } catch let error as CodexHookError {
                inspection.issue = error.code
                inspection.issueMessage = error.message
            } catch {
                inspection.issue = .invalidJSON
                inspection.issueMessage = hookErrorMessage(.invalidJSON)
            }
        } else {
            inspection.parseable = true
            do {
                try plan(root: .object([:]), into: &inspection)
            } catch let error as CodexHookError {
                inspection.issue = error.code
                inspection.issueMessage = error.message
            } catch {
                inspection.issue = .invalidJSON
                inspection.issueMessage = hookErrorMessage(.invalidJSON)
            }
        }

        return inspection
    }

    private func plan(root: JSONValue, into inspection: inout Inspection) throws {
        guard case .object(var rootObject) = root else {
            throw hookError(.rootNotObject)
        }

        var hooksObject: [String: JSONValue]
        if let hooksValue = rootObject["hooks"] {
            guard case .object(let object) = hooksValue else {
                throw hookError(.hooksNotObject)
            }
            hooksObject = object
        } else {
            hooksObject = [:]
        }

        inspection.otherRootKeyCount = rootObject.keys.filter { $0 != "hooks" }.count
        let knownSet = Set(CodexHookConstants.knownEvents)
        inspection.unknownHookEventCount = hooksObject.keys.filter { !knownSet.contains($0) }.count

        var events: [CodexHookEventDiagnosis] = []
        var changedEvents: [String] = []
        var permissionRequestPreserved = false
        var totalForeignHookCount = 0

        for event in CodexHookConstants.knownEvents {
            let existing: [JSONValue]
            if let value = hooksObject[event] {
                guard case .array(let array) = value else {
                    throw hookError(.eventNotArray)
                }
                existing = array
            } else {
                existing = []
            }

            let scanned = try scanEventArray(existing, event: event)
            totalForeignHookCount += scanned.foreignHookCount

            if scanned.hasNexusHook {
                // Rewrite only a single exact owned legacy callback. Keep
                // every matcher, timeout and unrelated hook intact; approval
                // coexistence or duplicate owned callbacks must be reviewed.
                if scanned.ownedCount == 1 && scanned.legacyCount == 1 &&
                    (event != CodexHookConstants.permissionRequestEvent || scanned.foreignHookCount == 0) {
                    let updated = migrateOwnedEntries(existing)
                    hooksObject[event] = .array(updated)
                    changedEvents.append(event)
                    events.append(CodexHookEventDiagnosis(event:event,state:.willMigrate,
                        hasNexusHook:true,foreignHookCount:scanned.foreignHookCount,willChange:true))
                    continue
                }
                if scanned.ownedCount > 1 || (event == CodexHookConstants.permissionRequestEvent &&
                    scanned.foreignHookCount > 0) {
                    permissionRequestPreserved = permissionRequestPreserved || event == CodexHookConstants.permissionRequestEvent
                    events.append(CodexHookEventDiagnosis(event:event,state:.blocked,hasNexusHook:true,
                        foreignHookCount:scanned.foreignHookCount,willChange:false))
                    continue
                }
                events.append(CodexHookEventDiagnosis(
                    event: event,
                    state: .alreadyRegistered,
                    hasNexusHook: true,
                    foreignHookCount: scanned.foreignHookCount,
                    willChange: false
                ))
                continue
            }

            if event == CodexHookConstants.permissionRequestEvent && !existing.isEmpty {
                permissionRequestPreserved = true
                events.append(CodexHookEventDiagnosis(
                    event: event,
                    state: .permissionRequestPreserved,
                    hasNexusHook: false,
                    foreignHookCount: scanned.foreignHookCount,
                    willChange: false
                ))
                continue
            }

            let state: CodexHookEventState = existing.isEmpty ? .willAdd : .willAppend
            var updated = existing
            updated.append(CodexHookConstants.ourGroup(for: event))
            hooksObject[event] = .array(updated)
            changedEvents.append(event)

            events.append(CodexHookEventDiagnosis(
                event: event,
                state: state,
                hasNexusHook: false,
                foreignHookCount: scanned.foreignHookCount,
                willChange: true
            ))
        }

        rootObject["hooks"] = .object(hooksObject)
        let serialized = JSONValue.object(rootObject).serialized(pretty: true) + "\n"
        let planData = Data(serialized.utf8)

        inspection.events = events
        inspection.changedEvents = changedEvents
        inspection.permissionRequestPreserved = permissionRequestPreserved
        inspection.totalForeignHookCount = totalForeignHookCount
        inspection.planBytes = planData
        inspection.previewDigest = sha256Hex(planData)
    }

    private func scanEventArray(
        _ array: [JSONValue],
        event: String
    ) throws -> (hasNexusHook: Bool, foreignHookCount: Int, ownedCount: Int, legacyCount: Int) {
        var hasNexusHook = false
        var foreignHookCount = 0
        var ownedCount = 0
        var legacyCount = 0

        for groupValue in array {
            guard case .object(let group) = groupValue else {
                throw hookError(.hookGroupNotObject)
            }
            guard let hooksValue = group["hooks"] else {
                continue
            }
            guard case .array(let hookList) = hooksValue else {
                throw hookError(.hookListNotArray)
            }
            for hookValue in hookList {
                guard case .object(let hook) = hookValue else {
                    throw hookError(.hookNotObject)
                }
                if isNexusHook(hook) {
                    hasNexusHook = true
                    ownedCount += 1
                    if case .string(let command)? = hook["command"], command != CodexHookConstants.expectedCommand {
                        legacyCount += 1
                    }
                } else {
                    foreignHookCount += 1
                }
            }
        }

        return (hasNexusHook, foreignHookCount, ownedCount, legacyCount)
    }

    private func isNexusHook(_ hook: [String: JSONValue]) -> Bool {
        guard case .string("command")? = hook["type"],
              let commandValue = hook["command"],
              case .string(let command) = commandValue else {
            return false
        }
        return command == CodexHookConstants.expectedCommand
    }

    private func migrateOwnedEntries(_ array: [JSONValue]) -> [JSONValue] {
        array.map { groupValue in
            guard case .object(var group) = groupValue, case .array(let hooks)? = group["hooks"] else { return groupValue }
            group["hooks"] = .array(hooks.map { value in
                guard case .object(var hook) = value, isNexusHook(hook) else { return value }
                hook["command"] = .string(CodexHookConstants.expectedCommand)
                return .object(hook)
            })
            return .object(group)
        }
    }

    private func makeDiagnosis(
        _ inspection: Inspection,
        binary: (exists: Bool, executable: Bool)
    ) -> CodexHookDiagnosis {
        let events: [CodexHookEventDiagnosis]
        if inspection.issue != nil && inspection.events.isEmpty {
            events = CodexHookConstants.knownEvents.map { event in
                CodexHookEventDiagnosis(
                    event: event,
                    state: .blocked,
                    hasNexusHook: false,
                    foreignHookCount: 0,
                    willChange: false
                )
            }
        } else {
            events = inspection.events
        }

        let baseline: CodexHookBaseline?
        if inspection.issue == nil,
           let fingerprint = inspection.fingerprint,
           let previewDigest = inspection.previewDigest {
            baseline = CodexHookBaseline(
                fingerprint: fingerprint,
                previewDigest: previewDigest,
                changedEvents: inspection.changedEvents
            )
        } else {
            baseline = nil
        }

        return CodexHookDiagnosis(
            fileExists: inspection.fileExists,
            pathSafe: inspection.pathSafe,
            parseable: inspection.parseable,
            issue: inspection.issue,
            issueMessage: inspection.issueMessage,
            binaryExists: binary.exists,
            binaryExecutable: binary.executable,
            events: events,
            changedEvents: inspection.changedEvents,
            permissionRequestPreserved: inspection.permissionRequestPreserved,
            otherRootKeyCount: inspection.otherRootKeyCount,
            unknownHookEventCount: inspection.unknownHookEventCount,
            totalForeignHookCount: inspection.totalForeignHookCount,
            baseline: baseline
        )
    }

    private func binaryStatus() -> (exists: Bool, executable: Bool) {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        let path = binaryPath
        let exists = fileManager.fileExists(atPath: path, isDirectory: &isDirectory) &&
            !isDirectory.boolValue
        let executable = exists && fileManager.isExecutableFile(atPath: path)
        return (exists, executable)
    }

    // MARK: Typed POSIX helpers

    private func fileType(_ status: stat) -> mode_t {
        status.st_mode & mode_t(0o170000)
    }

    private func isRegular(_ status: stat) -> Bool {
        fileType(status) == mode_t(0o100000)
    }

    private func isDirectory(_ status: stat) -> Bool {
        fileType(status) == mode_t(0o040000)
    }

    private func isSymlink(_ status: stat) -> Bool {
        fileType(status) == mode_t(0o120000)
    }

    private func openPath(_ path: String, flags: Int32, mode: mode_t = 0) -> Int32 {
        path.withCString { open($0, flags, mode) }
    }

    private func openatPath(
        directoryFD: Int32,
        name: String,
        flags: Int32,
        mode: mode_t = 0
    ) -> Int32 {
        name.withCString { openat(directoryFD, $0, flags, mode) }
    }

    private func renameatPath(directoryFD: Int32, old: String, new: String) -> Int32 {
        old.withCString { oldPointer in
            new.withCString { newPointer in
                renameat(directoryFD, oldPointer, directoryFD, newPointer)
            }
        }
    }

    private func linkatPath(directoryFD: Int32, old: String, new: String) -> Int32 {
        old.withCString { oldPointer in
            new.withCString { newPointer in
                linkat(directoryFD, oldPointer, directoryFD, newPointer, 0)
            }
        }
    }

    private func unlinkatPath(directoryFD: Int32, name: String) -> Int32 {
        name.withCString { unlinkat(directoryFD, $0, 0) }
    }

    private func openExistingCodexDirectory() throws -> Int32? {
        let path = codexDirectoryURL.path
        var status = stat()
        let lstatResult = path.withCString { lstat($0, &status) }
        if lstatResult != 0 {
            if errno == ENOENT {
                return nil
            }
            throw hookError(.codexDirectoryUnreadable)
        }
        if isSymlink(status) {
            throw hookError(.codexDirectorySymlink)
        }
        if !isDirectory(status) {
            throw hookError(.codexDirectoryNotDirectory)
        }

        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let descriptor = openPath(path, flags: flags)
        if descriptor < 0 {
            switch errno {
            case ELOOP:
                throw hookError(.codexDirectorySymlink)
            case ENOTDIR:
                throw hookError(.codexDirectoryNotDirectory)
            case ENOENT:
                return nil
            default:
                throw hookError(.codexDirectoryUnreadable)
            }
        }

        var descriptorStatus = stat()
        guard fstat(descriptor, &descriptorStatus) == 0, isDirectory(descriptorStatus) else {
            close(descriptor)
            throw hookError(.codexDirectoryNotDirectory)
        }
        return descriptor
    }

    private func openOrCreateCodexDirectory() throws -> Int32 {
        if let descriptor = try openExistingCodexDirectory() {
            return descriptor
        }

        let path = codexDirectoryURL.path
        let mkdirResult = path.withCString { mkdir($0, 0o700) }
        if mkdirResult != 0 && errno != EEXIST {
            throw hookError(.codexDirectoryCreationFailed)
        }

        guard let descriptor = try openExistingCodexDirectory() else {
            throw hookError(.codexDirectoryCreationFailed)
        }
        return descriptor
    }

    // MARK: File IO

    private func readHooks(
        directoryFD: Int32
    ) throws -> (exists: Bool, data: Data, fingerprint: FileFingerprint?) {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let descriptor = openatPath(
            directoryFD: directoryFD,
            name: "hooks.json",
            flags: flags
        )
        if descriptor < 0 {
            switch errno {
            case ENOENT:
                return (false, Data(), nil)
            case ELOOP:
                throw hookError(.hooksFileSymlink)
            default:
                throw hookError(.hooksFileUnreadable)
            }
        }
        defer { close(descriptor) }

        var before = stat()
        guard fstat(descriptor, &before) == 0 else {
            throw hookError(.hooksFileUnreadable)
        }
        if !isRegular(before) {
            throw hookError(.hooksFileNotRegular)
        }

        let data = try readAllData(descriptor: descriptor)

        var after = stat()
        guard fstat(descriptor, &after) == 0 else {
            throw hookError(.hooksFileUnreadable)
        }
        guard stableStat(before, after), Int64(data.count) == after.st_size else {
            throw hookError(.externalModification)
        }

        return (true, data, makeFingerprint(after, data: data))
    }

    private func readBackup(
        directoryFD: Int32,
        name: String
    ) throws -> (data: Data, fingerprint: FileFingerprint) {
        guard isValidBackupName(name) else {
            throw hookError(.rollbackBackupUnavailable)
        }

        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let descriptor = openatPath(directoryFD: directoryFD, name: name, flags: flags)
        guard descriptor >= 0 else {
            throw hookError(.rollbackBackupUnavailable)
        }
        defer { close(descriptor) }

        var before = stat()
        guard fstat(descriptor, &before) == 0, isRegular(before) else {
            throw hookError(.rollbackBackupInvalid)
        }

        let data: Data
        do {
            data = try readAllData(descriptor: descriptor)
        } catch {
            throw hookError(.rollbackBackupInvalid)
        }

        var after = stat()
        guard fstat(descriptor, &after) == 0,
              stableStat(before, after),
              Int64(data.count) == after.st_size else {
            throw hookError(.rollbackBackupInvalid)
        }

        return (data, makeFingerprint(after, data: data))
    }

    private func readAllData(descriptor: Int32) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return read(descriptor, baseAddress, rawBuffer.count)
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                throw hookError(.hooksFileUnreadable)
            }
            if count == 0 {
                break
            }
            guard result.count + count <= 4 * 1024 * 1024 else { throw hookError(.hooksFileUnreadable) }
            result.append(contentsOf: buffer[0..<count])
        }

        return result
    }

    private func writeAll(descriptor: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return
            }
            var offset = 0
            while offset < data.count {
                let written = write(descriptor, baseAddress + offset, data.count - offset)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw hookError(.writeFailed)
                }
                if written == 0 {
                    throw hookError(.writeFailed)
                }
                offset += written
            }
        }
    }

    private func createBackup(directoryFD: Int32, data: Data) throws -> String {
        let name = "hooks.json.fangxu-public-backup-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.lowercased()).json"
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let descriptor = openatPath(
            directoryFD: directoryFD,
            name: name,
            flags: flags,
            mode: 0o600
        )
        guard descriptor >= 0 else {
            throw hookError(.backupCreationFailed)
        }

        var shouldUnlink = true
        defer {
            close(descriptor)
            if shouldUnlink {
                _ = unlinkatPath(directoryFD: directoryFD, name: name)
            }
        }

        do {
            try writeAll(descriptor: descriptor, data: data)
            if fchmod(descriptor, 0o600) != 0 {
                throw hookError(.backupCreationFailed)
            }
            if fsync(descriptor) != 0 {
                throw hookError(.backupCreationFailed)
            }
            if fsync(directoryFD) != 0 {
                throw hookError(.backupCreationFailed)
            }
        } catch let error as CodexHookError {
            if error.code == .backupCreationFailed {
                throw error
            }
            throw hookError(.backupCreationFailed)
        } catch {
            throw hookError(.backupCreationFailed)
        }

        shouldUnlink = false
        return name
    }

    private func atomicWriteLocked(
        directoryFD: Int32,
        data: Data,
        expected: FileFingerprint,
        permissions: mode_t,
        mismatchIssue: CodexHookIssueCode,
        committed: inout Bool
    ) throws -> FileFingerprint {
        let tempName = ".hooks.json.fangxu-public-tmp-\(UUID().uuidString.lowercased())"
        var tempExists = true
        defer {
            if tempExists {
                _ = unlinkatPath(directoryFD: directoryFD, name: tempName)
            }
        }

        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let descriptor = openatPath(
            directoryFD: directoryFD,
            name: tempName,
            flags: flags,
            mode: permissions
        )
        guard descriptor >= 0 else {
            throw hookError(.writeFailed)
        }

        var descriptorOpen = true
        defer {
            if descriptorOpen {
                close(descriptor)
            }
        }

        do {
            try writeAll(descriptor: descriptor, data: data)
            if fchmod(descriptor, permissions) != 0 {
                throw hookError(.writeFailed)
            }
            if fsync(descriptor) != 0 {
                throw hookError(.writeFailed)
            }
            close(descriptor)
            descriptorOpen = false
        } catch let error as CodexHookError {
            throw error
        } catch {
            throw hookError(.writeFailed)
        }

        let current = try readHooks(directoryFD: directoryFD).fingerprint
        let matches: Bool
        if expected.exists {
            matches = current == expected
        } else {
            matches = current == nil
        }
        guard matches else {
            throw hookError(mismatchIssue)
        }

        if expected.exists {
            guard renameatPath(
                directoryFD: directoryFD,
                old: tempName,
                new: "hooks.json"
            ) == 0 else {
                throw hookError(.writeFailed)
            }
            committed = true
            tempExists = false
        } else {
            let linkResult = linkatPath(
                directoryFD: directoryFD,
                old: tempName,
                new: "hooks.json"
            )
            if linkResult != 0 {
                if errno == EEXIST {
                    throw hookError(mismatchIssue)
                }
                throw hookError(.writeFailed)
            }
            committed = true
            _ = unlinkatPath(directoryFD: directoryFD, name: tempName)
            tempExists = false
        }

        guard fsync(directoryFD) == 0 else {
            throw hookError(.writeFailed)
        }

        let expectedHash = sha256Hex(data)
        let afterRead: (exists: Bool, data: Data, fingerprint: FileFingerprint?)
        do {
            afterRead = try readHooks(directoryFD: directoryFD)
        } catch {
            throw hookError(mismatchIssue)
        }
        guard let after = afterRead.fingerprint,
              after.sha256 == expectedHash,
              after.size == Int64(data.count) else {
            throw hookError(mismatchIssue)
        }
        return after
    }

    // MARK: Fingerprints

    private func stableStat(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev &&
            first.st_ino == second.st_ino &&
            first.st_size == second.st_size &&
            first.st_mode == second.st_mode &&
            first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec &&
            first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
    }

    private func makeFingerprint(_ status: stat, data: Data) -> FileFingerprint {
        FileFingerprint(
            exists: true,
            sha256: sha256Hex(data),
            size: Int64(status.st_size),
            modificationSeconds: Int64(status.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(status.st_mtimespec.tv_nsec),
            inode: UInt64(status.st_ino),
            device: UInt64(status.st_dev),
            mode: UInt16(status.st_mode & mode_t(0o7777))
        )
    }

    private func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func isValidBackupName(_ name: String) -> Bool {
        name.hasPrefix("hooks.json.fangxu-public-backup-") &&
            name.hasSuffix(".json") &&
            !name.contains("/") &&
            !name.contains("\\") &&
            name.count < 200
    }
}
