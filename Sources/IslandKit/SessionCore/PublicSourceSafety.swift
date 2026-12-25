import Foundation
import Darwin
import CryptoKit

/// Public collectors never open a symbolic link, hard-linked file, or
/// group/world-writable/non-owner log. Walk ancestors by descriptor, so replacing
/// a checked path with a symlink cannot redirect a subsequent open.
public enum PublicSourceSafety {
    public static func openRegular(_ url: URL) throws -> FileHandle {
        let parts = url.standardizedFileURL.pathComponents
        guard url.isFileURL, parts.count > 1, parts.first == "/",
              url.standardizedFileURL.path == url.path else { throw CocoaError(.fileReadNoPermission) }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { if fd >= 0 { Darwin.close(fd) } }
        for component in parts.dropFirst().dropLast() {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadNoPermission)
            }
            Darwin.close(fd)
            fd = next
        }
        let file = openat(fd, parts.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadNoPermission)
        }
        var st = stat()
        guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_uid == getuid(), st.st_mode & 0o022 == 0, st.st_nlink == 1 else {
            Darwin.close(file)
            throw CocoaError(.fileReadNoPermission)
        }
        return FileHandle(fileDescriptor:file,closeOnDealloc:true)
    }

    public static func readRegular(_ url: URL, maxBytes: Int = 64 * 1024 * 1024,
                                   allowed: () -> Bool = { true }) throws -> Data {
        guard maxBytes > 0, allowed() else { throw CocoaError(.userCancelled) }
        let handle = try openRegular(url)
        defer { try? handle.close() }
        var data = Data()
        while true {
            guard allowed() else { throw CocoaError(.userCancelled) }
            let chunk = try handle.read(upToCount:min(256 * 1024,maxBytes-data.count+1)) ?? Data()
            guard chunk.count <= maxBytes-data.count else { throw CocoaError(.fileReadTooLarge) }
            if chunk.isEmpty { return data }
            data.append(chunk)
        }
    }

    /// Write to the already opened private app directory, never through a
    /// symbolic file or a path redirected between validation and rename.
    public static func writeRegular(_ data: Data, to url: URL) throws {
        let parts = url.pathComponents
        guard url.isFileURL, url.standardizedFileURL.path == url.path, parts.count > 1,
              data.count <= 64 * 1024 * 1024 else { throw CocoaError(.fileWriteNoPermission) }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { if fd >= 0 { Darwin.close(fd) } }
        for part in parts.dropFirst().dropLast() {
            let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            Darwin.close(fd); fd = next
        }
        var parent = stat()
        guard fstat(fd,&parent) == 0, parent.st_uid == getuid(),
              parent.st_mode & 0o077 == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let name = parts.last!
        func safeTarget() -> Bool {
            var st = stat()
            if fstatat(fd,name,&st,AT_SYMLINK_NOFOLLOW) != 0 { return errno == ENOENT }
            return st.st_mode & S_IFMT == S_IFREG && st.st_uid == getuid()
                && st.st_mode & 0o022 == 0 && st.st_nlink == 1
        }
        guard safeTarget() else { throw CocoaError(.fileWriteNoPermission) }
        let temp = ".write-" + UUID().uuidString
        let tempFD = openat(fd,temp,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,mode_t(0o600))
        guard tempFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { _ = unlinkat(fd,temp,0) }
        let handle = FileHandle(fileDescriptor:tempFD,closeOnDealloc:true)
        defer { try? handle.close() }
        try handle.write(contentsOf:data)
        try handle.synchronize()
        guard safeTarget(), renameat(fd,temp,fd,name) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }

    public static func digest(_ data: Data) -> String {
        SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }
    public static func fileKey(_ path: String) -> String { digest(Data(path.utf8)) }
}

/// Exact known public model identifiers only. Unknown, private, experimental or
/// unrecognized names are deliberately unattributed, never echoed or persisted.
public enum PublicModelIdentity {
    private static let known: Set<String> = [
        "gpt-4", "gpt-4o", "gpt-4o-mini", "gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano",
        "gpt-5","gpt-5-mini","gpt-5-nano","gpt-5.1","gpt-5.1-codex","gpt-5.1-codex-mini","gpt-5.1-codex-max",
        "gpt-5.2","gpt-5.2-codex","gpt-5.3-codex","gpt-5.4","gpt-5.4-mini","gpt-5.4-nano","gpt-5-codex",
        "codex-mini-latest", "o1","o1-mini","o3","o3-mini","o4-mini",
        "gemini-2.5-pro","gemini-2.5-flash","gemini-2.5-flash-lite","gemini-3-pro","gemini-3-pro-preview",
        "gemini-3-flash","gemini-3-flash-preview","gemini-3.1-pro-preview","gemini-3.1-pro",
        "claude-sonnet-4","claude-sonnet-4-5","claude-sonnet-4-6","claude-opus-4","claude-opus-4-1",
        "claude-opus-4-5","claude-opus-4-6","claude-haiku-4-5",
        "deepseek-chat","deepseek-reasoner","deepseek-v3","deepseek-v3.2","deepseek-r1",
    ]
    public static func normalize(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 80 else { return nil }
        var value = raw.lowercased()
        for prefix in ["google/","anthropic/","openai/","deepseek/"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            break
        }
        return known.contains(value) ? value : nil
    }
}
