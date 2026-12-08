import Foundation
import Testing

@testable import Feeder

/// Pins `SplitViewAutosaveReset`: only keys with the `NSSplitView Subview
/// Frames` prefix are removed; window-frame keys and Feeder's own width
/// keys stay; the count is exact. The unit-test host removes no key. Every
/// call passes an isolated suite and an explicit environment, so no test, and
/// no mutant of one, touches `UserDefaults.standard`.
@Suite("Split view autosave reset")
struct SplitViewAutosaveResetTests {
  private let isolatedDefaults: IsolatedDefaults

  init() throws {
    isolatedDefaults = try IsolatedDefaults("SplitViewAutosaveReset")
  }

  @Test("removes only the prefixed key and reports 1")
  func removesOnlyPrefixedKey() throws {
    let defaults = isolatedDefaults.defaults
    let frameKey = "NSSplitView Subview Frames SomeRootType-1-AppWindow-1, SidebarNavigationSplitView"
    defaults.set(["0.000000, 0.000000, 238.000000, 800.000000, NO, NO"], forKey: frameKey)
    defaults.set("100 100 1400 800 0 0 1728 1079", forKey: "NSWindow Frame Feeder")
    defaults.set(586.0, forKey: ColumnWidthSetting.Column.content.userDefaultsKey)

    #expect(SplitViewAutosaveReset.removeStaleFrames(in: defaults, environment: [:]) == 1)
    #expect(defaults.object(forKey: frameKey) == nil)
    #expect(defaults.string(forKey: "NSWindow Frame Feeder") == "100 100 1400 800 0 0 1728 1079")
    #expect(defaults.double(forKey: ColumnWidthSetting.Column.content.userDefaultsKey) == 586)
  }

  @Test("an empty suite reports 0")
  func emptySuiteReportsZero() throws {
    let defaults = isolatedDefaults.defaults
    #expect(SplitViewAutosaveReset.removeStaleFrames(in: defaults, environment: [:]) == 0)
  }

  @Test("every prefixed key goes, whatever its suffix")
  func removesEveryPrefixedKey() throws {
    let defaults = isolatedDefaults.defaults
    defaults.set(["a"], forKey: "NSSplitView Subview Frames A")
    defaults.set(["b"], forKey: "NSSplitView Subview Frames B-2-AppWindow-2, SidebarNavigationSplitView")
    defaults.set(["c"], forKey: "Other NSSplitView Subview Frames")
    #expect(SplitViewAutosaveReset.removeStaleFrames(in: defaults, environment: [:]) == 2)
    #expect(defaults.object(forKey: "NSSplitView Subview Frames A") == nil)
    #expect(defaults.object(forKey: "NSSplitView Subview Frames B-2-AppWindow-2, SidebarNavigationSplitView") == nil)
    #expect(defaults.object(forKey: "Other NSSplitView Subview Frames") != nil, "prefix match only")
    #expect(SplitViewAutosaveReset.removeStaleFrames(in: defaults, environment: [:]) == 0, "second call finds nothing")
  }

  @Test(
    "the unit-test host removes no key and reports 0, with or without FEEDER_HEADLESS",
    arguments: [
      ["XCTestBundlePath": "/x/FeederTests.xctest"],
      ["FEEDER_HEADLESS": "1", "XCTestBundlePath": "/x/FeederTests.xctest"],
    ])
  func unitTestHostKeepsKeys(environment: [String: String]) throws {
    let defaults = isolatedDefaults.defaults
    let frameKey = "NSSplitView Subview Frames A"
    defaults.set(["a"], forKey: frameKey)
    #expect(SplitViewAutosaveReset.removeStaleFrames(in: defaults, environment: environment) == 0)
    #expect(defaults.object(forKey: frameKey) != nil)
  }

  /// The first argument is the environment that `makeHeadlessApp()` in
  /// `FeederUITests` gives the app; the second is a normal launch.
  @Test(
    "the UI-check launch and a normal launch remove the key",
    arguments: [["FEEDER_HEADLESS": "1"], [:]])
  func otherLaunchesRemoveKeys(environment: [String: String]) throws {
    let defaults = isolatedDefaults.defaults
    defaults.set(["a"], forKey: "NSSplitView Subview Frames A")
    #expect(SplitViewAutosaveReset.removeStaleFrames(in: defaults, environment: environment) == 1)
  }

  /// Runs in every hosted unit-test launch, also a plain Xcode test run of the
  /// `Feeder` scheme. Fails when Xcode stops setting the key that marks the
  /// unit-test host, before the reset can remove keys from the installed app's
  /// domain again.
  @Test("this test host counts as the unit-test host")
  func liveHostIsUnitTestHost() {
    #expect(SplitViewAutosaveReset.isUnitTestHost(ProcessInfo.processInfo.environment))
  }
}
