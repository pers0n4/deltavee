import Foundation

public struct OAuthCredential: Sendable {
  let accessToken: String
  public let expiresAt: Date
  /// How the CLI was run when it stored this login; a refresh run and `.claude.json` must match it.
  public let configDirVariable: ClaudeConfigDirVariable
  /// OAuth scopes stored with the token; nil when the credential does not list them.
  public let scopes: [String]?
  public init(
    accessToken: String, expiresAt: Date, configDirVariable: ClaudeConfigDirVariable,
    scopes: [String]? = nil
  ) {
    self.accessToken = accessToken
    self.expiresAt = expiresAt
    self.configDirVariable = configDirVariable
    self.scopes = scopes
  }
}
public protocol CredentialReading: Sendable {
  func read(configDir: String) async throws -> OAuthCredential
}
public struct ClaudeCredentialReader: CredentialReading {
  private let runner: any CommandRunning
  public init(runner: any CommandRunning = LiveCommandRunner()) { self.runner = runner }
  /// Reads each Keychain item the directory can have. When the default directory holds one from each
  /// way of running the CLI, the later expiry wins: it is the login the CLI refreshed most recently.
  public func read(configDir: String) async throws -> OAuthCredential {
    let variables = Paths.claudeConfigDirVariables(configDir: configDir)
    var latest: OAuthCredential?
    for variable in variables {
      let service = Paths.claudeService(configDir: configDir, variable: variable)
      guard
        let output = try? await runner.run(
          executable: "/usr/bin/security",
          arguments: ["find-generic-password", "-a", NSUserName(), "-s", service, "-w"],
          environment: [:], timeout: 20), output.status == 0,
        let credential = try? Self.parse(output.data, configDirVariable: variable)
      else { continue }
      if latest.map({ credential.expiresAt > $0.expiresAt }) ?? true { latest = credential }
    }
    if let latest { return latest }
    // Both ways of running the CLI share this file, so it is attributed to the first one.
    guard
      let data = try? Data(
        contentsOf: URL(fileURLWithPath: Paths.absolute(configDir)).appendingPathComponent(
          ".credentials.json"))
    else { throw CollectError(.authRequired) }
    return try Self.parse(data, configDirVariable: variables[0])
  }
  /// `expiresAt` is epoch milliseconds: Claude Code stores `Date.now() + expires_in * 1000`.
  /// Verified 2026-11-15 against Claude Code 2.1.322.
  public static func parse(_ data: Data, configDirVariable: ClaudeConfigDirVariable) throws
    -> OAuthCredential
  {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let oauth = root["claudeAiOauth"] as? [String: Any],
      let token = oauth["accessToken"] as? String, !token.isEmpty,
      let expires = Parsing.epoch(oauth["expiresAt"])
    else { throw CollectError(.authRequired) }
    return OAuthCredential(
      accessToken: token,
      expiresAt: Date(timeIntervalSince1970: expires.timeIntervalSince1970 / 1000),
      configDirVariable: configDirVariable, scopes: oauth["scopes"] as? [String])
  }
}
public struct HTTPResult: Sendable {
  public var status: Int
  public var body: Data
  /// Raw `Retry-After` header value, when the server sent one.
  public var retryAfter: String?
  public init(status: Int, body: Data, retryAfter: String? = nil) {
    self.status = status
    self.body = body
    self.retryAfter = retryAfter
  }
}
public protocol UsageHTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> HTTPResult
}
public struct EphemeralHTTPTransport: UsageHTTPTransport {
  public init() {}
  public func send(_ request: URLRequest) async throws -> HTTPResult {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 20
    configuration.timeoutIntervalForResource = 20
    let session = URLSession(
      configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw CollectError(.transport) }
    return HTTPResult(
      status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After")
    )
  }
}
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) { completionHandler(nil) }
}
/// The login recorded in Claude Code's `.claude.json`.
public struct ClaudeIdentity: Equatable, Sendable {
  public var fingerprint: String?
  public var email: EmailObservation
  public init(fingerprint: String?, email: EmailObservation) {
    self.fingerprint = fingerprint
    self.email = email
  }
  public static let unreadable = ClaudeIdentity(fingerprint: nil, email: .unknown)
}
public protocol ClaudeIdentityReading: Sendable {
  /// `variable` is the credential's; nil when no credential was read.
  func fingerprint(configDir: String, variable: ClaudeConfigDirVariable?) -> String?
  /// The fingerprint and email of the same login. The default reports no email reading.
  func read(configDir: String, variable: ClaudeConfigDirVariable?) -> ClaudeIdentity
}
extension ClaudeIdentityReading {
  public func read(configDir: String, variable: ClaudeConfigDirVariable?) -> ClaudeIdentity {
    ClaudeIdentity(
      fingerprint: fingerprint(configDir: configDir, variable: variable), email: .unknown)
  }
}
public struct ClaudeIdentityReader: ClaudeIdentityReading {
  private let globalConfig: @Sendable (String, ClaudeConfigDirVariable) -> URL
  public init(
    globalConfig: @escaping @Sendable (String, ClaudeConfigDirVariable) -> URL = {
      Paths.claudeGlobalConfig(configDir: $0, variable: $1)
    }
  ) { self.globalConfig = globalConfig }
  public func fingerprint(configDir: String, variable: ClaudeConfigDirVariable?) -> String? {
    read(configDir: configDir, variable: variable).fingerprint
  }
  /// Reads the `.claude.json` written alongside the credential's Keychain item. Without a credential,
  /// the most recently modified candidate stands for the login the CLI used last.
  public func read(configDir: String, variable: ClaudeConfigDirVariable?) -> ClaudeIdentity {
    let candidates = (variable.map { [$0] } ?? Paths.claudeConfigDirVariables(configDir: configDir))
      .map { globalConfig(configDir, $0) }
    let modified = { (file: URL) in
      (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    guard
      let file = candidates.filter({ modified($0) != nil }).max(by: {
        modified($0)! < modified($1)!
      }),
      let data = try? Data(contentsOf: file),
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return .unreadable }
    // A subscription login stores `oauthAccount.accountUuid` and `oauthAccount.emailAddress`.
    // Verified 2026-11-23 against Claude Code 2.1.328 by reading the key names in `~/.claude.json`
    // and `~/.claude/.claude.json`. A file without `oauthAccount` or its email answers "no email".
    guard let account = root["oauthAccount"] as? [String: Any] else {
      return ClaudeIdentity(fingerprint: nil, email: .absent)
    }
    return ClaudeIdentity(
      fingerprint: (account["accountUuid"] as? String).map(Paths.fingerprint),
      email: EmailObservation.reported(account["emailAddress"]) ?? .absent)
  }
}
public protocol StatuslineReading: Sendable {
  func read(configDir: String, now: Date) -> QuotaSnapshot?
}
public struct StatuslineReader: StatuslineReading {
  private let root: URL
  public init(root: URL = Paths.applicationSupport) { self.root = root }
  public func read(configDir: String, now: Date) -> QuotaSnapshot? {
    let file = Paths.statuslineFile(configDir: configDir, root: root)
    guard let data = try? Data(contentsOf: file),
      let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      let modified = attributes[.modificationDate] as? Date
    else { return nil }
    return try? Self.parse(data, modifiedAt: modified, now: now)
  }
  public static func parse(_ data: Data, modifiedAt: Date, now: Date) throws -> QuotaSnapshot {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let observed = Parsing.epoch(root["observedAt"]),
      let limits = root["rateLimits"] as? [String: Any]
    else { throw CollectError(.schema) }
    var weekly: (used: Double, resetsAt: Date?)?
    if let raw = limits["seven_day"], !(raw is NSNull) {
      guard let value = raw as? [String: Any], let used = Parsing.percent(value["used_percentage"])
      else { throw CollectError(.schema) }
      weekly = (used, Parsing.epoch(value["resets_at"]))
    }
    // Assets/claude-statusline-capture.sh writes `observedAt` (`time.time()`) and the file together.
    // When they differ after copying, editing, or clock changes, use the earlier time so the value
    // cannot look fresher than either record.
    return QuotaSnapshot(
      weeklyUsedPercent: weekly?.used, weeklyResetsAt: weekly?.resetsAt,
      observedAt: min(observed, modifiedAt), fetchedAt: now, source: .claudeStatusline)
  }
}

actor ClaudeVersionCache {
  static let shared = ClaudeVersionCache()
  /// User-Agent version used while no `claude --version` read has succeeded. It only keeps the
  /// CLI's `X.Y.Z` format; no server behavior has been verified to depend on this exact value.
  static let fallback = "2.1.0"
  /// Concurrent callers share one in-flight read; only a successful read stays cached.
  private var task: Task<String?, Never>?
  func version(executable: String, runner: any CommandRunning) async -> String {
    let task = self.task ?? Task { await Self.read(executable: executable, runner: runner) }
    self.task = task
    let version = await task.value
    // A failed read (for example a timeout right after login) is retried by the next fetch.
    if version == nil, self.task == task { self.task = nil }
    return version ?? Self.fallback
  }
  private static func read(executable: String, runner: any CommandRunning) async -> String? {
    guard
      let output = try? await runner.run(
        executable: executable, arguments: ["--version"], environment: [:], timeout: 5),
      output.status == 0,
      let text = String(data: output.data, encoding: .utf8),
      let first = text.split(whereSeparator: \.isWhitespace).first,
      first.range(of: #"^\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.-]+)?$"#, options: .regularExpression)
        != nil
    else { return nil }
    return String(first)
  }
}

public protocol ClaudeTokenRefreshing: Sendable {
  /// Starts a background CLI run for an expired access token and returns without waiting for it.
  /// The same token is retried a bounded number of times, spaced apart, before giving up.
  @discardableResult
  func refreshInBackground(executable: String, account: Account, expired: OAuthCredential) async
    -> Task<Void, Never>?
}
/// One line of `token-refresh.log`. Holds no token, prompt, or CLI output.
public struct TokenRefreshLogEntry: Codable, Equatable, Sendable {
  public enum Event: String, Codable, Sendable { case started, finished }
  /// `exited` carries `exitStatus`; `timedOut` hit the deadline; `launchFailed` never started the CLI.
  public enum Outcome: String, Codable, Sendable { case exited, timedOut, launchFailed }
  public var event: Event
  public var time: Date
  public var account: UUID
  public var configDir: String
  public var outcome: Outcome?
  public var exitStatus: Int32?
  public var durationSeconds: Double?
  public init(
    event: Event, time: Date, account: UUID, configDir: String, outcome: Outcome? = nil,
    exitStatus: Int32? = nil, durationSeconds: Double? = nil
  ) {
    self.event = event
    self.time = time
    self.account = account
    self.configDir = configDir
    self.outcome = outcome
    self.exitStatus = exitStatus
    self.durationSeconds = durationSeconds
  }
}
public protocol TokenRefreshLogging: Sendable {
  func append(_ entry: TokenRefreshLogEntry)
}
/// Appends JSON lines to `<app data>/token-refresh.log`, keeping one previous file (`.1`) once it reaches `maxBytes`.
public struct TokenRefreshLog: TokenRefreshLogging {
  public let file: URL
  public let maxBytes: Int
  public init(directory: URL = Paths.applicationSupport, maxBytes: Int = 262_144) {
    file = directory.appendingPathComponent("token-refresh.log")
    self.maxBytes = maxBytes
  }
  public func append(_ entry: TokenRefreshLogEntry) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = .sortedKeys
    guard var line = try? encoder.encode(entry) else { return }
    line.append(10)
    PrivateLogFile.append(line, to: file, maxBytes: maxBytes)
  }
}

/// Lets the official CLI refresh an expired token; the app itself never uses the refresh token or writes the Keychain.
/// Verified 2026-11-13: a `claude -p` call refreshes and rotates the stored token even when the model reply is refused,
/// while `claude auth status` does not refresh.
public actor ClaudeTokenRefresher: ClaudeTokenRefreshing {
  public static let shared = ClaudeTokenRefresher()
  /// Smallest model call; no tools, sessions, settings (hooks, plugins), MCP servers, or slash commands.
  public static let arguments = [
    "-p", "Reply with OK.", "--model", "haiku", "--tools", "", "--no-session-persistence",
    "--setting-sources", "", "--strict-mcp-config", "--disable-slash-commands",
  ]
  public static let timeout: TimeInterval = 60
  /// Re-runs allowed after the first run while the same expired token is still in the Keychain.
  public static let maxRetries = 3
  /// Minimum gap between runs for the same expired token.
  public static let retryInterval: TimeInterval = 1800
  private let runner: any CommandRunning
  private let log: any TokenRefreshLogging
  private let clock: any UsageClock
  private let workingDirectory: URL
  /// Runs started and the last start time, keyed by the fingerprint of (config dir, expired token).
  /// Memory only: an app restart starts over.
  private var attempts: [String: (runs: Int, lastStart: Date)] = [:]
  public init(
    runner: any CommandRunning = LiveCommandRunner(),
    log: any TokenRefreshLogging = TokenRefreshLog(), clock: any UsageClock = SystemClock(),
    workingDirectory: URL = Paths.claudeRefreshWorkdir()
  ) {
    self.runner = runner
    self.log = log
    self.clock = clock
    self.workingDirectory = workingDirectory
  }
  /// Runs the CLI the way it stored the expired login, so it refreshes that same Keychain item.
  @discardableResult
  public func refreshInBackground(executable: String, account: Account, expired: OAuthCredential)
    -> Task<Void, Never>?
  {
    let expiredToken = expired.accessToken
    // Seeing the same expired token again means the previous run did not refresh it. Retry a few times,
    // spaced apart, to recover from transient failures without re-running every poll after a permanent
    // one (for example an ended login). The CLI exit status cannot tell these apart.
    let key = Paths.fingerprint(account.expandedDirectory + "\u{0}" + expiredToken)
    let started = clock.now()
    if let previous = attempts[key] {
      guard previous.runs <= Self.maxRetries,
        started.timeIntervalSince(previous.lastStart) >= Self.retryInterval
      else { return nil }
    }
    attempts[key] = ((attempts[key]?.runs ?? 0) + 1, started)
    let runner = runner
    let environment = Paths.claudeEnvironment(
      configDir: account.expandedDirectory, variable: expired.configDirVariable)
    let workingDirectory = workingDirectory
    // A missing directory makes the launch fail, which is logged as launchFailed.
    try? FileManager.default.createDirectory(
      at: workingDirectory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    log.append(
      TokenRefreshLogEntry(
        event: .started, time: started, account: account.id, configDir: account.expandedDirectory))
    // Detached so a collection restart does not cancel a refresh that may already be rotating the token.
    return Task.detached {
      var outcome = TokenRefreshLogEntry.Outcome.exited
      var status: Int32?
      do {
        // Output is discarded: it may contain the model reply and is never logged.
        status = try await runner.run(
          executable: executable, arguments: Self.arguments, environment: environment,
          currentDirectory: workingDirectory, timeout: Self.timeout
        ).status
      } catch let error as CollectError where error.kind == .timeout {
        outcome = .timedOut
      } catch {
        outcome = .launchFailed
      }
      await self.finish(account: account, started: started, outcome: outcome, status: status)
    }
  }
  private func finish(
    account: Account, started: Date, outcome: TokenRefreshLogEntry.Outcome, status: Int32?
  ) {
    let now = clock.now()
    log.append(
      TokenRefreshLogEntry(
        event: .finished, time: now, account: account.id, configDir: account.expandedDirectory,
        outcome: outcome, exitStatus: status,
        durationSeconds: (now.timeIntervalSince(started) * 1000).rounded() / 1000))
  }
}

public struct ClaudeUsageCollector: Collector {
  private let credentials: any CredentialReading
  private let transport: any UsageHTTPTransport
  private let statusline: any StatuslineReading
  private let identity: any ClaudeIdentityReading
  private let runner: any CommandRunning
  private let clock: any UsageClock
  private let claudePath: @Sendable () -> String?
  private let source: ClaudeSource
  private let refresher: (any ClaudeTokenRefreshing)?
  public init(
    credentials: any CredentialReading = ClaudeCredentialReader(),
    transport: any UsageHTTPTransport = EphemeralHTTPTransport(),
    statusline: any StatuslineReading = StatuslineReader(),
    identity: any ClaudeIdentityReading = ClaudeIdentityReader(),
    runner: any CommandRunning = LiveCommandRunner(), clock: any UsageClock = SystemClock(),
    source: ClaudeSource = .oauthWithStatusline,
    refresher: (any ClaudeTokenRefreshing)? = ClaudeTokenRefresher.shared,
    claudePath: @escaping @Sendable () -> String? = { Executables.resolveClaude() }
  ) {
    self.credentials = credentials
    self.transport = transport
    self.statusline = statusline
    self.identity = identity
    self.runner = runner
    self.clock = clock
    self.claudePath = claudePath
    self.source = source
    self.refresher = refresher
  }
  public func fetch(_ account: Account) async -> Result<CollectedUsage, CollectError> {
    // Statusline-only must not touch credentials, identity files, the CLI, or HTTP. Without the
    // identity file there is no email, so any email from an earlier source is cleared.
    if source == .statuslineOnly {
      guard let snapshot = statusline.read(configDir: account.expandedDirectory, now: clock.now())
      else {
        let missing = Paths.isMissingDirectory(account.expandedDirectory)
        return .failure(
          CollectError(missing ? .configDirectoryNotFound : .statuslineMissing, email: .absent))
      }
      return .success(CollectedUsage(snapshot, email: .absent))
    }
    var variable: ClaudeConfigDirVariable?
    do {
      let credential = try await credentials.read(configDir: account.expandedDirectory)
      variable = credential.configDirVariable
      // Expiry alone means the CLI has not refreshed lately; 401 and missing credentials stay authRequired.
      guard credential.expiresAt > clock.now() else {
        // The refreshed token is picked up by the next scheduled fetch, which re-reads the Keychain.
        if let refresher, let path = claudePath() {
          await refresher.refreshInBackground(
            executable: path, account: account, expired: credential)
        }
        throw CollectError(.tokenExpired)
      }
      var version = ClaudeVersionCache.fallback
      if let path = claudePath() {
        version = await ClaudeVersionCache.shared.version(executable: path, runner: runner)
      }
      // Unofficial endpoint that Claude Code reads its own usage from. The path, the `oauth-2025-04-20`
      // beta value, and the `claude-cli/<version> (external, <entrypoint>)` User-Agent format were found
      // in the Claude Code 2.1.322 binary on 2026-11-15; the CLI's actual header set was not captured.
      var request = URLRequest(url: Self.usageURL(credential))
      request.httpMethod = "GET"
      request.setValue("Bearer " + credential.accessToken, forHTTPHeaderField: "Authorization")
      request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")
      let response = try await transport.send(request)
      switch response.status {
      case 200: break
      case 401: throw CollectError(.authRequired)
      case 429:
        throw CollectError(
          .rateLimited, retryAt: Self.retryAt(response.retryAfter, now: clock.now()))
      default: throw CollectError(.http(response.status))
      }
      var snapshot = try Self.parse(response.body, now: clock.now())
      let login = identity.read(configDir: account.expandedDirectory, variable: variable)
      snapshot.identityFingerprint = login.fingerprint
      return .success(CollectedUsage(snapshot, email: login.email))
    } catch {
      let collectError = error as? CollectError
      let login = identity.read(configDir: account.expandedDirectory, variable: variable)
      var fallback = statusline.read(configDir: account.expandedDirectory, now: clock.now())
      fallback?.identityFingerprint = login.fingerprint
      var kind = collectError?.kind ?? .transport
      // `variable` is nil only when no login was found. A stored login that failed keeps its own cause.
      if variable == nil, kind == .authRequired,
        Paths.isMissingDirectory(account.expandedDirectory)
      {
        kind = .configDirectoryNotFound
      }
      return .failure(
        CollectError(kind, fallback: fallback, retryAt: collectError?.retryAt, email: login.email))
    }
  }
  /// Longest `Retry-After` honored; a larger value is clamped so a bad header cannot stop polling for days.
  public static let maximumRetryAfter: TimeInterval = 86_400
  /// Parses `Retry-After` as delay seconds or an HTTP date (RFC 9110 §10.2.3).
  public static func retryAt(_ header: String?, now: Date) -> Date? {
    guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
      return nil
    }
    let delay: TimeInterval
    if value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber), let seconds = TimeInterval(value)
    {
      delay = seconds
    } else {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(identifier: "GMT")
      formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
      guard let date = formatter.date(from: value) else { return nil }
      delay = date.timeIntervalSince(now)
    }
    return now.addingTimeInterval(min(maximumRetryAfter, max(0, delay)))
  }
  public static func parse(_ data: Data, now: Date) throws -> QuotaSnapshot {
    // Of the usage windows only `seven_day` is read; `cedar_ember` adds held resets. Verified 2026-11-15
    // against two Claude accounts (Claude Code 2.1.322): `seven_day` is present, while `five_hour`,
    // `seven_day_sonnet`, and `seven_day_opus` are null. These observations do not establish the
    // response shape for every account.
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let raw = root["seven_day"]
    else { throw CollectError(.schema) }
    var weekly: (used: Double, resetsAt: Date?)?
    if !(raw is NSNull) {
      guard let value = raw as? [String: Any], let used = Parsing.percent(value["utilization"])
      else { throw CollectError(.schema) }
      weekly = (used, Parsing.isoDate(value["resets_at"]))
    }
    return QuotaSnapshot(
      weeklyUsedPercent: weekly?.used, weeklyResetsAt: weekly?.resetsAt, observedAt: now,
      fetchedAt: now, source: .claudeOAuth,
      availableResets: availableResets(root["cedar_ember"], now: now))
  }
  /// Adds Claude Code's banked-reset read to the usage request when the token has the scope Claude Code
  /// requires for it. Claude Code 2.1.331 (binary inspected 2026-11-24) sends
  /// `/api/oauth/usage?cedar_ember=1&skip_spend=1` only for tokens with `user:profile`. A live read that
  /// day returned `seven_day` and `cedar_ember` in the same reply, so this stays one request. `skip_spend`
  /// drops spend fields that Deltavee does not read. Without the parameter `cedar_ember` is null
  /// (https://github.com/shuv1337/shuvquota/blob/master/docs/claude-limit-resets.md).
  static func usageURL(_ credential: OAuthCredential) -> URL {
    let base = "https://api.anthropic.com/api/oauth/usage"
    let reads = credential.scopes?.contains("user:profile") ?? false
    return URL(string: reads ? base + "?cedar_ember=1&skip_spend=1" : base)!
  }
  /// Reads held resets from `cedar_ember`, counting them as Claude Code 2.1.331 does when it decides an
  /// account holds an unused reset (binary inspected 2026-11-24): `eligible` is true and a grant has
  /// `resets_left > 0`, is not `paused`, and has not reached `ends_at`. `usable_now`, `starts_at`, and
  /// `cooldown_until` describe when a reset can be redeemed, not whether it is held, so they are not read.
  /// A grant fully restores the weekly quota when its `clears` lists `seven_day`, the window Deltavee
  /// shows; a live grant with `type: weekly` and a sample with `type: full` both did
  /// (https://github.com/steipete/CodexBar/issues/5073), so `type` is not read. A grant without
  /// `seven_day` can still restore part of that window: a Fable limit reset gives back only the weekly
  /// usage spent on Fable models (https://support.claude.com/en/articles/17506494, checked 2026-12-08).
  /// A malformed grant is skipped, as Claude Code does. A missing block, `eligible: false` (also
  /// returned for an outdated `claude-cli` User-Agent version), or a malformed block leaves resets
  /// unknown.
  static func availableResets(_ value: Any?, now: Date) -> AvailableResets? {
    guard let status = value as? [String: Any], status["eligible"] as? Bool == true,
      let grants = status["grants"] as? [Any]
    else { return nil }
    var count = 0
    var weekly = 0
    var earliest: Date?
    var weeklyEarliest: Date?
    var otherEarliest: Date?
    for case let grant as [String: Any] in grants {
      guard let left = Parsing.count(grant["resets_left"]), let paused = grant["paused"] as? Bool,
        let clears = grant["clears"] as? [String]
      else { continue }
      let rawEnd = grant["ends_at"]
      let end = Parsing.isoDate(rawEnd)
      guard rawEnd == nil || rawEnd is NSNull || end != nil else { continue }
      guard left > 0, !paused, end.map({ $0 > now }) ?? true else { continue }
      count += left
      if let end { earliest = min(earliest ?? end, end) }
      if clears.contains("seven_day") {
        weekly += left
        if let end { weeklyEarliest = min(weeklyEarliest ?? end, end) }
      } else if let end {
        otherEarliest = min(otherEarliest ?? end, end)
      }
    }
    return AvailableResets(
      count: count, listedCount: count, earliestListedExpiry: earliest, weeklyCount: weekly,
      weeklyEarliestExpiry: weeklyEarliest, otherEarliestExpiry: otherEarliest)
  }
}
