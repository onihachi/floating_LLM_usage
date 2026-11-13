import AppKit
import CryptoKit
import Foundation
import os
import Security

/// Reads the Claude Code OAuth token (macOS Keychain, falling back to
/// ~/.claude/.credentials.json) and queries the undocumented usage endpoint
/// that Claude Code's own `/usage` command relies on.
enum ClaudeProvider {
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let keychainService = "Claude Code-credentials"

    /// Persistent (`.notice`) log of the token-refresh path, for checking after the
    /// fact: `/usr/bin/log show --predicate 'subsystem == "dev.local.llmusagefloat"'`
    /// (full path: zsh has a `log` builtin).
    /// Never log credential contents.
    private static let log = Logger(subsystem: "dev.local.llmusagefloat", category: "claude")

    struct Credentials {
        let accessToken: String
        let expiresAt: Date?
        let subscriptionType: String?
        let configDir: String?
    }

    /// Minimum spacing between Keychain reads after a failed credential lookup,
    /// so a logged-out CLI does not make every refresh spawn `security` again.
    /// (Reads go through /usr/bin/security and raise no dialog; a dialog could
    /// only come from the SecItem fallback.)
    static let keychainRetryInterval: TimeInterval = 30 * 60

    /// - Parameter force: read the Keychain again even inside the retry
    ///   backoff (used by "今すぐ更新", e.g. right after `claude auth login`).
    static func fetch(force: Bool = false) async throws -> ProviderResult {
        // Reuse the in-memory credentials while they are still valid. Keychain
        // reads go through /usr/bin/security (no dialog), so this mainly avoids
        // spawning a process on every refresh; a dialog could only come from the
        // SecItem fallback.
        let creds: Credentials
        if let cached = validCachedCredentials() {
            creds = cached
        } else {
            if !force, let pending = pendingLookupError() {
                throw pending
            }
            var loaded: Credentials
            do {
                loaded = try loadCredentials()
            } catch {
                recordLookupFailure(error)
                throw error
            }
            if let exp = loaded.expiresAt, exp < Date() {
                // Stale token: ask the Claude Code CLI to refresh it (it rewrites
                // the Keychain itself), then read again.
                log.notice("token expired; running CLI refresh")
                let cliRan = await CLIRefresh.run(force: force, configDir: loaded.configDir)
                if cliRan, let fresh = try? loadCredentials(),
                   fresh.expiresAt.map({ $0 > Date() }) ?? true {
                    loaded = fresh
                    let until = fresh.expiresAt.map { String(describing: $0) } ?? "no expiry"
                    log.notice("CLI refresh succeeded; token valid until \(until, privacy: .public)")
                } else {
                    log.notice("CLI refresh failed (cliRan: \(cliRan, privacy: .public))")
                    if !NetworkMonitor.shared.isSatisfied {
                        throw URLError(.notConnectedToInternet)
                    }
                    // Still stale: treat like a failed lookup so neither the CLI nor
                    // the Keychain is hit on every tick. Retry after the CLI refresh
                    // interval, not the long Keychain backoff: right after a wake
                    // from sleep the network may not be up yet.
                    let error = UsageError.noCredentials("トークン更新に失敗（10分後に再試行）。続くならメニュー「Claude にログイン…」")
                    recordLookupFailure(error, retryAfter: CLIRefresh.minimumInterval)
                    throw error
                }
            }
            creds = loaded
            storeCachedCredentials(creds)
        }

        let (http, data) = try await request(creds)
        switch http.statusCode {
        case 200:
            break
        case 401, 403:
            // Rejected token: forget it so the next refresh re-reads the
            // Keychain and picks up a fresh login.
            clearCredentialCache()
            throw UsageError.http(http.statusCode, "認証エラー。メニューの「Claude にログイン…」でログインし直してください")
        case 429:
            throw UsageError.http(429, "レート制限中。次回の自動更新まで待ちます")
        default:
            throw UsageError.http(http.statusCode, "HTTP \(http.statusCode)")
        }

        let json = try JSON.object(from: data)
        let windows = parseWindows(json)
        if windows.isEmpty {
            throw UsageError.parse("使用量データが含まれていません")
        }
        return ProviderResult(windows: windows, plan: creds.subscriptionType?.capitalized, note: nil)
    }

    /// Raw HTTP round trip (shared by `fetch` and the `--dump` diagnostics).
    static func request(_ creds: Credentials) async throws -> (HTTPURLResponse, Data) {
        var req = URLRequest(url: usageURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 20
        req.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw UsageError.other("サーバーからの応答が不正です")
        }
        return (http, data)
    }

    // MARK: Process helpers

    /// Stops a process that overran its time budget: SIGTERM now and, if it is
    /// still alive two seconds later (a child may ignore SIGTERM), SIGKILL.
    private static func stopProcess(_ proc: Process) {
        guard proc.isRunning else { return }
        proc.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
    }

    // MARK: Token refresh via the CLI

    /// Makes the Claude Code CLI refresh an expired OAuth token and write it back
    /// to the Keychain. The app never refreshes tokens itself, so the CLI's login
    /// state stays authoritative.
    ///
    /// Runs `claude -p /cost` (about 2.5 s). In print mode `/cost` is a local
    /// command that makes no model call, but it needs a valid token, so the CLI
    /// refreshes the expired one and rewrites the Keychain item. `claude auth
    /// status` does NOT refresh the token (verified on Claude Code 2.1.295).
    ///
    /// The run is kept apart from the user's setup: `--safe-mode` disables hooks,
    /// plugins, CLAUDE.md and MCP servers (authentication is unaffected). Only
    /// when the CLI rejects the option ("unknown option" on stderr, i.e. an older
    /// CLI) is the launch repeated once without it; any other failure is just
    /// reported. The empty MCP config, the temporary working directory and
    /// `--no-session-persistence` keep project settings, MCP servers and session
    /// files out as well.
    enum CLIRefresh {
        static let minimumInterval: TimeInterval = 10 * 60
        nonisolated(unsafe) private static var lastAttempt: Date = .distantPast
        private static let lock = NSLock()

        /// Candidate locations when the app is launched from Finder (no shell PATH).
        /// `LLMUSAGEFLOAT_CLAUDE_PATH` overrides the search (custom installs, tests).
        static func claudeExecutable() -> String? {
            if let override = ProcessInfo.processInfo.environment["LLMUSAGEFLOAT_CLAUDE_PATH"],
               FileManager.default.isExecutableFile(atPath: override) {
                return override
            }
            let home = NSHomeDirectory()
            var candidates = [
                home + "/.local/bin/claude",
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
                home + "/.npm-global/bin/claude",
            ]
            if let path = ProcessInfo.processInfo.environment["PATH"] {
                candidates += path.split(separator: ":").map { String($0) + "/claude" }
            }
            return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        }

        /// Returns true when the CLI ran and exited successfully.
        static func run(force: Bool = false, configDir: String? = nil) async -> Bool {
            // The interval gate applies once per run, not once per launch.
            let allowed: Bool = lock.withLock {
                if !force && Date().timeIntervalSince(lastAttempt) < minimumInterval { return false }
                lastAttempt = Date()
                return true
            }
            guard allowed, let exe = claudeExecutable() else { return false }
            switch await launch(exe, arguments: cliArguments(safeMode: true), configDir: configDir) {
            case .succeeded:
                return true
            case .exitedNonZero(let stderr):
                // Only an older CLI that rejects `--safe-mode` gets a second launch
                // without it (that one may run the user's hooks). Any other failure,
                // e.g. no network right after a wake, is simply reported.
                guard stderr.lowercased().contains("unknown option") else {
                    ClaudeProvider.log.notice("CLI refresh launch exited non-zero")
                    return false
                }
                ClaudeProvider.log.notice("CLI does not know --safe-mode; retrying without it")
                if case .succeeded = await launch(exe, arguments: cliArguments(safeMode: false), configDir: configDir) {
                    return true
                }
                return false
            case .stopped, .notStarted:
                // Timed out or died from a signal, or could not be started: another
                // launch would only wait or fail again.
                return false
            }
        }

        private static func cliArguments(safeMode: Bool) -> [String] {
            var args = ["-p", "/cost"]
            if safeMode { args.append("--safe-mode") }
            args += ["--no-session-persistence", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}"]
            return args
        }

        /// How a single launch of the CLI ended.
        private enum LaunchResult {
            case succeeded
            /// Ran and exited non-zero on its own; carries the first part of its
            /// stderr (an option-parsing error message, never credentials).
            case exitedNonZero(String)
            /// Stopped by the safety timer, or died from a signal.
            case stopped
            /// `Process.run()` threw.
            case notStarted
        }

        /// Raised by the safety timer so the termination handler can tell "stopped
        /// by us" from "exited non-zero on its own" (a CLI may catch SIGTERM and
        /// exit normally instead of dying from the signal).
        private final class StopFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var raised = false
            func raise() { lock.withLock { raised = true } }
            var isRaised: Bool { lock.withLock { raised } }
        }

        /// One launch of the CLI. The continuation is resumed exactly once: by the
        /// termination handler, or right away when the process cannot be started.
        private static func launch(_ exe: String, arguments: [String], configDir: String?) async -> LaunchResult {
            await withCheckedContinuation { cont in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: exe)
                proc.arguments = arguments
                // Run from a neutral directory so no project settings are loaded.
                proc.currentDirectoryURL = FileManager.default.temporaryDirectory
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                // stderr goes to a temporary file rather than a pipe: reading a
                // pipe to EOF could block if the CLI left a child holding it open.
                let errURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("llmusagefloat-cli-\(UUID().uuidString).err")
                FileManager.default.createFile(atPath: errURL.path, contents: nil)
                let errHandle = try? FileHandle(forWritingTo: errURL)
                proc.standardError = errHandle ?? FileHandle.nullDevice
                // Reads the captured stderr (first 4 KB) and removes the file.
                let takeStderr: @Sendable () -> String = {
                    try? errHandle?.close()
                    let data = (try? Data(contentsOf: errURL)) ?? Data()
                    try? FileManager.default.removeItem(at: errURL)
                    return String(decoding: data.prefix(4096), as: UTF8.self)
                }
                var env = ProcessInfo.processInfo.environment
                // An empty PATH element means "current directory": never produce one.
                let base = env["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = base + ":/opt/homebrew/bin:/usr/local/bin:" + NSHomeDirectory() + "/.local/bin"
                if let configDir { env["CLAUDE_CONFIG_DIR"] = configDir }
                proc.environment = env
                let stoppedByTimer = StopFlag()
                proc.terminationHandler = { p in
                    let stderr = takeStderr()
                    if p.terminationReason == .exit && p.terminationStatus == 0 {
                        cont.resume(returning: .succeeded)
                    } else if stoppedByTimer.isRaised || p.terminationReason == .uncaughtSignal {
                        cont.resume(returning: .stopped)
                    } else {
                        cont.resume(returning: .exitedNonZero(stderr))
                    }
                }
                do {
                    try proc.run()
                } catch {
                    _ = takeStderr()
                    cont.resume(returning: .notStarted)
                    return
                }
                // Safety net: never hang a refresh on a stuck CLI (SIGTERM, then SIGKILL).
                DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
                    if proc.isRunning {
                        stoppedByTimer.raise()
                        ClaudeProvider.stopProcess(proc)
                    }
                }
            }
        }
    }

    // MARK: Credential cache

    /// Last credentials loaded successfully. Kept in memory so the Keychain is
    /// not queried on every refresh; all access goes through `cacheLock`.
    nonisolated(unsafe) private static var cachedCredentials: Credentials?
    private static let cacheLock = NSLock()

    /// Forgets the in-memory credentials so the next `fetch()` reads the
    /// Keychain again. Also meant for a future "reload after re-login" menu item.
    static func clearCredentialCache() {
        cacheLock.withLock {
            cachedCredentials = nil
            lastLookupError = nil
            nextKeychainRetry = .distantPast
        }
    }

    /// The cached credentials, unless there are none or they are past their expiry.
    private static func validCachedCredentials() -> Credentials? {
        cacheLock.withLock {
            guard let creds = cachedCredentials else { return nil }
            if let exp = creds.expiresAt, exp <= Date() { return nil }
            return creds
        }
    }

    private static func storeCachedCredentials(_ creds: Credentials) {
        cacheLock.withLock {
            cachedCredentials = creds
            lastLookupError = nil
            nextKeychainRetry = .distantPast
        }
    }

    nonisolated(unsafe) private static var lastLookupError: Error?
    nonisolated(unsafe) private static var nextKeychainRetry: Date = .distantPast

    /// The previous lookup error while the retry backoff is still running.
    private static func pendingLookupError() -> Error? {
        cacheLock.withLock {
            guard let error = lastLookupError, Date() < nextKeychainRetry else { return nil }
            return error
        }
    }

    /// - Parameter retryAfter: how long `fetch` keeps serving `error` before it
    ///   tries again.
    private static func recordLookupFailure(_ error: Error, retryAfter: TimeInterval = keychainRetryInterval) {
        cacheLock.withLock {
            lastLookupError = error
            nextKeychainRetry = Date().addingTimeInterval(retryAfter)
        }
    }

    // MARK: Parsing

    private static let knownOrder: [(key: String, label: String)] = [
        ("five_hour", "5時間"),
        ("seven_day", "7日間"),
        ("seven_day_opus", "7日間 · Opus"),
        ("seven_day_sonnet", "7日間 · Sonnet"),
        ("seven_day_oauth_apps", "7日間 · アプリ"),
    ]

    static func parseWindows(_ json: [String: Any]) -> [UsageWindow] {
        var result: [UsageWindow] = []
        // Only the known windows are shown; unknown keys (internal code names
        // such as "iguana_necktie") are intentionally skipped.
        for item in knownOrder {
            guard let dict = json[item.key] as? [String: Any],
                  let util = JSON.number(dict["utilization"]) else { continue }
            let reset = JSON.date(dict["resets_at"]) ?? JSON.date(dict["reset_at"])
            result.append(UsageWindow(id: "claude." + item.key, label: item.label, usedPercent: util, resetsAt: reset))
        }
        return result
    }

    // MARK: Credentials

    static func loadCredentials() throws -> Credentials {
        // Return at the first source whose token is not expired (each Keychain
        // read spawns /usr/bin/security, which raises no dialog; only the SecItem
        // fallback could, so stop as early as possible); otherwise fall back to
        // the first parseable one so the caller can report the expiry.
        var stale: Credentials?
        func consider(_ data: Data?, configDir: String? = nil) -> Credentials? {
            guard let data, let c = parseCredentials(data, configDir: configDir) else { return nil }
            if c.expiresAt.map({ $0 > Date() }) ?? true { return c }
            if stale == nil { stale = c }
            return nil
        }
        let appDir = appConfigDirectory()
        if FileManager.default.fileExists(atPath: appDir) {
            for service in keychainServiceNames(configDir: appDir) {
                if let fresh = consider(readKeychain(service: service), configDir: appDir) { return fresh }
            }
        }
        for service in keychainServiceNames() {
            if let fresh = consider(readKeychain(service: service)) { return fresh }
        }
        if let fresh = consider(readCredentialsFile()) { return fresh }
        if let stale {
            return stale
        }
        throw UsageError.noCredentials("Claude にログインしていません。メニューの「Claude にログイン…」を実行してください")
    }

    static func hasFreshDedicatedCredentials() -> Bool {
        let dir = appConfigDirectory()
        guard FileManager.default.fileExists(atPath: dir) else { return false }
        for service in keychainServiceNames(configDir: dir) {
            if let data = readKeychain(service: service),
               let creds = parseCredentials(data, configDir: dir),
               creds.expiresAt.map({ $0 > Date() }) ?? true {
                return true
            }
        }
        return false
    }

    /// Claude Code ≥ 2.1 stores the login under a per-config-directory item,
    /// `Claude Code-credentials-<first 8 hex of sha256(configDir)>`; the legacy
    /// unsuffixed item may only hold MCP OAuth state. Try the hashed names first.
    static func keychainServiceNames() -> [String] {
        keychainServiceNames(configDir: configDirectory()) + [keychainService]
    }

    static func keychainServiceNames(configDir: String) -> [String] {
        let trimmed = configDir.hasSuffix("/") ? String(configDir.dropLast()) : configDir
        var names: [String] = []
        for candidate in [trimmed, trimmed + "/"] {
            let digest = SHA256.hash(data: Data(candidate.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            names.append("\(keychainService)-\(hex.prefix(8))")
        }
        return names
    }

    static func appConfigDirectory() -> String {
        NSHomeDirectory() + "/Library/Application Support/LLMUsageFloat/claude-config"
    }

    @MainActor
    static func openLoginInTerminal() throws {
        guard let exe = CLIRefresh.claudeExecutable() else {
            throw UsageError.other("claude コマンドが見つかりません（~/.local/bin など）")
        }
        let dir = appConfigDirectory()
        let commandURL = URL(fileURLWithPath: dir).appendingPathComponent("login.command")
        func shellQuote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let command = """
        #!/bin/zsh
        export CLAUDE_CONFIG_DIR=\(shellQuote(dir))
        echo "LLM Usage Float 専用の Claude Code ログインを作成します。ブラウザでログインしてください。"
        \(shellQuote(exe)) auth login
        echo
        echo "完了しました。このウィンドウは閉じてかまいません。"

        """
        do {
            try FileManager.default.createDirectory(
                atPath: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
            try command.write(to: commandURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: commandURL.path)
        } catch {
            throw UsageError.other("専用ログインの準備に失敗しました：\(error.localizedDescription)")
        }
        guard NSWorkspace.shared.open(commandURL) else {
            throw UsageError.other("ターミナルを開けませんでした")
        }
    }

    static func configDirectory() -> String {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return (dir as NSString).expandingTildeInPath
        }
        return NSHomeDirectory() + "/.claude"
    }

    /// Outcome of reading a Keychain item through `/usr/bin/security`. The reasons
    /// are short fixed strings or exit codes, never secret material.
    enum KeychainReadResult {
        case found(Data)
        /// The tool ran and reported that the item does not exist.
        case notFound
        /// The tool could not be used at all (missing, could not be launched). The
        /// only case in which the caller may try the Security framework instead.
        case unavailable(String)
        /// The tool ran but gave no usable answer (timeout or other signal,
        /// non-zero exit, empty or undecodable output). Not retried through the
        /// Security framework: a timeout usually means the tool itself was waiting
        /// on a dialog, and a second one must not follow it.
        case failed(String)
    }

    /// Reads a generic-password item by running
    /// `/usr/bin/security find-generic-password -s <service> -w`.
    ///
    /// Claude Code CLI writes its Keychain item with that same tool, so the tool
    /// is always on the item's access list and never raises the macOS "allow
    /// access / enter login password" dialog. A direct `SecItemCopyMatching` from
    /// this app needs its own per-app "Always Allow" grant, which users keep
    /// getting prompted for.
    static func readKeychainWithSecurityTool(service: String) -> KeychainReadResult {
        let toolPath = "/usr/bin/security"
        guard FileManager.default.isExecutableFile(atPath: toolPath) else {
            return .unavailable("security tool not found")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: toolPath)
        proc.arguments = ["find-generic-password", "-s", service, "-w"]
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return .unavailable("could not launch security")
        }
        // Safety net: never hang a refresh on a stuck tool (SIGTERM, then SIGKILL).
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { stopProcess(proc) }
        // Read to EOF before waiting: waiting first could deadlock on a full pipe.
        let raw = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        // Also covers the safety timer above (SIGTERM / SIGKILL).
        if proc.terminationReason == .uncaughtSignal { return .failed("terminated by signal") }
        switch proc.terminationStatus {
        case 0:
            if let data = decodeSecurityToolOutput(raw) { return .found(data) }
            // nil means either nothing but line breaks, or bytes that are not UTF-8.
            let blank = raw.isEmpty || raw.allSatisfy { $0 == 0x0A || $0 == 0x0D }
            return .failed(blank ? "empty output" : "undecodable output")
        case 44:
            // The tool's "item not found" exit code (errSecItemNotFound).
            return .notFound
        default:
            return .failed("exit \(proc.terminationStatus)")
        }
    }

    /// Turns the stdout of `security find-generic-password -w` into the stored
    /// secret. The tool prints the password as text when it is printable and as
    /// bare hex digits otherwise, so an even-length run of hex digits is decoded
    /// back to bytes. Returns nil for empty (or non-UTF-8) output.
    static func decodeSecurityToolOutput(_ raw: Data) -> Data? {
        guard var text = String(data: raw, encoding: .utf8) else { return nil }
        // Strip trailing line breaks only (not other whitespace). Done on unicode
        // scalars because "\r\n" is a single Character in Swift.
        while let last = text.unicodeScalars.last, last == "\n" || last == "\r" {
            text.unicodeScalars.removeLast()
        }
        if text.isEmpty { return nil }

        func hexValue(_ c: UInt8) -> UInt8? {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
            default: return nil
            }
        }
        let nibbles = text.utf8.compactMap(hexValue)
        if nibbles.count == text.utf8.count, nibbles.count % 2 == 0 {
            var bytes = Data(capacity: nibbles.count / 2)
            for i in stride(from: 0, to: nibbles.count, by: 2) {
                bytes.append((nibbles[i] << 4) | nibbles[i + 1])
            }
            return bytes
        }
        return Data(text.utf8)
    }

    /// Preferred Keychain read: through `/usr/bin/security` (no permission
    /// dialog). The Security framework is used only when the tool is unavailable
    /// (missing or not launchable) - not for an item that does not exist, and not
    /// after a runtime failure: a timeout usually means the tool itself was
    /// waiting on a dialog, and a second SecItem dialog must not follow it.
    static func readKeychain(service: String) -> Data? {
        switch readKeychainWithSecurityTool(service: service) {
        case .found(let data):
            return data
        case .notFound, .failed:
            return nil
        case .unavailable:
            return readKeychainWithSecItem(service: service, status: nil)
        }
    }

    /// Direct read through the Security framework. May raise the macOS per-app
    /// "allow access" dialog, which is why `readKeychain(service:)` tries the
    /// `security` tool first.
    static func readKeychainWithSecItem(service: String, status out: UnsafeMutablePointer<OSStatus>?) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        out?.pointee = status
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    static func credentialsFileURL() -> URL {
        URL(fileURLWithPath: configDirectory()).appendingPathComponent(".credentials.json")
    }

    static func readCredentialsFile() -> Data? {
        try? Data(contentsOf: credentialsFileURL())
    }

    static func parseCredentials(_ data: Data, configDir: String? = nil) -> Credentials? {
        guard let root = try? JSON.object(from: data) else { return nil }
        let oauth = (root["claudeAiOauth"] as? [String: Any]) ?? root
        guard let token = JSON.string(oauth["accessToken"]), !token.isEmpty else { return nil }
        return Credentials(
            accessToken: token,
            expiresAt: JSON.date(oauth["expiresAt"]),
            subscriptionType: JSON.string(oauth["subscriptionType"]),
            configDir: configDir
        )
    }
}
