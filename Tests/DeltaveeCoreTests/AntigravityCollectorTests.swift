import Foundation
import Testing

@testable import DeltaveeCore

private actor FakeAgy: CommandRunning {
  struct Call: Sendable {
    let arguments: [String]
    let environment: [String: String]
    let currentDirectory: URL?
  }
  private(set) var calls: [Call] = []
  /// Replies keyed by the arguments after the log flag; a missing key times out.
  private let replies: [String: CommandOutput]
  init(_ replies: [String: CommandOutput]) { self.replies = replies }
  var commands: [String] { calls.map { $0.arguments.dropFirst(2).joined(separator: " ") } }
  func run(
    executable: String, arguments: [String], environment: [String: String],
    currentDirectory: URL?, timeout: TimeInterval
  ) async throws -> CommandOutput {
    calls.append(
      Call(arguments: arguments, environment: environment, currentDirectory: currentDirectory))
    guard let reply = replies[arguments.dropFirst(2).joined(separator: " ")] else {
      throw CollectError(.timeout)
    }
    return reply
  }
}

private func output(_ text: String, status: Int32 = 0) -> CommandOutput {
  CommandOutput(status: status, data: Data(text.utf8))
}

/// A usage reply whose Gemini weekly bucket has the given members.
private func reply(weekly: String) -> String {
  #"""
  {"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": [
    {"name": "Claude and GPT models", "buckets": [
      {"name": "Weekly", "window": "weekly", "remaining_fraction": 0.1}]},
    {"name": "Gemini Models", "buckets": [
      {"name": "Five hour", "window": "5h", "remaining_fraction": 0.2},
      {"name": "Weekly", "window": "weekly"\#(weekly.isEmpty ? "" : ", " + weekly)}]}
  ]}}}
  """#
}

@Suite struct AntigravityCollectorTests {
  private let now = Date(timeIntervalSince1970: 1_900_007_200)
  private let account = Account(
    name: "", provider: .google, configDir: Provider.google.defaultConfigDir)
  private let signedIn = output("Signed in as Person@example.com (Google OAuth).\n")

  private func withRoot<T>(_ body: (URL) async throws -> T) async throws -> T {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    return try await body(root)
  }
  private func collector(_ runner: any CommandRunning, root: URL, path: String? = "/fake/agy")
    -> AntigravityUsageCollector
  {
    AntigravityUsageCollector(
      runner: runner, clock: FixedClock(date: now), root: root, executable: { path })
  }
  private func failure(_ result: Result<CollectedUsage, CollectError>) -> CollectError? {
    if case .failure(let error) = result { return error }
    return nil
  }

  @Test func readsOnlyTheGeminiWeeklyLimit() async throws {
    try await withRoot { root in
      let usage = reply(
        weekly: #""remaining_fraction": 0.75, "reset_time": "2030-03-20T22:13:16Z""#)
      let agy = FakeAgy([
        "--version": output("1.6.4\n"), "login --status": signedIn, "usage --json": output(usage),
      ])
      let collected = try await collector(agy, root: root).fetch(account).get()
      #expect(collected.snapshot.weeklyUsedPercent == 25)
      #expect(collected.snapshot.weeklyResetsAt == Date(timeIntervalSince1970: 1_900_275_196))
      #expect(collected.snapshot.observedAt == now)
      #expect(collected.snapshot.source == .antigravityCLI)
      #expect(collected.email == .address("Person@example.com"))
      #expect(
        collected.snapshot.identityFingerprint == Paths.fingerprint("person@example.com"))
      #expect(await agy.commands == ["--version", "login --status", "usage --json"])
      for call in await agy.calls {
        #expect(call.arguments.prefix(2) == ["--log-file", "/dev/null"])
        #expect(call.currentDirectory?.path == root.path + "/antigravity/work")
        #expect(call.environment["PATH"]?.hasPrefix(root.path + "/antigravity/bin:") == true)
      }
    }
  }

  @Test(arguments: [
    (#""remaining_fraction": 0"#, 100.0),
    (#""remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z""#, 0.0),
    (#""remaining_fraction": 0.5, "reset_time": "soon""#, 50.0),
  ])
  func boundaryFractionsKeepUsageWithoutAReset(weekly: String, used: Double) throws {
    let snapshot = try AntigravityUsageCollector.parse(Data(reply(weekly: weekly).utf8), now: now)
    #expect(snapshot.weeklyUsedPercent == used)
    #expect(snapshot.weeklyResetsAt == nil)
  }

  @Test(arguments: [
    reply(weekly: ""),
    reply(weekly: #""remaining_amount": 12"#),
    reply(weekly: #""remaining_fraction": 0.5, "disabled": true"#),
    #"{"command": {"data": {"groups": []}}}"#,
    #"{"command": {"data": {"groups": [{"name": "Claude and GPT models", "buckets": [{"window": "weekly", "remaining_fraction": 0.4}]}]}}}"#,
    #"{"command": {"data": {"groups": [{"name": "Gemini Models", "buckets": [{"window": "5h", "remaining_fraction": 0.4}]}]}}}"#,
  ])
  func aPlanWithoutAGeminiWeeklyShareIsUnavailableNotAFailure(json: String) throws {
    let snapshot = try AntigravityUsageCollector.parse(Data(json.utf8), now: now)
    #expect(snapshot.weeklyUsedPercent == nil)
    #expect(snapshot.weeklyResetsAt == nil)
  }

  @Test(arguments: [
    "", "not JSON", "{}", #"{"command": {"data": {}}}"#,
    #"{"command": {"data": {"groups": [{"name": "Gemini Models"}]}}}"#,
    reply(weekly: #""remaining_fraction": 1.5"#),
    reply(weekly: #""remaining_fraction": -0.1"#),
    reply(weekly: #""remaining_fraction": "0.5""#),
    reply(weekly: #""remaining_fraction": true"#),
  ])
  func unexpectedRepliesFailInsteadOfShowingAValue(json: String) {
    #expect(throws: CollectError(.schema)) {
      try AntigravityUsageCollector.parse(Data(json.utf8), now: now)
    }
  }

  @Test(arguments: [
    ("1.5.27", FailureKind.antigravityOutdated), ("0.9.99", .antigravityOutdated),
    ("unknown", .process),
  ])
  func anOlderOrUnreadableVersionIsNeverAskedForUsage(version: String, kind: FailureKind)
    async throws
  {
    try await withRoot { root in
      let agy = FakeAgy(["--version": output(version)])
      let result = await collector(agy, root: root).fetch(account)
      #expect(failure(result)?.kind == kind)
      #expect(await agy.commands == ["--version"])
    }
  }

  @Test func theMinimumVersionIsAccepted() async throws {
    try await withRoot { root in
      let agy = FakeAgy([
        "--version": output("1.5.28"), "login --status": signedIn,
        "usage --json": output(reply(weekly: #""remaining_fraction": 0.5"#)),
      ])
      #expect(failure(await collector(agy, root: root).fetch(account)) == nil)
    }
  }

  @Test func aSignedOutCLIAsksForSignInWithoutRequestingUsage() async throws {
    try await withRoot { root in
      let agy = FakeAgy(["--version": output("1.6.4"), "login --status": output("", status: 1)])
      let error = failure(await collector(agy, root: root).fetch(account))
      #expect(error?.kind == .authRequired)
      #expect(error?.email == .absent)
      #expect(await agy.commands == ["--version", "login --status"])
    }
  }

  @Test func aRefusedOrHangingUsageRequestKeepsTheSignInEmail() async throws {
    try await withRoot { root in
      let base = ["--version": output("1.6.4"), "login --status": signedIn]
      let refused = FakeAgy(base.merging(["usage --json": output("", status: 1)]) { $1 })
      let refusal = failure(await collector(refused, root: root).fetch(account))
      #expect(refusal?.kind == .antigravityUsageFailed)
      #expect(refusal?.email == .address("Person@example.com"))
      let timeout = failure(await collector(FakeAgy(base), root: root).fetch(account))
      #expect(timeout?.kind == .timeout)
      #expect(timeout?.email == .address("Person@example.com"))
    }
  }

  @Test func aMissingCLIOrUnusableWorkspaceLaunchesNothing() async throws {
    try await withRoot { root in
      let agy = FakeAgy([:])
      let missing = await collector(agy, root: root, path: nil).fetch(account)
      #expect(failure(missing)?.kind == .binaryNotFound)
      // A file where the directory belongs leaves no place for the disabled `open`.
      try Data().write(to: root.appendingPathComponent("antigravity"))
      let blocked = await collector(agy, root: root).fetch(account)
      #expect(failure(blocked)?.kind == .process)
      #expect(await agy.calls.isEmpty)
    }
  }

  /// The child process itself resolves `open` to the disabled command, even if a working one was
  /// left in its place.
  @Test func aBackgroundRunCannotOpenABrowser() async throws {
    try await withRoot { root in
      let bin = root.appendingPathComponent("antigravity/bin")
      try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
      let marker = root.appendingPathComponent("opened")
      func script(_ body: String, at url: URL) throws {
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
      }
      try script("touch '\(marker.path)'", at: bin.appendingPathComponent("open"))
      let agy = root.appendingPathComponent("agy")
      try script(
        """
        case "$3" in
          --version) echo 1.6.4 ;;
          login) echo 'Signed in as person@example.com (Google OAuth).' ;;
          usage) open about:blank && exit 3
            echo '{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.5}]}]}}}' ;;
        esac
        """, at: agy)
      let result = await collector(LiveCommandRunner(), root: root, path: agy.path).fetch(account)
      #expect(try result.get().snapshot.weeklyUsedPercent == 50)
      #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
  }
}
