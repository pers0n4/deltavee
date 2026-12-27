import DeltaveeCore
import Foundation

// One-shot live check of the collectors without the menubar UI.
// Usage: deltavee-probe <claude|codex> <configDir>
//        deltavee-probe antigravity   (the CLI's one login on this Mac)
//        deltavee-probe icon   (menubar title rendered from the app's persisted accounts.json/snapshots.json)
// Prints only percentages, times, banked reset counts, source, and failure kind. Never prints tokens or
// identity values.
let arguments = CommandLine.arguments
if arguments.count == 2, arguments[1] == "icon" {
  do {
    let document = try AccountStore().load()
    let states = try SnapshotStore().load()
    let parts = IconRenderer.parts(
      accounts: document.accounts, states: states, mode: document.settings.mode, now: Date())
    print(parts.map(\.text).joined(separator: "  "))
    exit(0)
  } catch {
    FileHandle.standardError.write(Data("cannot read app state\n".utf8))
    exit(1)
  }
}
let account: Account
// The probe only reads; it never starts the app's background token refresh.
let collector: any Collector
switch (arguments.dropFirst().first, arguments.count) {
case ("claude", 3):
  account = Account(name: "probe", provider: .anthropic, configDir: arguments[2])
  collector = ClaudeUsageCollector(refresher: nil)
case ("codex", 3):
  account = Account(name: "probe", provider: .openai, configDir: arguments[2])
  collector = CodexAppServerCollector()
case ("antigravity", 2):
  account = Account(
    name: "probe", provider: .google, configDir: Provider.google.defaultConfigDir)
  collector = AntigravityUsageCollector()
default:
  FileHandle.standardError.write(
    Data("usage: deltavee-probe <claude|codex> <configDir> | antigravity | icon\n".utf8))
  exit(2)
}
func describe(_ snapshot: QuotaSnapshot) -> String {
  let formatter = ISO8601DateFormatter()
  let weekly = snapshot.weeklyUsedPercent.map { String(format: "%.1f%%", $0) } ?? "--"
  let reset = snapshot.weeklyResetsAt.map { formatter.string(from: $0) } ?? "-"
  let resets = snapshot.availableResets.map { value in
    let listed = value.listedCount.map(String.init) ?? "-"
    let expiry = value.earliestListedExpiry.map { formatter.string(from: $0) } ?? "-"
    let restoresWeekly = value.weeklyCount.map(String.init) ?? "-"
    return "\(value.count) listed=\(listed) weekly=\(restoresWeekly) earliestListedExpiry=\(expiry)"
  }
  return
    "weekly=\(weekly) resetsAt=\(reset) resets=\(resets ?? "unknown") observedAt=\(formatter.string(from: snapshot.observedAt)) source=\(snapshot.source.rawValue) identity=\(snapshot.identityFingerprint == nil ? "absent" : "present")"
}

switch await collector.fetch(account) {
case .success(let usage):
  print("ok \(describe(usage.snapshot))")
case .failure(let error):
  print("failed kind=\(error.kind) fallback=\(error.fallback.map(describe) ?? "none")")
  exit(1)
}
