import CoreFoundation
import Foundation

public struct CodexAppServerCollector: Collector {
  private static let weeklyMinutes = 10080
  private let transport: any CodexRPCTransport
  private let clock: any UsageClock
  private let executable: @Sendable () -> String?
  public init(
    transport: any CodexRPCTransport = LiveCodexRPCTransport(),
    clock: any UsageClock = SystemClock(),
    executable: @escaping @Sendable () -> String? = { Executables.resolveCodex() }
  ) {
    self.transport = transport
    self.clock = clock
    self.executable = executable
  }
  public func fetch(_ account: Account) async -> Result<CollectedUsage, CollectError> {
    guard let executable = executable() else { return .failure(CollectError(.binaryNotFound)) }
    let replies: CodexAppServerReplies
    do {
      replies = try await transport.read(
        executable: executable, configDir: account.expandedDirectory)
    } catch let error as CollectError { return .failure(error) } catch {
      return .failure(CollectError(.process))
    }
    // The account reply is applied whether or not the quota request succeeded.
    let email = Self.email(replies.account)
    do {
      let reply = try Self.parseReply(replies.rateLimits, now: clock.now())
      return .success(
        CollectedUsage(reply.snapshot, email: email, redeemableReset: reply.redeemable.first))
    } catch var error as CollectError {
      error.email = email
      return .failure(error)
    } catch {
      return .failure(CollectError(.process, email: email))
    }
  }
  /// Reads the email from an `account/read` reply. A null account (signed out) and logins other than
  /// ChatGPT (`apiKey`, `amazonBedrock`) answer "no email"; an error, a missing reply, or a ChatGPT
  /// account without an email leaves the email unknown. Verified 2026-11-23 against codex-cli 0.166.0
  /// with a ChatGPT login: `result.account` had the keys `email`, `planType`, `type` (`chatgpt`), and
  /// `workspaceName`. The null, `apiKey`, and `amazonBedrock` shapes come from the app-server
  /// documentation and were not observed: https://learn.chatgpt.com/docs/app-server#auth-endpoints
  public static func email(_ data: Data?) -> EmailObservation {
    guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      root["error"] == nil, let result = root["result"] as? [String: Any],
      let account = result["account"]
    else { return .unknown }
    if account is NSNull { return .absent }
    guard let fields = account as? [String: Any], let type = fields["type"] as? String else {
      return .unknown
    }
    if let email = EmailObservation.reported(fields["email"]) { return email }
    return type == "chatgpt" ? .unknown : .absent
  }
  public static func parse(_ data: Data, now: Date) throws -> QuotaSnapshot {
    try parseReply(data, now: now).snapshot
  }
  /// The quota plus the resets that can be redeemed by identifier, earliest expiry first.
  static func parseReply(_ data: Data, now: Date) throws
    -> (snapshot: QuotaSnapshot, redeemable: [RedeemableReset])
  {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw CollectError(.schema)
    }
    // app-server reports a missing login as a JSON-RPC error, not an HTTP status. Observed 2026-11-15 with
    // codex-cli 0.167.0 and an empty `CODEX_HOME`: code -32600, message "codex account authentication
    // required to read rate limits". The `auth` match covers it; the other words and code 401 are guesses
    // for other wordings, and any other error stays `.process`.
    if let error = root["error"] as? [String: Any] {
      let text = (error["message"] as? String ?? "").lowercased()
      let code = error["code"] as? Int
      if code == 401 || text.contains("auth") || text.contains("log in") || text.contains("login")
        || text.contains("logged in")
      {
        throw CollectError(.authRequired)
      }
      throw CollectError(.process)
    }
    guard let result = root["result"] as? [String: Any],
      let limits = result["rateLimits"] as? [String: Any]
    else { throw CollectError(.schema) }
    // The weekly window is identified by length, not by slot. Verified 2026-11-15 against two accounts
    // (codex-cli 0.167.0): `primary` is the 10080-minute window and `secondary` is null.
    // Windows of any other length are ignored.
    // App-server contract: https://learn.chatgpt.com/docs/app-server#auth-endpoints
    var weekly: (used: Double, resetsAt: Date?)?
    for key in ["primary", "secondary"] {
      guard let value = limits[key] as? [String: Any],
        value["windowDurationMins"] as? Int == Self.weeklyMinutes
      else { continue }
      // An invalid weekly value is a failure so the last good value is kept.
      guard let used = Parsing.percent(value["usedPercent"]) else { throw CollectError(.schema) }
      if weekly == nil { weekly = (used, Parsing.epoch(value["resetsAt"])) }
    }
    let identity = (result["accountId"] as? String) ?? (root["accountId"] as? String)
    // A blank identifier names no account, so two blank replies must not match each other.
    let fingerprint = identity.flatMap { Parsing.isBlank($0) ? nil : Paths.fingerprint($0) }
    let snapshot = QuotaSnapshot(
      weeklyUsedPercent: weekly?.used, weeklyResetsAt: weekly?.resetsAt, observedAt: now,
      fetchedAt: now, source: .codexAppServer, identityFingerprint: fingerprint,
      availableResets: availableResets(result["rateLimitResetCredits"]))
    return (
      snapshot,
      redeemableResets(result["rateLimitResetCredits"], identityFingerprint: fingerprint, now: now)
    )
  }
  /// Resets safe to redeem: from an identified account, available, not expired, of the documented
  /// `codexRateLimits` type, and with an identifier, because the server picks one when it is omitted.
  /// Only an explicit null expiry means the reset does not expire; a missing or malformed one is unknown.
  /// Types generated by `codex app-server generate-ts` (codex-cli 0.180.0, 2026-12-24).
  private static func redeemableResets(_ value: Any?, identityFingerprint: String?, now: Date)
    -> [RedeemableReset]
  {
    guard let identityFingerprint, let summary = value as? [String: Any],
      let credits = summary["credits"] as? [Any]
    else { return [] }
    return credits.compactMap { credit -> RedeemableReset? in
      guard let credit = credit as? [String: Any], credit["status"] as? String == "available",
        credit["resetType"] as? String == "codexRateLimits",
        let id = credit["id"] as? String, !Parsing.isBlank(id)
      else { return nil }
      let expiry = Parsing.epoch(credit["expiresAt"])
      guard expiry.map({ $0 > now }) ?? (credit["expiresAt"] is NSNull) else { return nil }
      return RedeemableReset(id: id, expiresAt: expiry, identityFingerprint: identityFingerprint)
    }.sorted { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
  }
  /// Reads banked resets from `rateLimitResetCredits`. Contract from the `RateLimitResetCreditsSummary`
  /// and `RateLimitResetCredit` types generated by `codex app-server generate-ts` (codex-cli 0.172.0,
  /// 2026-11-24): `availableCount`, plus `credits` that is null when only the count is known and may
  /// be capped below the count; each credit has `status` and `expiresAt` (Unix seconds, null when it
  /// does not expire). A live read on 2026-11-24 with that version returned 3 available credits with
  /// expiries. A missing, null, or malformed summary is unknown rather than a quota failure, because
  /// older CLIs do not send it and the weekly quota is still valid without it.
  static func availableResets(_ value: Any?) -> AvailableResets? {
    guard let summary = value as? [String: Any],
      let count = Parsing.count(summary["availableCount"])
    else { return nil }
    guard let credits = summary["credits"] as? [Any] else { return AvailableResets(count: count) }
    var listed = 0
    var earliest: Date?
    for case let credit as [String: Any] in credits where credit["status"] as? String == "available"
    {
      listed += 1
      if let expiry = Parsing.epoch(credit["expiresAt"]) {
        earliest = min(earliest ?? expiry, expiry)
      }
    }
    return AvailableResets(count: count, listedCount: listed, earliestListedExpiry: earliest)
  }
}

enum Parsing {
  static func isBlank(_ value: String) -> Bool {
    value.allSatisfy(\.isWhitespace)
  }
  static func percent(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    let value = number.doubleValue
    return value.isFinite && (0...100).contains(value) ? value : nil
  }
  /// A share from 0 through 1, excluding booleans.
  static func fraction(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    let value = number.doubleValue
    return value.isFinite && (0...1).contains(value) ? value : nil
  }
  /// A non-negative whole number, excluding booleans.
  static func count(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    let value = number.doubleValue
    guard value.isFinite, value >= 0, value.rounded() == value, value <= Double(Int32.max) else {
      return nil
    }
    return Int(value)
  }
  static func epoch(_ value: Any?) -> Date? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
      number.doubleValue.isFinite
    else { return nil }
    return Date(timeIntervalSince1970: number.doubleValue)
  }
  static func isoDate(_ value: Any?) -> Date? {
    guard let string = value as? String else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
  }
}
