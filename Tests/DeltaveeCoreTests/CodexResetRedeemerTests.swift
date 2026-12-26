import Foundation
import Testing

@testable import DeltaveeCore

/// Runs the redeemer against a fake `codex app-server` process that records what it is asked.
/// Serialized because starting every fake process at once can outlast the short deadline of the
/// unanswered-request test.
@Suite(.serialized) struct CodexResetRedeemerTests {
  private let now = Date(timeIntervalSince1970: 1_900_000_000)

  private final class FakeCodex {
    let directory: URL
    var executable: String { directory.appendingPathComponent("codex").path }
    /// `reply` nil leaves the redemption unanswered; `exits` ends the process instead.
    init(limits: String, reply: String?, exits: Bool = false) throws {
      directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let script = """
        #!/bin/sh
        read -r initialize
        printf '%s\\n' '{"id":1,"result":{}}'
        read -r initialized
        read -r limits
        /bin/cat "$CODEX_HOME/limits"
        while read -r request; do
          printf '%s\\n' "$request" >> "$CODEX_HOME/requests"
          if [ -f "$CODEX_HOME/exits" ]; then exit 1; fi
          if [ -f "$CODEX_HOME/reply" ]; then /bin/cat "$CODEX_HOME/reply"; fi
        done
        """
      try write("codex", script)
      try write("limits", limits + "\n")
      if let reply { try write("reply", reply + "\n") }
      if exits { try write("exits", "") }
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    private func write(_ name: String, _ text: String) throws {
      try Data(text.utf8).write(to: directory.appendingPathComponent(name))
    }
    func requests() throws -> [[String: Any]] {
      let file = directory.appendingPathComponent("requests")
      guard FileManager.default.fileExists(atPath: file.path) else { return [] }
      return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
        try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
      }
    }
  }

  private func credit(
    _ id: String, type: String = "codexRateLimits", status: String = "available",
    expiresAt: String = "1900900000"
  ) -> String {
    #"{"id":"\#(id)","resetType":"\#(type)","status":"\#(status)","grantedAt":1,"expiresAt":\#(expiresAt)}"#
  }
  private func limits(account: String? = "fake-account", credits: [String]) -> String {
    let account = account.map { "\"\($0)\"" } ?? "null"
    return
      #"{"id":2,"result":{"accountId":\#(account),"rateLimits":{"primary":{"usedPercent":91,"windowDurationMins":10080}},"rateLimitResetCredits":{"availableCount":\#(credits.count),"credits":[\#(credits.joined(separator: ","))]}}}"#
  }
  private func outcome(_ value: String) -> String { #"{"id":3,"result":{"outcome":"\#(value)"}}"# }
  private let attempt = ResetAttempt(
    reset: RedeemableReset(
      id: "first", expiresAt: nil, identityFingerprint: Paths.fingerprint("fake-account")))

  private func redeem(
    _ codex: FakeCodex, attempt: ResetAttempt? = nil, timeout: TimeInterval = 10,
    isRetry: Bool = false
  ) async -> ResetUseResult {
    let executable = codex.executable
    return await CodexResetRedeemer(
      clock: FixedClock(date: now), timeout: timeout, executable: { executable }
    ).redeem(
      attempt ?? self.attempt,
      account: Account(name: "", provider: .openai, configDir: codex.directory.path),
      isRetry: isRetry)
  }

  @Test(arguments: [
    (#"{"id":3,"result":{"outcome":"reset"}}"#, ResetUseResult.used),
    (#"{"id":3,"result":{"outcome":"alreadyRedeemed"}}"#, .used),
    (#"{"id":3,"result":{"outcome":"nothingToReset"}}"#, .nothingToReset),
    (#"{"id":3,"result":{"outcome":"noCredit"}}"#, .unavailable),
    (#"{"id":3,"result":{"outcome":"fake-new-outcome"}}"#, .unknown),
    (#"{"id":3,"error":{"code":-32600,"message":"fake unknown method"}}"#, .notUsed),
    (#"{"id":3,"error":{"code":-32603,"message":"fake consume timed out"}}"#, .unknown),
  ])
  func mapsReplies(reply: String, expected: ResetUseResult) async throws {
    let codex = try FakeCodex(limits: limits(credits: [credit("first")]), reply: reply)
    #expect(await redeem(codex) == expected)
  }

  @Test func asksOnceForTheConfirmedResetWithItsKey() async throws {
    let codex = try FakeCodex(
      limits: limits(credits: [credit("other"), credit("first")]), reply: outcome("reset"))
    #expect(await redeem(codex) == .used)
    let requests = try codex.requests()
    #expect(requests.count == 1)
    #expect(requests.first?["method"] as? String == "account/rateLimitResetCredit/consume")
    let params = try #require(requests.first?["params"] as? [String: String])
    #expect(
      params == ["creditId": "first", "idempotencyKey": attempt.idempotencyKey.uuidString])
  }

  @Test(arguments: ["another-account", nil])
  func sendsNothingForAnotherOrUnidentifiedAccount(account: String?) async throws {
    for isRetry in [false, true] {
      let codex = try FakeCodex(
        limits: limits(account: account, credits: [credit("first")]), reply: outcome("reset"))
      #expect(await redeem(codex, isRetry: isRetry) == .accountNotConfirmed)
      #expect(try codex.requests().isEmpty)
    }
  }

  /// The attempt carries the blank value's own fingerprint, as an earlier blank reply would have given.
  @Test(arguments: ["", " \\t"])
  func blankAccountNeverMatchesAnotherBlankReply(account: String) async throws {
    let decoded = account.replacingOccurrences(of: "\\t", with: "\t")
    let blank = ResetAttempt(
      reset: RedeemableReset(
        id: "first", expiresAt: nil, identityFingerprint: Paths.fingerprint(decoded)))
    for isRetry in [false, true] {
      let codex = try FakeCodex(
        limits: limits(account: account, credits: [credit("first")]), reply: outcome("reset"))
      #expect(await redeem(codex, attempt: blank, isRetry: isRetry) == .accountNotConfirmed)
      #expect(try codex.requests().isEmpty)
    }
  }

  @Test(arguments: [
    #"{"id":"first","resetType":"codexRateLimits","status":"available","grantedAt":1}"#,
    #"{"id":"first","resetType":"codexRateLimits","status":"available","expiresAt":"1900900000"}"#,
    #"{"id":"first","resetType":"codexRateLimits","status":"available","expiresAt":true}"#,
  ])
  func sendsNothingWhenTheExpiryIsMissingOrMalformed(credit: String) async throws {
    let codex = try FakeCodex(limits: limits(credits: [credit]), reply: outcome("reset"))
    #expect(await redeem(codex) == .unavailable)
    #expect(try codex.requests().isEmpty)
  }

  @Test(arguments: ["", "  "])
  func sendsNothingForABlankResetID(id: String) async throws {
    let blank = ResetAttempt(
      reset: RedeemableReset(
        id: id, expiresAt: nil, identityFingerprint: Paths.fingerprint("fake-account")))
    let codex = try FakeCodex(limits: limits(credits: [credit(id)]), reply: outcome("reset"))
    #expect(await redeem(codex, attempt: blank) == .unavailable)
    #expect(try codex.requests().isEmpty)
  }

  @Test func unlistedResetIsRequestedOnlyByARetry() async throws {
    let codex = try FakeCodex(
      limits: limits(credits: [credit("other")]), reply: outcome("alreadyRedeemed"))
    #expect(await redeem(codex) == .unavailable)
    #expect(try codex.requests().isEmpty)
    #expect(await redeem(codex, isRetry: true) == .used)
    #expect(try codex.requests().count == 1)
  }

  @Test func missingAnswerIsUnknownAndFailureBeforeTheRequestIsNot() async throws {
    let listed = limits(credits: [credit("first")])
    let silent = try FakeCodex(limits: listed, reply: nil)
    #expect(await redeem(silent, timeout: 5) == .unknown)
    #expect(try silent.requests().count == 1, "The deadline must pass after the request is sent")
    #expect(await redeem(try FakeCodex(limits: listed, reply: nil, exits: true)) == .unknown)

    let signedOut = try FakeCodex(
      limits: #"{"id":2,"error":{"code":-32600,"message":"fake auth required"}}"#,
      reply: outcome("reset"))
    #expect(await redeem(signedOut) == .notUsed)
    #expect(try signedOut.requests().isEmpty)
  }

  @Test func onlyIdentifiableCurrentCodexResetsAreRedeemableEarliestFirst() throws {
    let credits = [
      credit("never", expiresAt: "null"), credit("late", expiresAt: "1900900000"),
      credit("soon", expiresAt: "1900200000"), credit("", expiresAt: "1900100000"),
      credit("type", type: "unknown", expiresAt: "1900100000"),
      credit("used", status: "redeemed", expiresAt: "1900100000"),
      credit("expired", expiresAt: "1900000000"),
    ]
    let reply = try CodexAppServerCollector.parseReply(
      Data(limits(credits: credits).utf8), now: now)
    #expect(reply.redeemable.map(\.id) == ["soon", "late", "never"])
    let unidentified = try CodexAppServerCollector.parseReply(
      Data(limits(account: nil, credits: credits).utf8), now: now)
    #expect(unidentified.redeemable.isEmpty)
    #expect(unidentified.snapshot.availableResets?.count == credits.count)
  }
}
