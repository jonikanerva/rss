import Foundation

// MARK: - Window route

/// The Mac window that an account phase belongs to.
nonisolated enum SetupWindowRoute: Equatable, Sendable {
  /// The Set Up Feeder window.
  case setup
  /// The main window.
  case reading

  /// `.checking` belongs to the main window: a Retry from `.unreadable` reads
  /// again under a live main window, and a Keychain dialog can hold the read
  /// with no time limit, so the stored articles stay readable.
  init(phase: FeedbinAccountPhase) {
    switch phase {
    case .noAccount, .awaitingStart: self = .setup
    case .checking, .signedIn, .unreadable, .unused: self = .reading
    }
  }
}

// MARK: - Steps

/// A step of the setup flow, in order.
nonisolated enum SetupStep: Int, CaseIterable, Comparable, Hashable, Sendable {
  case account
  case classification
  case categories
  case sync
  case ready

  static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

  var next: Self? { Self(rawValue: rawValue + 1) }
  var previous: Self? { Self(rawValue: rawValue - 1) }
}

/// The phase of the setup flow. The sign-in phases belong to the account step.
nonisolated enum SetupPhase: Equatable, Sendable {
  case step(SetupStep)
  case signingIn
  case signInFailed(String)

  var step: SetupStep {
    if case .step(let step) = self { return step }
    return .account
  }
}

// MARK: - Summary

/// The stored values that the Ready step shows.
nonisolated struct SetupSummary: Equatable, Sendable {
  let account: String
  let provider: String
  let categoryCount: Int
  let syncInterval: String
  let keepPeriod: String

  /// `categoryCount` counts the user's categories, not the fallback.
  init(username: String, categoryCount: Int, defaults: UserDefaults = AppDefaults.current) {
    account = username
    let kind = ClassificationProviderKind.current(in: defaults)
    switch kind {
    case .appleFM: provider = kind.displayName
    case .vercel: provider = "\(kind.displayName), \(VercelDecisionModel.current(in: defaults).displayName)"
    }
    self.categoryCount = categoryCount
    syncInterval = SyncSchedule.intervalName(SyncSchedule.interval(in: defaults))
    keepPeriod = SyncSchedule.keepDaysName(storedArticleKeepDays(in: defaults))
  }
}

// MARK: - Flow

/// Owns the step of the Set Up Feeder window. The step is view state: only
/// the setup marker and the values that each pane saves persist. No step
/// starts a sync or a classification task; only `start()` completes the setup.
@MainActor
@Observable
final class SetupFlow {
  private(set) var phase: SetupPhase
  private let syncEngine: SyncEngine

  /// A stored account whose setup is not complete resumes at the
  /// classification step.
  init(syncEngine: SyncEngine, phase: SetupPhase? = nil) {
    self.syncEngine = syncEngine
    self.phase = phase ?? .step(Self.firstStep(for: syncEngine.account))
  }

  static func firstStep(for account: FeedbinAccountPhase) -> SetupStep {
    if case .awaitingStart = account { return .classification }
    return .account
  }

  var step: SetupStep { phase.step }

  /// The steps above the account step in the navigation stack.
  var path: [SetupStep] { SetupStep.allCases.filter { $0 > .account && $0 <= step } }

  /// The account step asks for credentials only when no account is stored.
  var needsSignIn: Bool { syncEngine.account == .noAccount }

  var canGoBack: Bool { phase != .signingIn && step > .account }

  /// The account step continues without a sign-in only with a stored account.
  /// Every other step has working defaults, so it always continues.
  var canContinue: Bool {
    switch phase {
    case .signingIn, .signInFailed: false
    case .step(.account): isAwaitingStart
    case .step(.ready): false
    case .step: true
    }
  }

  /// False while a save from the Settings window runs, because
  /// `SyncEngine.completeSetup()` then does nothing.
  var canStart: Bool { step == .ready && isAwaitingStart && !syncEngine.isSavingAccount }

  private var isAwaitingStart: Bool {
    if case .awaitingStart = syncEngine.account { return true }
    return false
  }

  func goBack() {
    guard canGoBack, let previous = step.previous else { return }
    phase = .step(previous)
  }

  func continueToNextStep() {
    guard canContinue, let next = step.next else { return }
    phase = .step(next)
  }

  /// Takes only a pop of the navigation stack, so the system back gesture and
  /// the Back button agree.
  func showPath(_ newPath: [SetupStep]) {
    let target = newPath.last ?? .account
    guard target < step, phase != .signingIn else { return }
    phase = .step(target)
  }

  /// Verifies and stores the account. A pending setup continues to the
  /// classification step. A completed setup signs in at once, and the window
  /// route moves to the main window.
  func signIn(username: String, password: String) async {
    guard step == .account, needsSignIn, phase != .signingIn else { return }
    phase = .signingIn
    let failure = await feedbinSignInFailureMessage {
      try await syncEngine.saveAccount(username: username, password: password)
    }
    if let failure {
      phase = .signInFailed(failure)
      return
    }
    phase = .step(isAwaitingStart ? .classification : .account)
  }

  /// Completes the setup. The sign-in observers of the main window then start
  /// the sync and the classification once.
  func start() {
    guard canStart else { return }
    syncEngine.completeSetup()
  }

  /// A failed Keychain add removes the stored account, so the flow returns to
  /// the account step. An account that the Settings window stores after a
  /// failed sign-in clears the failure, so Continue works.
  func accountChanged() {
    if needsSignIn {
      guard step != .account else { return }
      phase = .step(.account)
    } else if case .signInFailed = phase {
      phase = .step(.account)
    }
  }
}
