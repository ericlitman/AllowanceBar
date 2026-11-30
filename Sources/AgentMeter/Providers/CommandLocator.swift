import Darwin
import Foundation

/// Finds another tool's command-line program (Codex, Muse Code). Apps opened
/// from Finder get a minimal PATH, so the usual install folders come first,
/// then PATH, then the user's login shell. A found path is cached. After a
/// miss the folders are still checked on every call (a few file checks), so
/// a fresh install is found at once; only the login-shell lookup waits
/// `missRetryInterval`.
enum CommandLocator {
    nonisolated static let missRetryInterval: TimeInterval = 300

    private struct Lookup {
        let url: URL?
        let date: Date
    }

    private nonisolated static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [String: Lookup] = [:]

    nonisolated static func candidatePaths(command: String, home: String, pathEnv: String?) -> [String] {
        var paths = [
            "/opt/homebrew/bin/\(command)",
            "/usr/local/bin/\(command)",
            "\(home)/.local/bin/\(command)",
        ]
        if let pathEnv {
            for entry in pathEnv.split(separator: ":") {
                let trimmed = entry.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                paths.append("\(trimmed)/\(command)")
            }
        }
        return paths
    }

    /// `command` must be a plain program name such as "codex"; it is passed
    /// to the login shell as is.
    nonisolated static func resolve(_ command: String, before deadline: Date = .distantFuture) -> URL? {
        guard cacheLock.lock(before: deadline) else { return nil }
        defer { cacheLock.unlock() }
        let cached = cache[command]
        if let url = cached?.url { return url }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let pathEnv = ProcessInfo.processInfo.environment["PATH"]
        for candidate in candidatePaths(command: command, home: home, pathEnv: pathEnv)
        where FileManager.default.isExecutableFile(atPath: candidate) {
            let url = URL(fileURLWithPath: candidate)
            cache[command] = Lookup(url: url, date: Date())
            return url
        }
        if let cached, Date().timeIntervalSince(cached.date) < missRetryInterval { return nil }
        let output = commandOutput(URL(fileURLWithPath: "/bin/zsh"),
                                   arguments: ["-lc", "command -v \(command)"], before: deadline)
        let path = output?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = path.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? URL(fileURLWithPath: $0) : nil }
        cache[command] = Lookup(url: resolved, date: Date())
        return resolved
    }

    /// Forgets a cached result (testing only).
    nonisolated static func resetCache(for command: String) {
        cacheLock.withLock {
            cache[command] = nil
        }
    }

    nonisolated static func commandOutput(_ executable: URL, arguments: [String], before deadline: Date) -> String? {
        guard deadline.timeIntervalSinceNow > 0 else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        guard (try? process.run()) != nil else { return nil }
        let timeout: DispatchTime = deadline == .distantFuture ? .distantFuture : .now() + max(0, deadline.timeIntervalSinceNow)
        guard finished.wait(timeout: timeout) == .success else {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = read(fd, &bytes, bytes.count)
        guard count > 0, count < bytes.count else { return nil }
        return String(bytes: bytes.prefix(count), encoding: .utf8)
    }
}
