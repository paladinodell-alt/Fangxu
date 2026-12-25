// MARK: - 功能模块：运行数据路径
// 职责：为业务存储提供统一 Application Support 路径及兼容迁移入口。
// 主要入口：AppDataDirectory.fileURL
// 数据与边界：运行数据与源码/安装包分离；目录整理和删除旧 App 不删除账号、便签及统计账本。
// 维护索引：../docs/功能索引.md；注释整理不改变运行逻辑。

import Foundation
import CoreFoundation
import CryptoKit
import Darwin

#if canImport(IslandKit)
import IslandKit
#endif

/// Product namespace is supplied by the single ProductIdentity configuration.
/// Old data is never read/written by runtime stores. The explicit migration
/// command copies and verifies the whole legacy dataset before normal launch.
enum AppDataDirectory {
    static let currentDirectoryName = ProductIdentity.applicationSupportDirectoryName

    static var baseURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    static var directoryURL: URL {
        baseURL.appendingPathComponent(currentDirectoryName, isDirectory: true)
    }

    /// Compatibility parameter retained for existing callers; no lazy per-file copy.
    static func fileURL(named name: String, migrateLegacy: Bool = true) -> URL {
        directoryURL.appendingPathComponent(name, isDirectory: false)
    }

    /// Called before normal application startup (not CLI bridge or self-tests).
    /// A completed marker avoids even querying the legacy preference domain.
    /// Create/validate the public root and refuse any symbolic link or non-owner
    /// member. Normal startup stops before any store or collector is created.
    static var migrationBlockReason: String? {
        let root = directoryURL
        let manager = FileManager.default
        let blocked = "公开版数据目录不安全，未启动或读取其他版本数据。"
        do {
            var st = stat()
            if lstat(root.path, &st) != 0 {
                guard errno == ENOENT else { return blocked }
                try manager.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            }
            guard lstat(root.path,&st) == 0, st.st_mode & S_IFMT == S_IFDIR,
                  st.st_uid == getuid(), st.st_mode & 0o077 == 0,
                  root.standardizedFileURL.path == root.resolvingSymlinksInPath().path else { return blocked }
            guard let entries = manager.enumerator(at:root, includingPropertiesForKeys:[],options:[]) else { return blocked }
            for case let file as URL in entries {
                guard lstat(file.path,&st) == 0, st.st_uid == getuid(),
                      (st.st_mode & S_IFMT == S_IFDIR || st.st_mode & S_IFMT == S_IFREG),
                      st.st_mode & 0o022 == 0,
                      st.st_mode & S_IFMT != S_IFREG || st.st_nlink == 1 else { return blocked }
            }
            return nil
        } catch { return blocked }
    }
}

// Timing ledgers retain the last validated file before every update.
// A failed read may use a validated backup for display, but blocks all writes.
final class ActivityLedgerStorage {
    private let url: URL
    // 不把整份历史 JSON 留在内存。实际保存时再读取旧内容并校验，仍以原字节备份。
    private var validatedDigest: SHA256.Digest?
    private(set) var issue: String?
    var backupURL: URL { url.deletingPathExtension().appendingPathExtension("backup.json") }

    enum Failure: LocalizedError {
        case blocked(String)
        var errorDescription: String? {
            if case .blocked(let message) = self { return message }
            return nil
        }
    }

    init(url: URL) { self.url = url }

    func load<T: Decodable>(_ type: T.Type, validate: (T) throws -> Void = { _ in }) -> T? {
        do {
            let data: Data
            do { data = try PublicSourceSafety.readRegular(url) }
            catch CocoaError.fileReadNoSuchFile {
                guard FileManager.default.fileExists(atPath: backupURL.path) else { return nil }
                throw Failure.blocked("主记录缺失")
            }
            let value = try JSONDecoder().decode(type, from: data)
            try validate(value)
            validatedDigest = SHA256.hash(data: data)
            return value
        } catch {
            issue = "\(url.lastPathComponent) 读取失败，已暂停保存并保留原文件。"
            if let data = try? PublicSourceSafety.readRegular(backupURL),
               let backup = try? JSONDecoder().decode(type, from: data),
               (try? validate(backup)) != nil {
                issue = "\(url.lastPathComponent) 读取失败，已载入备份供查看；保存已暂停。"
                return backup
            }
            return nil
        }
    }

    func checkWritable() throws {
        if let issue { throw Failure.blocked(issue) }
    }

    func save<T: Encodable>(_ value: T) throws {
        try checkWritable()
        do {
            let current: Data?
            do { current = try PublicSourceSafety.readRegular(url) }
            catch CocoaError.fileReadNoSuchFile { current = nil }
            guard current.map({ SHA256.hash(data: $0) }) == validatedDigest else {
                throw Failure.blocked("记录在读取后被修改，已暂停保存以保留原文件。")
            }
            let next = try JSONEncoder().encode(value)
            let manager = FileManager.default
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            if let current {
                try PublicSourceSafety.writeRegular(current, to: backupURL)
            }
            try PublicSourceSafety.writeRegular(next, to: url)
            validatedDigest = SHA256.hash(data: next)
        } catch {
            issue = "\(url.lastPathComponent) 保存失败，已暂停后续写入。\(error.localizedDescription)"
            throw error
        }
    }
}
