import DeltaveeCore
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppModel {
  var document = AccountDocument()
  var states: [UUID: AccountState] = [:]
  var pendingIdentities: [UUID: String] = [:]
  /// Emails each account's CLI reported, shown when the account has no label. Kept only in memory:
  /// never written to `accounts.json` or `snapshots.json`, so it is empty again after a relaunch
  /// until the first collection.
  private(set) var detectedEmails: [UUID: String] = [:]
  /// The reset each account can use next, from its last successful read. Kept only in memory.
  var redeemableResets: [UUID: RedeemableReset] = [:]
  private(set) var resetUses: [UUID: ResetUse] = [:]
  var refreshingAccountIDs: Set<UUID> = []
  var notice: String?
  var now = Date()
  var loginEnabled = SMAppService.mainApp.status == .enabled
  /// Registered but waiting for the user's approval in System Settings → Login Items.
  var loginNeedsApproval = SMAppService.mainApp.status == .requiresApproval
  let updates: UpdateModel
  @ObservationIgnored private let accountStore: AccountStore
  @ObservationIgnored private let snapshotStore: SnapshotStore
  @ObservationIgnored private let claudeRateLimitStore: ClaudeRateLimitStore
  /// One release time for every Claude account after any of them got a 429 from the OAuth usage
  /// endpoint (see `ClaudeRateLimitStore`), kept across scheduler restarts and app relaunches.
  private(set) var claudeRateLimitRelease: Date?
  @ObservationIgnored private let makeScheduler: (DeltaveeCore.Settings) -> Scheduler
  @ObservationIgnored private let makeResetRedeemer: (DeltaveeCore.Settings) -> any ResetRedeeming
  @ObservationIgnored private var scheduler: Scheduler?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var configurationTask: Task<Void, Never>?
  @ObservationIgnored private var accountStoreWritable = true
  /// Wait between a system wake and its refresh so the network can reconnect before the first fetch.
  /// Chosen delay, not a measured network-recovery bound.
  static let wakeRefreshDelay: Duration = .seconds(5)
  @ObservationIgnored private let clock: any Clock<Duration>
  @ObservationIgnored private var wakeTask: Task<Void, Never>?

  init(
    accountStore: AccountStore = AccountStore(), snapshotStore: SnapshotStore = SnapshotStore(),
    makeScheduler: @escaping (DeltaveeCore.Settings) -> Scheduler = { settings in
      Scheduler(
        codex: CodexAppServerCollector(executable: {
          Executables.resolveCodex(configured: settings.codexPath)
        }),
        claude: ClaudeUsageCollector(
          source: settings.claudeSource,
          claudePath: { Executables.resolveClaude(configured: settings.claudePath) }),
        antigravity: AntigravityUsageCollector(executable: {
          Executables.resolveAntigravity(configured: settings.antigravityPath)
        }))
    },
    makeResetRedeemer: @escaping (DeltaveeCore.Settings) -> any ResetRedeeming = { settings in
      CodexResetRedeemer(executable: { Executables.resolveCodex(configured: settings.codexPath) })
    },
    clock: any Clock<Duration> = ContinuousClock(), updates: UpdateModel? = nil
  ) {
    self.clock = clock
    self.updates = updates ?? UpdateModel()
    self.accountStore = accountStore
    self.snapshotStore = snapshotStore
    claudeRateLimitStore = ClaudeRateLimitStore(directory: snapshotStore.directory)
    self.makeScheduler = makeScheduler
    self.makeResetRedeemer = makeResetRedeemer
    do { document = try accountStore.load() } catch {
      let file = accountStore.directory.appendingPathComponent("accounts.json")
      if FileManager.default.fileExists(atPath: file.path) {
        let backup = file.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
        do { try FileManager.default.moveItem(at: file, to: backup) } catch {
          accountStoreWritable = false
        }
      }
      notice =
        accountStoreWritable
        ? "Account settings could not be read. The original was backed up; starting with no accounts."
        : "Account settings could not be backed up. Saving is disabled to protect the original."
    }
    do { states = try snapshotStore.load() } catch {
      notice = [notice, "Usage history could not be read and was reset."].compactMap { $0 }.joined(
        separator: "\n")
    }
    // An unreadable file only loses the wait; the next 429 records a fresh release time.
    claudeRateLimitRelease = try? claudeRateLimitStore.load(accounts: document.accounts)
  }
  /// The release time this account's next fetch waits for: the shared Claude wait, for a Claude
  /// account in an OAuth mode while it lasts.
  func rateLimitRelease(for id: UUID, now: Date = Date()) -> Date? {
    guard let release = claudeRateLimitRelease, release > now,
      let account = document.accounts.first(where: { $0.id == id }),
      usesRateLimitedSource(account, settings: document.settings)
    else { return nil }
    return release
  }
  func isRateLimitHeld(_ id: UUID, now: Date = Date()) -> Bool {
    rateLimitRelease(for: id, now: now) != nil
  }
  /// Only the Claude OAuth usage endpoint answers 429; statusline-only reads keep the hold for later.
  private func usesRateLimitedSource(_ account: Account, settings: DeltaveeCore.Settings) -> Bool {
    account.provider == .anthropic && settings.claudeSource != .statuslineOnly
  }
  func tick() {
    now = Date()
  }
  /// After `wakeRefreshDelay`, restarts collection for every account and re-evaluates staleness.
  /// A later wake within the delay replaces the pending one. Fetch failures follow the scheduler's
  /// usual backoff, and rate-limit holds still apply.
  func systemDidWake() {
    wakeTask?.cancel()
    let clock = clock
    wakeTask = Task { [weak self] in
      do { try await Self.sleep(clock, for: Self.wakeRefreshDelay) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.refresh()
      self.tick()
    }
  }
  private static func sleep<C: Clock<Duration>>(_ clock: C, for duration: Duration) async throws {
    try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: nil)
  }
  func refresh() {
    generation = UUID()
    let current = generation
    let accounts = document.accounts
    let settings = document.settings
    let now = Date()
    if let release = claudeRateLimitRelease, release <= now { claudeRateLimitRelease = nil }
    // Held accounts fetch only after their release time, so they are not shown as refreshing.
    refreshingAccountIDs = Set(accounts.map(\.id).filter { !isRateLimitHeld($0, now: now) })
    let previousConfiguration = configurationTask
    previousConfiguration?.cancel()
    let previous = scheduler
    let next = makeScheduler(settings)
    scheduler = next
    configurationTask = Task { [weak self] in
      // One handover at a time: a cancelled earlier handover still stops its scheduler, and a
      // rate limit that scheduler's last fetch reports must reach the holds read below.
      await previousConfiguration?.value
      await previous?.stop()
      guard !Task.isCancelled, let self else { return }
      let holds = Dictionary(
        uniqueKeysWithValues: accounts.filter { usesRateLimitedSource($0, settings: settings) }
          .compactMap { account in claudeRateLimitRelease.map { (account.id, $0) } })
      await next.start(accounts: accounts, interval: settings.validInterval, holds: holds) {
        [weak self] account, result in
        await self?.receive(account: account, result: result, generation: current)
      }
    }
  }
  func refresh(accountID: UUID) {
    guard document.accounts.contains(where: { $0.id == accountID }),
      !refreshingAccountIDs.contains(accountID), !isRateLimitHeld(accountID),
      resetUses[accountID]?.isUsing != true
    else { return }
    restartFetch(accountID: accountID)
  }
  /// Replaces the account's fetch, including one in flight.
  private func restartFetch(accountID: UUID) {
    refreshingAccountIDs.insert(accountID)
    let current = generation
    let configuration = configurationTask
    Task { [weak self] in
      await configuration?.value
      guard let self, current == self.generation else { return }
      await self.scheduler?.refresh(accountID: accountID)
    }
  }
  /// Whether the account's last read succeeded and named a reset of the stored account to use.
  func canUseReset(_ id: UUID, now: Date = Date()) -> Bool {
    guard case .ok = states[id], let reset = redeemableResets[id],
      let account = document.accounts.first(where: { $0.id == id })
    else { return false }
    return account.identityFingerprint == reset.identityFingerprint
      && reset.expiresAt.map { $0 > now } ?? true
  }
  /// Reads the account again, then asks for confirmation. Only one account asks at a time.
  func beginResetUse(_ id: UUID) {
    guard resetUses[id] == nil, canUseReset(id) else { return }
    dismissTransientResetUses()
    resetUses[id] = .checking
    // A fetch already in flight answers the check instead.
    refresh(accountID: id)
  }
  func confirmResetUse(_ id: UUID) {
    guard case .confirming(let attempt) = resetUses[id] else { return }
    redeem(attempt, for: id, isRetry: false)
  }
  func retryResetUse(_ id: UUID) {
    guard case .unknown(let attempt) = resetUses[id] else { return }
    redeem(attempt, for: id, isRetry: true)
  }
  func dismissResetUse(_ id: UUID) {
    guard let use = resetUses[id], !use.isUsing else { return }
    resetUses.removeValue(forKey: id)
  }
  /// Returns whether anything was dismissed.
  @discardableResult
  func dismissTransientResetUses() -> Bool {
    let remaining = resetUses.filter { !$0.value.isTransient }
    guard remaining.count != resetUses.count else { return false }
    resetUses = remaining
    return true
  }
  /// Runs outside the scheduler, whose refreshes cancel the fetch in flight; a cancelled redemption
  /// would leave its outcome unknown.
  private func redeem(_ attempt: ResetAttempt, for id: UUID, isRetry: Bool) {
    guard let account = document.accounts.first(where: { $0.id == id }) else { return }
    resetUses[id] = .using(attempt)
    let redeemer = makeResetRedeemer(document.settings)
    Task { [weak self] in
      let result = await redeemer.redeem(attempt, account: account, isRetry: isRetry)
      self?.finishResetUse(attempt, for: id, result: result, isRetry: isRetry)
    }
  }
  private func finishResetUse(
    _ attempt: ResetAttempt, for id: UUID, result: ResetUseResult, isRetry: Bool
  ) {
    // The account was removed or now points at another directory.
    guard resetUses[id] == .using(attempt) else { return }
    resetUses[id] =
      switch result {
      case .used: .updating
      case .nothingToReset: .notUsed("Nothing to reset. Not used.")
      case .unavailable: .notUsed("Reset no longer available")
      // A retry that never reached the server says nothing about the first request.
      case .accountNotConfirmed where isRetry, .notUsed where isRetry: .unknown(attempt)
      case .accountNotConfirmed: .notUsed("Account not confirmed. Not used.")
      case .notUsed: .notUsed("Codex request failed. Not used.")
      case .unknown: .unknown(attempt)
      }
    // A fetch in flight may have read the usage from before the reset.
    restartFetch(accountID: id)
  }
  private func updateResetUse(
    _ id: UUID, after result: Result<CollectedUsage, CollectError>
  ) {
    if case .success(let value) = result { redeemableResets[id] = value.redeemableReset }
    switch resetUses[id] {
    case .checking:
      // A failure or an account change shows its own message.
      guard case .ok = states[id] else {
        resetUses.removeValue(forKey: id)
        return
      }
      if canUseReset(id), let reset = redeemableResets[id] {
        resetUses[id] = .confirming(ResetAttempt(reset: reset))
      } else {
        resetUses[id] = .notUsed("Reset no longer available")
      }
    case .updating: resetUses.removeValue(forKey: id)
    default: break
    }
  }
  private func clearResetUse(_ id: UUID) {
    redeemableResets.removeValue(forKey: id)
    resetUses.removeValue(forKey: id)
  }
  private func receive(
    account: Account, result: Result<CollectedUsage, CollectError>, generation: UUID
  ) {
    // Any collection's Claude 429 counts, even one a refresh or a mode switch has replaced: the
    // server counted that request.
    let limited = recordClaudeRateLimit(result, from: account)
    guard generation == self.generation,
      let index = document.accounts.firstIndex(where: { $0.id == account.id })
    else {
      if limited {
        persist()
        tick()
      }
      return
    }
    refreshingAccountIDs.remove(account.id)
    let candidate: QuotaSnapshot?
    switch result {
    case .success(let value): candidate = value.snapshot
    case .failure(let error): candidate = error.fallback
    }
    switch result {
    case .success(let value): applyEmail(value.email, to: account.id)
    case .failure(let error): applyEmail(error.email, to: account.id)
    }
    let previous = states[account.id] ?? .neverFetched
    let updated = StateReducer.applying(result, to: previous, account: &document.accounts[index])
    if case .identityChanged = updated {
      // Keep the pending identity across failures that carry no fingerprint so acceptance stays possible.
      if let fingerprint = candidate?.identityFingerprint,
        fingerprint != document.accounts[index].identityFingerprint
      {
        pendingIdentities[account.id] = fingerprint
      }
    } else {
      pendingIdentities.removeValue(forKey: account.id)
    }
    states[account.id] = updated
    updateResetUse(account.id, after: result)
    persist()
    tick()
  }
  /// Records a Claude OAuth 429 as the wait for every Claude account. Only the OAuth path reports
  /// `.rateLimited`, so the result's source decides, not the mode now selected: after a switch to
  /// Statusline Only the wait is kept for a later return to OAuth.
  private func recordClaudeRateLimit(
    _ result: Result<CollectedUsage, CollectError>, from account: Account
  ) -> Bool {
    guard account.provider == .anthropic, case .failure(let error) = result,
      error.kind == .rateLimited, let release = error.retryAt
    else { return false }
    claudeRateLimitRelease = max(claudeRateLimitRelease ?? .distantPast, release)
    // Held accounts wait in the scheduler, so no result would end their busy state. Statusline
    // Only accounts are not held and end it with their own read.
    refreshingAccountIDs = refreshingAccountIDs.filter { !isRateLimitHeld($0) }
    return true
  }
  func save(_ newDocument: AccountDocument) {
    var updated = newDocument
    updated.settings.intervalSeconds = updated.settings.validInterval
    for account in updated.accounts {
      if let previous = document.accounts.first(where: { $0.id == account.id }),
        let index = updated.accounts.firstIndex(where: { $0.id == account.id })
      {
        if previous.provider != account.provider
          || previous.expandedDirectory != account.expandedDirectory
        {
          states.removeValue(forKey: account.id)
          pendingIdentities.removeValue(forKey: account.id)
          detectedEmails.removeValue(forKey: account.id)
          clearResetUse(account.id)
          // The Claude wait is shared, so a new directory does not lift it.
          updated.accounts[index].identityFingerprint = nil
        } else {
          updated.accounts[index].identityFingerprint = previous.identityFingerprint
        }
      }
    }
    let ids = Set(updated.accounts.map(\.id))
    states = states.filter { ids.contains($0.key) }
    pendingIdentities = pendingIdentities.filter { ids.contains($0.key) }
    detectedEmails = detectedEmails.filter { ids.contains($0.key) }
    redeemableResets = redeemableResets.filter { ids.contains($0.key) }
    resetUses = resetUses.filter { ids.contains($0.key) }
    // Settings apply live; display-only edits must not restart collection on every change.
    let restartCollection = CollectionInputs(updated) != CollectionInputs(document)
    document = updated
    persist()
    if restartCollection { refresh() }
    tick()
  }
  /// Values the scheduler and collectors read; account order, labels, and display settings are excluded.
  private struct CollectionInputs: Equatable {
    struct Source: Equatable {
      let id: UUID
      let provider: Provider
      let directory: String
    }
    let sources: [Source]
    let claudeSource: ClaudeSource
    let claudePath: String
    let codexPath: String
    let antigravityPath: String
    let interval: Double
    init(_ document: AccountDocument) {
      sources = document.accounts
        .map { Source(id: $0.id, provider: $0.provider, directory: $0.expandedDirectory) }
        .sorted { $0.id.uuidString < $1.id.uuidString }
      claudeSource = document.settings.claudeSource
      claudePath = document.settings.claudePath
      codexPath = document.settings.codexPath
      antigravityPath = document.settings.antigravityPath
      interval = document.settings.validInterval
    }
  }
  private func applyEmail(_ email: EmailObservation, to id: UUID) {
    switch email {
    case .address(let value): detectedEmails[id] = value
    case .absent: detectedEmails.removeValue(forKey: id)
    case .unknown: break
    }
  }
  func acceptIdentity(_ id: UUID) {
    guard let fingerprint = pendingIdentities[id],
      let index = document.accounts.firstIndex(where: { $0.id == id })
    else { return }
    states[id] = StateReducer.acceptIdentity(fingerprint, account: &document.accounts[index])
    pendingIdentities.removeValue(forKey: id)
    clearResetUse(id)
    persist()
    refresh()
    tick()
  }
  private func persist() {
    do {
      if accountStoreWritable { try accountStore.save(document) }
      try snapshotStore.save(states)
      try claudeRateLimitStore.save(claudeRateLimitRelease)
    } catch { notice = "Could not save. Check permissions for the Application Support folder." }
  }
  func setLogin(_ enabled: Bool) {
    guard Bundle.main.bundleURL.pathExtension == "app" else {
      notice = "Launch at login is available from the signed app bundle."
      return
    }
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      refreshLoginStatus()
      if enabled && !loginEnabled && !loginNeedsApproval {
        notice = "Allow this app in System Settings → Login Items."
      }
    } catch { notice = "Could not update launch at login. Check System Settings → Login Items." }
  }
  /// Re-reads the login item status; approval can change in System Settings while the app runs.
  func refreshLoginStatus() {
    let status = SMAppService.mainApp.status
    loginEnabled = status == .enabled
    loginNeedsApproval = status == .requiresApproval
  }
}
