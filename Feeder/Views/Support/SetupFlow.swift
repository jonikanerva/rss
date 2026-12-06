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

  var title: String {
    switch self {
    case .account: "Welcome to Feeder"
    case .classification: "Classification"
    case .categories: "Categories"
    case .sync: "Sync"
    case .ready: "Ready"
    }
  }

  var message: String? {
    switch self {
    case .account: "Connect your Feedbin account."
    case .classification:
      "Feeder puts every article in exactly one of your categories. Choose what does the sorting."
    case .categories: "Each article gets one category. Articles that fit none go to Uncategorized."
    case .sync, .ready: nil
    }
  }
}

/// The copy that both apps show during the setup.
nonisolated enum SetupCopy {
  static let continueTitle = "Continue"
  static let startTitle = "Start Reading"

  #if os(macOS)
    static let appleIntelligenceUnavailable =
      "Apple Intelligence is not available. Turn it on in System Settings, or choose another provider. You can continue now."
  #else
    static let appleIntelligenceUnavailable =
      "Apple Intelligence is not available. Turn it on in Settings, or choose another provider. You can continue now."
  #endif

  static let readyFooter =
    "Feeder will now download your articles and sort them into your categories. The newest article is always first."
}

// MARK: - Settings variant

/// The context of a settings pane. The setup variant hides every control that
/// starts or reports work: no work starts before the setup is complete.
nonisolated enum SettingsPaneVariant: Sendable {
  case settings
  case setup

  /// A stored account that waits for the start, and an install with no account
  /// whose setup is not complete, use the setup variant. A completed setup with
  /// no account uses the settings variant.
  init(phase: FeedbinAccountPhase, isSetupComplete: Bool) {
    switch phase {
    case .awaitingStart: self = .setup
    case .noAccount: self = isSetupComplete ? .settings : .setup
    case .checking, .signedIn, .unreadable, .unused: self = .settings
    }
  }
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

  /// The label and the value of each row, in display order.
  var rows: [(label: String, value: String)] {
    [
      ("Feedbin account", account),
      ("Sorting", provider),
      ("Categories", "\(categoryCount)"),
      ("Sync every", syncInterval),
      ("Keep articles", keepPeriod),
    ]
  }
}

// MARK: - Flow

/// Owns the step of the setup flow on both apps. The step is view state: only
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

  /// False while an account save runs, because `SyncEngine.completeSetup()`
  /// then does nothing.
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
  /// classification step. A completed setup signs in at once, and the app
  /// shows the articles.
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

  /// Completes the setup. The sign-in observers of each app then start the
  /// sync and the classification once.
  func start() {
    guard canStart else { return }
    syncEngine.completeSetup()
  }

  /// A failed Keychain add removes the stored account, so the flow returns to
  /// the account step. An account that another editor stores after a failed
  /// sign-in clears the failure, so Continue works.
  func accountChanged() {
    if needsSignIn {
      guard step != .account else { return }
      phase = .step(.account)
    } else if case .signInFailed = phase {
      phase = .step(.account)
    }
  }
}
