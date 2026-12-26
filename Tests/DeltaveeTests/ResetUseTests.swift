import AppKit
import DeltaveeCore
import SwiftUI
import Testing

@testable import Deltavee

/// Reports a Codex account holding `resets` resets; `used` is the weekly usage of the next fetch.
actor ResetCollector: Collector {
  private var used: Double = 91
  private var resets = 3
  private var identity = "fake-account"
  private var failure: FailureKind?
  private(set) var fetches = 0
  func set(used: Double, resets: Int) { (self.used, self.resets) = (used, resets) }
  func set(identity: String) { self.identity = identity }
  func set(failure: FailureKind?) { self.failure = failure }
  func fetch(_ account: Account) async -> Result<CollectedUsage, CollectError> {
    fetches += 1
    if let failure { return .failure(CollectError(failure)) }
    let expiry = Date(timeIntervalSinceNow: 18 * 3600)
    return .success(
      CollectedUsage(
        QuotaSnapshot(
          weeklyUsedPercent: used, weeklyResetsAt: expiry, observedAt: Date(), fetchedAt: Date(),
          source: .codexAppServer, identityFingerprint: identity,
          availableResets: AvailableResets(
            count: resets, listedCount: resets, earliestListedExpiry: resets > 0 ? expiry : nil)),
        redeemableReset: resets > 0
          ? RedeemableReset(
            id: "fake-\(resets)", expiresAt: expiry, identityFingerprint: identity) : nil))
  }
}

/// Holds every redemption until `answer` is called.
actor GatedRedeemer: ResetRedeeming {
  struct Call: Equatable {
    let attempt: ResetAttempt
    let isRetry: Bool
  }
  private(set) var calls: [Call] = []
  private var pending: CheckedContinuation<ResetUseResult, Never>?
  func redeem(_ attempt: ResetAttempt, account: Account, isRetry: Bool) async -> ResetUseResult {
    calls.append(Call(attempt: attempt, isRetry: isRetry))
    return await withCheckedContinuation { pending = $0 }
  }
  func answer(_ result: ResetUseResult) {
    pending?.resume(returning: result)
    pending = nil
  }
}

@MainActor
@Suite struct ResetUseTests {
  private let collector = ResetCollector()
  private let redeemer = GatedRedeemer()
  private let account = Account(name: "", provider: .openai, configDir: "/fake/codex")

  private func withModel(_ body: (AppModel) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let scheduler = Scheduler(codex: collector, claude: collector)
    let redeemer = redeemer
    let model = AppModel(
      accountStore: AccountStore(directory: directory),
      snapshotStore: SnapshotStore(directory: directory), makeScheduler: { _ in scheduler },
      makeResetRedeemer: { _ in redeemer })
    model.save(AccountDocument(accounts: [account]))
    try await until { model.canUseReset(account.id) }
    try await body(model)
    await scheduler.stop()
  }
  private func until(_ condition: () async -> Bool) async throws {
    for _ in 0..<300 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out")
  }
  private func confirming(_ model: AppModel) async throws -> ResetAttempt {
    model.beginResetUse(account.id)
    #expect(model.resetUses[account.id] == .checking)
    try await until { model.resetUses[account.id] != .checking }
    guard case .confirming(let attempt) = model.resetUses[account.id] else {
      throw CollectError(.schema)
    }
    return attempt
  }

  @Test func confirmedUseRunsOnceBlocksRefreshAndThenRereadsUsage() async throws {
    try await withModel { model in
      let attempt = try await confirming(model)
      #expect(await redeemer.calls.isEmpty, "Nothing is sent before the confirmation")
      model.confirmResetUse(account.id)
      model.confirmResetUse(account.id)
      try await until { await !redeemer.calls.isEmpty }
      model.refresh(accountID: account.id)
      #expect(model.refreshingAccountIDs.isEmpty)
      model.dismissTransientResetUses()
      model.dismissResetUse(account.id)
      #expect(model.resetUses[account.id] == .using(attempt))
      // A full refresh replaces the scheduler's fetches but not the request in flight.
      model.refresh()
      try await until { model.refreshingAccountIDs.isEmpty }
      #expect(model.resetUses[account.id] == .using(attempt))

      await collector.set(used: 0, resets: 2)
      await redeemer.answer(.used)
      try await until { model.resetUses[account.id] == nil }
      #expect(model.states[account.id]?.lastSuccess?.weeklyUsedPercent == 0)
      #expect(model.states[account.id]?.lastSuccess?.availableResets?.count == 2)
      #expect(await redeemer.calls == [.init(attempt: attempt, isRetry: false)])
    }
  }

  @Test func unknownOutcomeRetriesTheSameAttemptEvenAfterAFailedRetry() async throws {
    try await withModel { model in
      let attempt = try await confirming(model)
      model.confirmResetUse(account.id)
      for (index, result) in [ResetUseResult.unknown, .notUsed, .accountNotConfirmed].enumerated() {
        try await until { await redeemer.calls.count == index + 1 }
        await redeemer.answer(result)
        try await until { model.resetUses[account.id] == .unknown(attempt) }
        model.dismissTransientResetUses()
        #expect(model.resetUses[account.id] == .unknown(attempt), "Closing the panel keeps it")
        model.retryResetUse(account.id)
      }
      try await until { await redeemer.calls.count == 4 }
      #expect(await redeemer.calls.allSatisfy { $0.attempt == attempt })
      #expect(await redeemer.calls.map(\.isRetry) == [false, true, true, true])
      await redeemer.answer(.used)
      try await until { model.resetUses[account.id] == nil }
    }
  }

  @Test(arguments: [
    ResetUseResult.nothingToReset, .unavailable, .accountNotConfirmed, .notUsed,
  ])
  func unusedResetSaysSoAndCanBeDismissed(result: ResetUseResult) async throws {
    try await withModel { model in
      _ = try await confirming(model)
      model.confirmResetUse(account.id)
      try await until { await !redeemer.calls.isEmpty }
      await redeemer.answer(result)
      try await until { model.resetUses[account.id]?.isUsing == false }
      guard case .notUsed = model.resetUses[account.id] else {
        Issue.record("\(result) must not be reported as used or unknown")
        return
      }
      model.dismissResetUse(account.id)
      #expect(model.resetUses[account.id] == nil)
    }
  }

  @Test func checkStopsBeforeConfirmationWhenTheResetCannotBeUsed() async throws {
    try await withModel { model in
      await collector.set(failure: .timeout)
      model.beginResetUse(account.id)
      try await until { model.resetUses[account.id] == nil }
      #expect(!model.canUseReset(account.id))

      await collector.set(failure: nil)
      model.refresh(accountID: account.id)
      try await until { model.canUseReset(account.id) }
      await collector.set(used: 91, resets: 0)
      model.beginResetUse(account.id)
      try await until { model.resetUses[account.id] == .notUsed("Reset no longer available") }
      model.dismissResetUse(account.id)

      await collector.set(used: 91, resets: 3)
      model.refresh(accountID: account.id)
      try await until { model.canUseReset(account.id) }
      await collector.set(identity: "another-account")
      model.beginResetUse(account.id)
      try await until { model.resetUses[account.id] == nil }
      #expect(model.states[account.id]?.message.contains("Account change") == true)
      #expect(!model.canUseReset(account.id))
      #expect(await redeemer.calls.isEmpty)
    }
  }

  @Test func removedAccountIgnoresALateAnswer() async throws {
    try await withModel { model in
      _ = try await confirming(model)
      model.confirmResetUse(account.id)
      try await until { await !redeemer.calls.isEmpty }
      model.save(AccountDocument())
      await redeemer.answer(.unknown)
      try await Task.sleep(for: .milliseconds(50))
      #expect(model.resetUses.isEmpty)
      #expect(model.redeemableResets.isEmpty)
    }
  }

  @Test func everyStepFitsOneLineAtPanelWidth() {
    _ = NSApplication.shared
    let available = PanelView.width - 2 * AccountMetaLine.rowInset
    let attempt = ResetAttempt(
      reset: RedeemableReset(id: "fake", expiresAt: nil, identityFingerprint: "fake"))
    let actions = ResetUseActions(begin: {}, confirm: {}, retry: {}, dismiss: {})
    for use in [
      ResetUse.checking, .confirming(attempt), .using(attempt), .updating, .unknown(attempt),
      .notUsed("Account not confirmed. Not used."), .notUsed("Codex request failed. Not used."),
    ] {
      let size = NSHostingView(
        rootView: ResetUseLine(use: use, actions: actions).fixedSize()
      ).fittingSize
      #expect(size.width > 0 && size.width <= available, "\(use.message) needs \(size.width)pt")
    }
  }
}
