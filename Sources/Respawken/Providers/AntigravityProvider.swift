import Foundation

/// Antigravity CLI (`agy`) quota, read through `agy usage --json` (1.5.22+).
///
/// That subcommand is the official, read-only way to see the numbers behind `/usage`:
/// Gemini and Claude/GPT, each with a weekly and a 5-hour window. `agy` handles its own
/// sign-in and token refresh, so respawken never touches Google credentials or calls
/// Google's internal APIs. Each launch unpacks a large runtime, so readings are cached
/// for five minutes.
struct AntigravityProvider: UsageProvider {
    let id = ProviderID.antigravity

    private static let cacheLifetime: TimeInterval = 5 * 60
    private static let timeout: TimeInterval = 30

    private actor Cache {
        static let shared = Cache()
        private var snapshot: ProviderSnapshot?
        private var fetchedAt = Date.distantPast
        private var inFlight: Task<ProviderOutcome, Never>?

        func outcome(maxAge: TimeInterval, run: @escaping @Sendable () async -> ProviderOutcome) async -> ProviderOutcome {
            if let snapshot, Date().timeIntervalSince(fetchedAt) < maxAge { return .ok(snapshot) }
            if let inFlight { return await inFlight.value }
            let task = Task { await run() }
            inFlight = task
            let outcome = await task.value
            inFlight = nil
            if case .ok(let fresh) = outcome {
                snapshot = fresh
                fetchedAt = Date()
            }
            return outcome
        }
    }

    func fetch() async -> ProviderOutcome {
        await Cache.shared.outcome(maxAge: Self.cacheLifetime) { await Self.read() }
    }

    // MARK: - Running `agy`

    private static func read() async -> ProviderOutcome {
        guard let agy = executable() else {
            return .signedOut("Install the Antigravity CLI (`agy`)")
        }
        let result: Run
        do {
            result = try await run(agy, arguments: ["usage", "--json"])
        } catch RunError.timedOut {
            return .failed("`agy usage` timed out", transient: true)
        } catch {
            return .failed("`agy usage` failed", transient: true)
        }

        let text = String(data: result.stdout, encoding: .utf8) ?? ""
        let combined = text + (String(data: result.stderr, encoding: .utf8) ?? "")
        if combined.contains("unexpected argument \"usage\"") {
            return .failed("Update `agy` to 1.5.22 or newer")
        }
        if combined.localizedCaseInsensitiveContains("please sign in") {
            return .signedOut("Run `agy` and sign in")
        }
        guard result.status == 0, let json = decodeJSON(text) else {
            return .failed("`agy usage` failed", transient: true)
        }
        guard json.string("status") == "SUCCESS" else {
            return .failed("`agy usage` failed", transient: true)
        }
        let snapshot = parse(json)
        return snapshot.windows.isEmpty ? .failed("`agy usage` returned no limits") : .ok(snapshot)
    }

    /// Apps launched from Finder get a minimal `PATH`, so look in the usual install spots.
    private static func executable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        candidates += path.split(separator: ":").map { "\($0)/agy" }
        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map(URL.init(fileURLWithPath:))
    }

    private struct Run {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    private enum RunError: Error { case timedOut }

    private static func run(_ executable: URL, arguments: [String]) async throws -> Run {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // A limits read must never update the user's CLI behind their back.
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        // Drain both pipes concurrently so a chatty stderr can't fill its buffer and stall `agy`.
        async let out = Task.detached { stdout.fileHandleForReading.readDataToEndOfFile() }.value
        async let err = Task.detached { stderr.fileHandleForReading.readDataToEndOfFile() }.value

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() > deadline {
                process.terminate()
                _ = await (out, err)
                throw RunError.timedOut
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return Run(status: process.terminationStatus, stdout: await out, stderr: await err)
    }

    private static func decodeJSON(_ text: String) -> [String: Any]? {
        // stdout should be pure JSON; tolerate stray log lines before it.
        guard let start = text.firstIndex(of: "{"),
              let data = String(text[start...]).data(using: .utf8)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: - Parsing

    /// `command.data.groups[].buckets[]`, each with `id` (`gemini-5h`, `3p-weekly`, …),
    /// `window` (`5h` / `weekly`), `remaining_fraction`, and `reset_time`. An untouched
    /// bucket omits the reset or reports the Unix epoch.
    private static func parse(_ json: [String: Any]) -> ProviderSnapshot {
        let groups = json.dict("command")?.dict("data")?["groups"] as? [[String: Any]] ?? []
        var windows: [UsageWindow] = []
        for group in groups.sorted(by: { groupRank($0.string("name")) < groupRank($1.string("name")) }) {
            let family = familyName(group.string("name"))
            let buckets = (group["buckets"] as? [[String: Any]] ?? []).sorted {
                cadenceRank($0.string("window")) < cadenceRank($1.string("window"))
            }
            for bucket in buckets {
                guard let remaining = bucket.number("remaining_fraction") else { continue }
                let cadence = bucket.string("window")
                let reset = bucket.string("reset_time").flatMap(ISO8601.parse)
                    .flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                windows.append(UsageWindow(
                    id: bucket.string("id") ?? "\(family)-\(windows.count)",
                    title: "\(family) \(cadenceName(cadence, fallback: bucket.string("name")))",
                    usedPercent: (1 - remaining) * 100,
                    resetsAt: reset,
                    // No reset and nothing used means the window hasn't started.
                    isActive: reset != nil || remaining < 1,
                    duration: duration(cadence)
                ))
            }
        }
        return ProviderSnapshot(plan: nil, account: nil, windows: windows, source: "agy")
    }

    private static func familyName(_ raw: String?) -> String {
        let title = (raw ?? "").lowercased()
        if title.contains("gemini") { return "Gemini" }
        if title.contains("claude") || title.contains("gpt") { return "Claude/GPT" }
        if let raw, !raw.isEmpty { return raw }
        return "Quota"
    }

    private static func groupRank(_ name: String?) -> Int {
        switch familyName(name) {
        case "Gemini": return 0
        case "Claude/GPT": return 1
        default: return 2
        }
    }

    private static func cadenceName(_ window: String?, fallback: String?) -> String {
        switch window {
        case "5h": return "5-hour"
        case "weekly": return "Weekly"
        default: return fallback ?? "Usage"
        }
    }

    private static func cadenceRank(_ window: String?) -> Int {
        switch window {
        case "5h": return 0
        case "weekly": return 1
        default: return 2
        }
    }

    private static func duration(_ window: String?) -> TimeInterval? {
        switch window {
        case "5h": return 5 * 3600
        case "weekly": return 7 * 86_400
        default: return nil
        }
    }
}
