import Foundation

/// Reads the Gemini weekly quota from the official Antigravity CLI (`agy`). Deltavee never reads the
/// CLI's credentials: Google's terms bar using them in third-party software but permit running the
/// unmodified CLI in headless mode (https://antigravity.google/terms, checked 2026-12-27).
public struct AntigravityUsageCollector: Collector {
  /// First version with `agy login --status` (https://agentsroom.dev/blog/multiple-accounts-antigravity-cli,
  /// checked 2026-12-27); `agy usage` came earlier, in 1.5.22. A CLI without a subcommand can take its
  /// name as a prompt and spend quota, so an older or unreadable version is never asked.
  static let minimumVersion = [1, 5, 28]
  private let runner: any CommandRunning
  private let clock: any UsageClock
  private let root: URL
  private let executable: @Sendable () -> String?
  public init(
    runner: any CommandRunning = LiveCommandRunner(), clock: any UsageClock = SystemClock(),
    root: URL = Paths.applicationSupport,
    executable: @escaping @Sendable () -> String? = { Executables.resolveAntigravity() }
  ) {
    self.runner = runner
    self.clock = clock
    self.root = root
    self.executable = executable
  }
  public func fetch(_ account: Account) async -> Result<CollectedUsage, CollectError> {
    guard let executable = executable() else { return .failure(CollectError(.binaryNotFound)) }
    var email = EmailObservation.unknown
    do {
      let workspace = try AntigravityWorkspace(root: root)
      func run(_ arguments: [String], timeout: TimeInterval) async throws -> CommandOutput {
        // Without `--log-file` every run leaves a new file in `~/.gemini/antigravity-cli/log`.
        // Verified 2026-12-27 with agy 1.6.4; the flag must come before the subcommand.
        try await runner.run(
          executable: executable, arguments: ["--log-file", "/dev/null"] + arguments,
          environment: workspace.environment, currentDirectory: workspace.workdir, timeout: timeout)
      }
      let version = try await run(["--version"], timeout: 10)
      guard version.status == 0, let installed = Self.version(version.data) else {
        throw CollectError(.process)
      }
      guard !installed.lexicographicallyPrecedes(Self.minimumVersion) else {
        throw CollectError(.antigravityOutdated)
      }
      // Verified 2026-12-27 with agy 1.6.4: exit 0 prints `Signed in as <email> (Google OAuth).`, and
      // exit 1 means not signed in.
      let login = try await run(["login", "--status"], timeout: 10)
      switch login.status {
      case 0: email = Self.email(login.data)
      case 1:
        email = .absent
        throw CollectError(.authRequired)
      default: throw CollectError(.process)
      }
      // Answers without a model call (https://antigravity.google/docs/cli/commands/usage). A signed-in
      // account can still be refused, for example until Google verifies it; the reason goes to stderr.
      // Observed 2026-12-27 with agy 1.6.4 (exit 1).
      let usage = try await run(["usage", "--json"], timeout: 30)
      guard usage.status == 0 else { throw CollectError(.antigravityUsageFailed) }
      var snapshot = try Self.parse(usage.data, now: clock.now())
      // The CLI keeps one login per Mac, so the email is what tells a changed account apart.
      if case .address(let address) = email {
        snapshot.identityFingerprint = Paths.fingerprint(address.lowercased())
      }
      return .success(CollectedUsage(snapshot, email: email))
    } catch {
      return .failure(
        CollectError((error as? CollectError)?.kind ?? .process, email: email))
    }
  }
  static func version(_ data: Data) -> [Int]? {
    guard let match = String(decoding: data, as: UTF8.self).firstMatch(of: /(\d+)\.(\d+)\.(\d+)/),
      let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3)
    else { return nil }
    return [major, minor, patch]
  }
  /// A signed-in answer without a readable address leaves the email unknown.
  static func email(_ data: Data) -> EmailObservation {
    guard
      let match = String(decoding: data, as: UTF8.self).firstMatch(of: /Signed in as (\S+@\S+)/)
    else { return .unknown }
    return .address(String(match.1))
  }
  /// Reads the weekly bucket of the `Gemini Models` group from `command.data.groups`. Other groups
  /// (Claude and GPT models) and the 5-hour bucket are ignored.
  ///
  /// The bucket's keys and types (`window`, `disabled`, optional `remaining_fraction`, and
  /// `reset_time`) were read from the agy 1.6.4 binary on 2026-12-27. The nesting, the group name, and
  /// the `weekly` window come from a published agy 1.6.1 reply
  /// (https://getusage.app/blog/how-to-check-antigravity-quota/). No successful reply was observed
  /// first-hand.
  public static func parse(_ data: Data, now: Date) throws -> QuotaSnapshot {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let command = root["command"] as? [String: Any],
      let payload = command["data"] as? [String: Any],
      let groups = payload["groups"] as? [[String: Any]]
    else { throw CollectError(.schema) }
    var snapshot = QuotaSnapshot(
      weeklyUsedPercent: nil, observedAt: now, fetchedAt: now, source: .antigravityCLI)
    // Which groups and limits exist depends on the plan, so a missing one is not a failure.
    guard
      let gemini = groups.first(where: {
        ($0["name"] as? String)?.caseInsensitiveCompare("Gemini Models") == .orderedSame
      })
    else { return snapshot }
    guard let buckets = gemini["buckets"] as? [[String: Any]] else { throw CollectError(.schema) }
    guard
      let weekly = buckets.first(where: {
        $0["window"] as? String == "weekly" && $0["disabled"] as? Bool != true
      }),
      // A limit counted in units instead of a fraction has no percentage to show.
      let fraction = weekly["remaining_fraction"]
    else { return snapshot }
    guard let remaining = Parsing.fraction(fraction) else { throw CollectError(.schema) }
    snapshot.weeklyUsedPercent = (1 - remaining) * 100
    // The CLI has reported an unset reset time as the Unix epoch
    // (https://github.com/aqua5230/usage/blob/main/CHANGELOG.md).
    snapshot.weeklyResetsAt = Parsing.isoDate(weekly["reset_time"]).flatMap {
      $0.timeIntervalSince1970 > 0 ? $0 : nil
    }
    return snapshot
  }
}

/// App-owned directories for background `agy` runs: an empty working directory, and a command
/// directory placed first on `PATH` whose `open` does nothing.
private struct AntigravityWorkspace {
  let workdir: URL
  let environment: [String: String]
  /// Throws when the `open` replacement is not in place, so `agy` never runs without it.
  init(root: URL) throws {
    let files = FileManager.default
    let base = root.appendingPathComponent("antigravity", isDirectory: true)
    let commands = base.appendingPathComponent("bin", isDirectory: true)
    workdir = base.appendingPathComponent("work", isDirectory: true)
    for directory in [commands, workdir] {
      try files.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    // `agy` starts a browser sign-in through `open` on `PATH` (verified 2026-12-27 with agy 1.6.4 in an
    // empty home). A background run can reach that when a token refresh fails, for example while the
    // network reconnects after wake (https://github.com/aqua5230/usage/blob/main/CHANGELOG.md).
    let open = commands.appendingPathComponent("open").path
    let disabled = "/usr/bin/false"
    if (try? files.destinationOfSymbolicLink(atPath: open)) != disabled {
      if (try? files.attributesOfItem(atPath: open)) != nil { try files.removeItem(atPath: open) }
      try files.createSymbolicLink(atPath: open, withDestinationPath: disabled)
    }
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    environment = [
      "PATH": commands.path + ":" + (path.isEmpty ? "/usr/bin:/bin:/usr/sbin:/sbin" : path),
      // Polling must not start a CLI update. The Homebrew launcher sets the same variable
      // (verified 2026-12-27 with agy 1.6.4).
      "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
    ]
  }
}
