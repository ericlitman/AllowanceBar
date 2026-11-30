import Foundation

struct CodexAccountReading: Equatable, Sendable {
    let email: String?
    let planType: String?
    let rateLimits: CodexRateLimits?
}

struct CodexRateLimits: Equatable, Sendable {
    let primary: CodexWindow?
    let secondary: CodexWindow?
    let limitId: String?
    let planType: String?
    let credits: CodexCredits?
    var resetCreditExpirations: [Date?] = []
}

struct CodexWindow: Equatable, Sendable {
    let usedPercent: Double
    let windowMinutes: Int
    let resetsAt: Date?
}

struct CodexCredits: Equatable, Sendable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String
}

enum CodexPlan {
    nonisolated static func displayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        switch raw.lowercased() {
        case "pro": return "Pro"
        case "plus": return "Plus"
        case "prolite": return "Pro Lite"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default:
            return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }
}

enum CodexAppServerError: LocalizedError, Equatable {
    case codexNotFound
    case notSignedIn
    case protocolError(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .codexNotFound:
            return L("Codex CLI not found")
        case .notSignedIn:
            return L("Not signed in — run the login command in Settings")
        case .protocolError(let detail):
            return detail
        case .timeout:
            return L("Codex app-server timed out")
        }
    }
}

/// Spawns the user's `codex app-server` CLI and reads account/rate-limit data
/// over newline-delimited JSON-RPC. Never persists credentials.
enum CodexAppServerClient {
    nonisolated static let pollInterval: TimeInterval = 300

    // MARK: - Public API

    nonisolated static func readAccount(
        codexHome: URL?,
        timeout: TimeInterval = 15
    ) async throws -> CodexAccountReading {
        guard let executable = resolveCodexExecutable() else {
            throw CodexAppServerError.codexNotFound
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["app-server"]

        var environment = ProcessInfo.processInfo.environment
        if let codexHome {
            environment["CODEX_HOME"] = codexHome.path
        }
        process.environment = environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        try process.run()

        defer {
            terminate(process)
        }

        let writer = stdinPipe.fileHandleForWriting
        let reader = stdoutPipe.fileHandleForReading

        return try await withThrowingTaskGroup(of: CodexAccountReading.self) { group in
            group.addTask {
                try await readResponses(
                    from: reader,
                    writingTo: writer,
                    process: process,
                    appVersion: appVersion
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw CodexAppServerError.timeout
            }

            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    nonisolated static func usage(from reading: CodexAccountReading, now: Date) -> ProviderUsage {
        var windows: [UsageWindow] = []
        if let primary = reading.rateLimits?.primary {
            windows.append(UsageWindow(
                label: CodexUsageReader.windowLabel(minutes: primary.windowMinutes),
                usedPercent: primary.usedPercent,
                resetsAt: primary.resetsAt,
                duration: CodexUsageReader.windowDuration(minutes: primary.windowMinutes)
            ))
        }
        if let secondary = reading.rateLimits?.secondary {
            windows.append(UsageWindow(
                label: CodexUsageReader.windowLabel(minutes: secondary.windowMinutes),
                usedPercent: secondary.usedPercent,
                resetsAt: secondary.resetsAt,
                duration: CodexUsageReader.windowDuration(minutes: secondary.windowMinutes)
            ))
        }

        var balance: BalanceInfo?
        if let credits = reading.rateLimits?.credits, credits.hasCredits {
            let amount = Double(credits.balance) ?? 0
            balance = BalanceInfo(
                remaining: amount,
                used: nil,
                currencySymbol: "$",
                kind: .remaining
            )
        }

        let rawPlan = reading.planType ?? reading.rateLimits?.planType
        var usage = ProviderUsage(
            planName: CodexPlan.displayName(rawPlan),
            windows: windows,
            asOf: now,
            balance: balance,
            accountEmail: reading.email
        )
        usage.resetCreditExpirations = reading.rateLimits?.resetCreditExpirations ?? []
        return usage
    }

    // MARK: - Parsing (pure)

    nonisolated static func parseAccount(_ json: [String: Any]) -> (email: String?, planType: String?)? {
        guard let result = json["result"] as? [String: Any] else { return nil }
        if result["account"] is NSNull { return (nil, nil) }
        guard let account = result["account"] as? [String: Any] else {
            return (nil, nil)
        }
        return (account["email"] as? String, account["planType"] as? String)
    }

    struct ResponseHeader: Decodable {
        struct ResponseError { let message: String? }

        private enum CodingKeys: CodingKey { case id, error }
        private enum ErrorKeys: CodingKey { case message }
        let id: Int
        let error: ResponseError?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(Int.self, forKey: .id)
            if fields.contains(.error), (try? fields.decodeNil(forKey: .error)) != true {
                let details = try? fields.nestedContainer(keyedBy: ErrorKeys.self, forKey: .error)
                error = ResponseError(message: try? details?.decode(String.self, forKey: .message))
            } else {
                error = nil
            }
        }

        var requiresAuthentication: Bool { error?.message?.contains("authentication required") == true }
    }

    static func parseRateLimits(_ data: Data) -> CodexRateLimits? {
        struct Envelope: Decodable {
            struct Result: Decodable {
                let rateLimits: CodexRateLimits
                let rateLimitResetCredits: CodexResetCredits?

                enum CodingKeys: CodingKey { case rateLimits, rateLimitResetCredits }

                init(from decoder: Decoder) throws {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    rateLimits = try fields.decode(CodexRateLimits.self, forKey: .rateLimits)
                    rateLimitResetCredits = try? fields.decode(CodexResetCredits.self, forKey: .rateLimitResetCredits)
                }
            }
            let result: Result
        }
        guard let reply = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
        var limits = reply.result.rateLimits
        limits.resetCreditExpirations = reply.result.rateLimitResetCredits?.expirations ?? []
        return limits
    }

    // MARK: - Binary resolution

    nonisolated static func candidatePaths(home: String, pathEnv: String?) -> [String] {
        CommandLocator.candidatePaths(command: "codex", home: home, pathEnv: pathEnv)
    }

    nonisolated static func resolveCodexExecutable() -> URL? {
        CommandLocator.resolve("codex")
    }

    /// Resets the shell-resolution cache (testing only).
    nonisolated static func resetExecutableCache() {
        CommandLocator.resetCache(for: "codex")
    }

    // MARK: - Protocol I/O

    nonisolated private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    nonisolated private static func readResponses(
        from stdout: FileHandle,
        writingTo stdin: FileHandle,
        process: Process,
        appVersion: String
    ) async throws -> CodexAccountReading {
        let initialize = """
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"AllowanceBar","version":"\(appVersion)"}}}
        """
        let initialized = #"{"method":"initialized"}"#
        let accountRead = #"{"id":2,"method":"account/read","params":{}}"#
        let rateLimitsRead = #"{"id":3,"method":"account/rateLimits/read","params":{}}"#

        try writeLine(initialize, to: stdin)
        try writeLine(initialized, to: stdin)
        try writeLine(accountRead, to: stdin)
        try writeLine(rateLimitsRead, to: stdin)

        var accountInfo: (email: String?, planType: String?)?
        var rateLimits: CodexRateLimits?
        var rateLimitsAuthRequired = false
        var pendingIDs: Set<Int> = [2, 3]
        var buffer = ""

        while !pendingIDs.isEmpty {
            let chunk = stdout.availableData
            if !chunk.isEmpty {
                if let text = String(data: chunk, encoding: .utf8) {
                    buffer += text
                }
            }

            while let newlineRange = buffer.range(of: "\n") {
                let line = String(buffer[buffer.startIndex..<newlineRange.lowerBound])
                buffer = String(buffer[newlineRange.upperBound...])
                guard !line.isEmpty,
                      let data = line.data(using: .utf8),
                      let header = try? JSONDecoder().decode(ResponseHeader.self, from: data) else {
                    continue
                }

                pendingIDs.remove(header.id)
                switch header.id {
                case 2:
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        accountInfo = parseAccount(object)
                    }
                case 3:
                    if header.requiresAuthentication {
                        rateLimitsAuthRequired = true
                    } else if let limits = parseRateLimits(data) {
                        rateLimits = limits
                    } else if let error = header.error {
                        let message = error.message ?? L("Codex protocol error")
                        throw CodexAppServerError.protocolError(message)
                    }
                default:
                    break
                }
            }

            if pendingIDs.isEmpty { break }
            if chunk.isEmpty {
                // Empty read means EOF; if the server is gone, fail fast
                // instead of spinning until the overall timeout.
                if !process.isRunning {
                    throw CodexAppServerError.protocolError(L("Codex app-server exited unexpectedly"))
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let email = accountInfo?.email
        let planType = accountInfo?.planType ?? rateLimits?.planType

        if email == nil && rateLimits == nil {
            throw CodexAppServerError.notSignedIn
        }
        if email == nil && rateLimitsAuthRequired && rateLimits == nil {
            throw CodexAppServerError.notSignedIn
        }

        return CodexAccountReading(
            email: email,
            planType: planType,
            rateLimits: rateLimits
        )
    }

    nonisolated private static func writeLine(_ line: String, to handle: FileHandle) throws {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        try handle.write(contentsOf: data)
    }

    nonisolated private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.interrupt()
        }
    }
}

extension CodexRateLimits: Decodable {
    private enum Keys: CodingKey { case primary, secondary, limitId, planType, credits }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        primary = try? fields.decode(CodexWindow.self, forKey: .primary)
        secondary = try? fields.decode(CodexWindow.self, forKey: .secondary)
        limitId = try? fields.decode(String.self, forKey: .limitId)
        planType = try? fields.decode(String.self, forKey: .planType)
        credits = try? fields.decode(CodexCredits.self, forKey: .credits)
    }
}

extension CodexWindow: Decodable {
    private enum Keys: CodingKey { case usedPercent, windowDurationMins, resetsAt }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        usedPercent = try fields.decode(Double.self, forKey: .usedPercent)
        windowMinutes = (try? fields.decode(Int.self, forKey: .windowDurationMins)) ?? 0
        resetsAt = (try? fields.decode(Double.self, forKey: .resetsAt)).map(Date.init(timeIntervalSince1970:))
    }
}

extension CodexCredits: Decodable {
    private enum Keys: CodingKey { case hasCredits, unlimited, balance }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        hasCredits = (try? fields.decode(Bool.self, forKey: .hasCredits)) ?? false
        unlimited = (try? fields.decode(Bool.self, forKey: .unlimited)) ?? false
        balance = (try? fields.decode(String.self, forKey: .balance)) ?? "0"
    }
}

struct CodexResetCredits: Decodable {
    let expirations: [Date?]
    private enum Keys: String, CodingKey {
        case credits, status, expiresAt
        case expires_at
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        var list = try fields.nestedUnkeyedContainer(forKey: .credits)
        var dates: [Date?] = []
        while !list.isAtEnd {
            let element = try list.superDecoder()
            guard let credit = try? element.container(keyedBy: Keys.self),
                  (try? credit.decode(String.self, forKey: .status)) == "available" else { continue }
            let key: Keys = credit.contains(.expiresAt) ? .expiresAt : .expires_at
            if !credit.contains(key) || (try? credit.decodeNil(forKey: key)) == true {
                dates.append(nil)
            } else if let epoch = try? credit.decode(Double.self, forKey: key) {
                dates.append(Date(timeIntervalSince1970: epoch))
            } else if let raw = try? credit.decode(String.self, forKey: key),
                      let date = ISO8601DateFormatter.flexible.date(from: raw) ?? ISO8601DateFormatter.plain.date(from: raw) {
                dates.append(date)
            }
        }
        expirations = dates
    }
}
