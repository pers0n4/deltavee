import DeltaveeCore

/// Progress of using one banked reset, shown in place of the account's banked-reset line.
enum ResetUse: Equatable {
  case checking
  case confirming(ResetAttempt)
  case using(ResetAttempt)
  /// The reset was used and the account's usage is being read again.
  case updating
  case unknown(ResetAttempt)
  /// The reset was not used, for the stated reason.
  case notUsed(String)

  var message: String {
    switch self {
    case .checking: "Checking resets…"
    case .confirming: "Use 1 reset? Can't be undone."
    case .using: "Using reset…"
    case .updating: "Reset used. Updating…"
    case .unknown: "Reset may have been used"
    case .notUsed(let reason): reason
    }
  }
  /// Whether closing the panel discards it. A request in flight and an unknown outcome stay.
  var isTransient: Bool {
    switch self {
    case .checking, .confirming, .notUsed: true
    case .using, .updating, .unknown: false
    }
  }
  var isUsing: Bool {
    if case .using = self { return true }
    return false
  }
}
