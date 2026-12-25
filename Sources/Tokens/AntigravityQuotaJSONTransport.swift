import CoreFoundation
import Darwin
import Foundation

/// Only invoked after the official CLI code-signature and workspace checks.
/// Local help identifies supported quota commands; never use --print or ACP prompts.
enum AntigravityQuotaJSONTransport {
    struct FileStamp: Equatable {
        let path: String
        let device: Int32
        let inode: UInt64
        let size: Int64
        let mtimeSeconds: Int
        let mtimeNanos: Int
        let ctimeSeconds: Int
        let ctimeNanos: Int
        let owner: UInt32
        let mode: UInt16

        static func read(_ executable: URL) -> Self? {
            let path = executable.resolvingSymlinksInPath().path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return .init(path: path, device: info.st_dev, inode: info.st_ino, size: info.st_size,
                         mtimeSeconds: info.st_mtimespec.tv_sec, mtimeNanos: info.st_mtimespec.tv_nsec,
                         ctimeSeconds: info.st_ctimespec.tv_sec, ctimeNanos: info.st_ctimespec.tv_nsec,
                         owner: info.st_uid, mode: info.st_mode)
        }
    }

    enum RootHelp: Equatable { case usage, legacy, unrecognized }
    enum Route: Equatable { case jsonShorthand, jsonOutputFormat, legacy }
    struct Capture {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private static let capabilityLock = NSLock()
    private static var capabilityCache: (FileStamp, Route)?
    private static let maxBytes = 512 * 1024

    static func classifyRootHelp(_ text: String) -> RootHelp {
        guard text.contains("Usage of agy:") || text.range(of: #"(?m)^Usage: agy(?:\s|$)"#,
                options: .regularExpression) != nil else { return .unrecognized }
        guard text.contains("Available subcommands:") else {
            // Known older flag-only help listing: no bare usage subcommand.
            return text.contains("--print") && text.contains("--prompt") ? .legacy : .unrecognized
        }
        let lines = text.components(separatedBy: .newlines)
        let usage = lines.filter { $0.range(of: #"^\s+usage\s+"#, options: .regularExpression) != nil }
        if usage.isEmpty { return .legacy }
        guard usage.count == 1,
              usage[0].range(of: #"^\s+usage\s+Show account quota usage\s*$"#,
                             options: .regularExpression) != nil else { return .unrecognized }
        return .usage
    }

    static func classifyUsageHelp(_ text: String) -> Route? {
        guard text.range(of: #"(?m)^Usage: agy usage(?:\s+\[flags\])?\s*$"#, options: .regularExpression) != nil,
              text.contains("Show account quota usage"), text.contains("Flags:") else { return nil }
        if text.range(of: #"(?m)^\s+--json\s+Shorthand for --output-format json\s*$"#,
                      options: .regularExpression) != nil { return .jsonShorthand }
        if text.range(of: #"(?m)^\s+--output-format\s+Output format \([^\n)]*\bjson\b[^\n)]*\)\s*$"#,
                      options: .regularExpression) != nil { return .jsonOutputFormat }
        // There is a recognized usage command, but no documented JSON option.
        // Unknown descriptions for JSON-related flags are not an old version claim.
        guard !text.contains("--json"), !text.contains("--output-format") else { return nil }
        return .legacy
    }

    static func route(for target: AntigravityOfficialQuota.SetupTarget, allowed: () -> Bool = { true }) -> Route? {
        guard allowed(), let stamp = FileStamp.read(target.executable) else { return nil }
        capabilityLock.lock(); defer { capabilityLock.unlock() }
        guard allowed() else { return nil }
        if let cached = capabilityCache, cached.0 == stamp { return cached.1 }
        guard let help = capture(target.executable, args: ["--help"], directory: target.directory, timeout: 4, allowed:allowed),
              help.status == 0 else { return nil }
        let detected: Route?
        switch classifyRootHelp(String(decoding: help.stdout + help.stderr, as: UTF8.self)) {
        case .legacy: detected = .legacy
        case .unrecognized: detected = nil
        case .usage:
            guard let usageHelp = capture(target.executable, args: ["usage", "--help"], directory: target.directory, timeout: 4, allowed:allowed),
                  usageHelp.status == 0 else { return nil }
            detected = classifyUsageHelp(String(decoding: usageHelp.stdout + usageHelp.stderr, as: UTF8.self))
        }
        guard let detected, FileStamp.read(target.executable) == stamp else { return nil }
        capabilityCache = (stamp, detected)
        return detected
    }

    static func query(_ target: AntigravityOfficialQuota.SetupTarget, route: Route,
                      allowed: () -> Bool = { true }) -> Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError> {
        let args: [String]
        switch route {
        case .jsonShorthand: args = ["usage", "--json"]
        case .jsonOutputFormat: args = ["usage", "--output-format", "json"]
        case .legacy: return .failure(.unavailable)
        }
        guard let result = capture(target.executable, args: args, directory: target.directory, timeout: 20, allowed:allowed) else {
            return .failure(.unavailable)
        }
        return interpret(result)
    }

    static func interpret(_ result: Capture, now: Date = Date()) -> Result<AntigravityOfficialQuota, AntigravityOfficialQuota.ReadError> {
        if result.status == 0, let quota = parse(result.stdout, now: now) { return .success(quota) }
        // Never emit raw stdout/stderr or fallback on login, trust, network,
        // malformed response or ordinary failure. Structured response prose,
        // description, and conversation text are not diagnostic evidence.
        var message = String(decoding: result.stderr, as: UTF8.self).lowercased()
        let stdout = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if result.status != 0 && !stdout.hasPrefix("{") && !stdout.hasPrefix("[") {
            // A non-JSON process error can report a known CLI startup prompt.
            message += "\n" + stdout.lowercased()
        }
        if message.contains("do you trust the contents") || message.contains("workspace is not trusted")
            || message.contains("workspace trust required") { return .failure(.trustRequired) }
        if message.contains("choose your color scheme") { return .failure(.initialSetup) }
        if message.contains("not signed in") || message.contains("please run agy login")
            || message.contains("please run 'agy login'") || message.contains("authentication required") {
            return .failure(.signInRequired)
        }
        return .failure(.unavailable)
    }

    /// Separate bounded stdout/stderr, no stdin, monotonic timeout, kill only our
    /// own direct child. No raw response persistence; inherited pipe FDs cannot
    /// cause an unbounded read/wait.
    static func capture(_ executable: URL, args: [String], directory: URL, timeout: TimeInterval,
                        allowed: () -> Bool = { true }) -> Capture? {
        guard allowed(), AntigravityOfficialQuota.isOfficialCLI(executable),
              let initialStamp=FileStamp.read(executable),
              directory.path == directory.resolvingSymlinksInPath().path,
              AntigravityOfficialQuota.isSafeDedicatedWorkspace(directory) else { return nil }
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = executable
        process.arguments = args
        process.currentDirectoryURL = directory
        let environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,"PATH":"/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin","LANG":"en_US.UTF-8","TERM":"dumb"]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        guard allowed(), initialStamp == FileStamp.read(executable),
              AntigravityOfficialQuota.isSafeDedicatedWorkspace(directory) else { return nil }
        do { try process.run() } catch { return nil }
        let reads = [output.fileHandleForReading, errors.fileHandleForReading]
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        defer {
            reads.forEach { try? $0.close() }
            if process.isRunning {
                process.terminate()
                let end = ProcessInfo.processInfo.systemUptime + 0.3
                while process.isRunning && ProcessInfo.processInfo.systemUptime < end { usleep(10_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        for handle in reads {
            let fd = handle.fileDescriptor, flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
        }
        var active = [true, true], data = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.01, min(timeout, 25))
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard allowed() else { return nil }
            if !process.isRunning && !active.contains(true) {
                return .init(status: process.terminationStatus, stdout: data[0], stderr: data[1])
            }
            var pollers = reads.enumerated().map { i, handle in
                pollfd(fd: active[i] ? handle.fileDescriptor : -1, events: Int16(POLLIN), revents: 0)
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            let result = pollers.withUnsafeMutableBufferPointer {
                poll($0.baseAddress, nfds_t($0.count), Int32(max(1, min(100, remaining * 1000))))
            }
            if result < 0 { if errno == EINTR { continue }; return nil }
            if result == 0 { continue }
            for i in 0..<reads.count where active[i] && pollers[i].revents != 0 {
                if pollers[i].revents & Int16(POLLNVAL) != 0 { return nil }
                let count = Darwin.read(reads[i].fileDescriptor, &buffer, buffer.count)
                if count > 0 {
                    guard data[i].count + count <= maxBytes else { return nil }
                    data[i].append(contentsOf: buffer.prefix(count))
                } else if count == 0 { active[i] = false }
                else if errno != EAGAIN && errno != EINTR { return nil }
            }
        }
        return nil
    }

    /// Strict official schema, independent of response text/conversation IDs.
    /// A failed group cannot contaminate the other's fresh reading.
    static func parse(_ data: Data, now: Date = Date()) -> AntigravityOfficialQuota? {
        func number(_ raw: Any?) -> Double? {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        guard data.count <= maxBytes,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["status"] as? String == "SUCCESS", number(root["num_turns"]) == 0,
              let usage = root["usage"] as? [String: Any],
              ["input_tokens", "output_tokens", "thinking_tokens", "cache_read_tokens", "total_tokens"].allSatisfy({ number(usage[$0]) == 0 }),
              let command = root["command"] as? [String: Any], command["name"] as? String == "usage",
              let commandData = command["data"] as? [String: Any],
              let groups = commandData["groups"] as? [[String: Any]], groups.count <= 64
        else { return nil }

        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func enabled(_ bucket: [String: Any]) -> Bool? {
            guard let value = bucket["disabled"] else { return true }
            guard let bool = value as? NSNumber, CFGetTypeID(bool) == CFBooleanGetTypeID() else { return nil }
            return !bool.boolValue
        }
        func limit(_ bucket: [String: Any], maxWindow: TimeInterval) -> AntigravityOfficialQuota.Limit? {
            guard enabled(bucket) == true, let fraction = number(bucket["remaining_fraction"]),
                  (0...1).contains(fraction) else { return nil }
            // A real quota percentage remains usable when the official reset
            // timestamp is omitted/null; keep it genuinely unknown (600s TTL).
            guard let rawReset = bucket["reset_time"], !(rawReset is NSNull) else {
                return .init(percent: fraction * 100, reset: nil, resetSeconds: nil)
            }
            guard let reset = rawReset as? String,
                  reset.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$"#,
                              options: .regularExpression) != nil,
                  let date = iso.date(from: reset) ?? fractional.date(from: reset) else { return nil }
            let seconds = date.timeIntervalSince(now)
            guard seconds > 0, seconds <= maxWindow else { return nil }
            return .init(percent: fraction * 100, reset: nil, resetSeconds: seconds, explicitResetAt: date)
        }
        func group(name: String, prefix: String) -> AntigravityOfficialQuota.Group? {
            let matches = groups.filter { ($0["name"] as? String)?.lowercased() == name }
            guard matches.count == 1, let buckets = matches[0]["buckets"] as? [[String: Any]], buckets.count == 2 else { return nil }
            let weekly = buckets.filter { $0["id"] as? String == prefix + "-weekly" }
            let session = buckets.filter { $0["id"] as? String == prefix + "-5h" }
            guard weekly.count == 1, session.count == 1, let w = weekly.first, let h = session.first,
                  w["window"] as? String == "weekly", w["name"] as? String == "Weekly Limit Remaining",
                  h["window"] as? String == "5h", h["name"] as? String == "Five Hour Limit Remaining",
                  let weeklyLimit = limit(w, maxWindow: 8 * 86_400),
                  let sessionEnabled = enabled(h)
            else { return nil }
            // Disabled is authoritative only with explicit boolean and actual
            // exhausted weekly quota. Placeholder fraction=1 must be ignored.
            if !sessionEnabled {
                return weeklyLimit.percent == 0 ? .init(fiveHour: nil, weekly: weeklyLimit) : nil
            }
            guard let sessionLimit = limit(h, maxWindow: 6 * 3600) else { return nil }
            // At exhausted weekly quota a bucket with neither explicit enabled
            // evidence nor a reset could be the official disabled placeholder.
            // Never label that ambiguous 5h number as active or as disabled.
            if weeklyLimit.percent == 0, h["disabled"] == nil, sessionLimit.explicitResetAt == nil { return nil }
            return .init(fiveHour: sessionLimit, weekly: weeklyLimit)
        }
        let gemini = group(name: "gemini models", prefix: "gemini")
        let claude = group(name: "claude and gpt models", prefix: "3p")
        guard gemini != nil || claude != nil else { return nil }
        return .init(gemini: gemini, claude: claude)
    }
}
