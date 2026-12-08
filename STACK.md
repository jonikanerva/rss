# STACK.md — Feeder (Swift 6 / SwiftUI / macOS)

> Strict Swift 6 + SwiftUI macOS app. SwiftData persistence behind a background actor, Feedbin sync, on-device or user-chosen cloud classification. Apple frameworks only.

---

## 0. Project shape

- **Change risk:** `DOCTRINE.md` (introduction) decides the risk class of each changed surface. High-class surfaces of this project: the stored data, schema, and migrations (`Feeder/Models/`, `Feeder/Data/`, with `DataWriter`, `DataReader`, `FeederMigrationPlan`, and `StoreRecovery`; the container setup in `Feeder/Data/AppLaunch.swift`, `Feeder/FeederApp.swift`, `FeederiOS/FeederiOSApp.swift`, `FeederiOS/StoreLaunch.swift`, and `Feeder/HeadlessMode.swift`); secrets and the Feedbin account (`Feeder/KeychainHelper.swift`, the key stores, `Feeder/Feeder.entitlements`); private data that leaves the Mac and paid model calls (`Feeder/FeedbinAPI/`, the cloud providers in `Feeder/Classification/`, `Feeder/PrivacyInfo.xcprivacy`, the logging rules of § 8); the background execution of the iPhone (`FeederiOS/BackgroundRefresh.swift`, `FeederiOS/Info.plist`); the release path (`make install` with `Tools/QuietRun/`, the signing, build settings, and target membership of the `Feeder` and `FeederiOS` targets in `Feeder.xcodeproj`); and the gates (`Makefile`, `Tools/BuildQueue/`, `Tools/UITestRunner/`, `Tools/SimulatorDevice/`, `ci_scripts/`, the schemes `FeederCloudTests`, `FeederiOSCloudTests`, and `FeederCloudUITests`, the Xcode Cloud workflows (§ 3 → Xcode Cloud), `.swift-format`, `.claude/settings.json`, `DOCTRINE.md`, `CLAUDE.md`, `AGENTS.md`, § 0, § 3, § 14, and § 16). Every other surface has the light class, for example a view in `Feeder/Views/` that touches no high-class concern, a pure helper in `Feeder/Helpers/`, a preview, a test, or a document. A class does not waive a required check.
- **Shape:** two SwiftUI apps in one native Xcode project, `Feeder.xcodeproj`, with the JSON project configuration file `project.xcproj`. The `Feeder` target is the macOS app, with the `FeederTests` and `FeederUITests` bundles. Until the setup is complete, the Mac app shows the Set Up Feeder window instead of the main window (§ 8 → Feedbin account). The main window also shows while the launch reads the account (the `.checking` phase). Its Settings window has the panes Account, Appearance, Classification, Categories, and Sync. The `FeederiOS` target is the iPhone app, with the `FeederiOSTests` bundle. Until the setup is complete, the iPhone app shows the setup steps instead of the articles (§ 8 → Feedbin account). The iPhone app opens its own store, signs in to Feedbin on the iPhone, syncs and classifies in the foreground, refreshes the read state in the background (§ 9), and shows the articles in a `NavigationStack`: the sidebar scopes, the article list of a scope, and one article in the web reader or the native reader. Its Settings sheet holds the Feedbin account, the classification settings, the management of the folders and categories, and the sync schedule; the iPhone has no text-size setting, because it follows Dynamic Type. `AppLaunch` holds the launch steps that both apps share: the launch gates, the store open, Start Over, and the bootstrap.
- **Critical execution path:** the main actor / UI thread (one display frame).
- **Applicable states:** every user-visible surface handles awaiting-first-data (loading), success, empty, degraded, offline, error, and permission-blocked (when applicable), plus product-specific states from `VISION.md`.

### Repository layout & layer convention

Feeder maps the doctrine's interface / domain / infrastructure layers onto a two-layer runtime shape:

- **Interface** (MainActor, read-only) — SwiftUI views in `Feeder/Views/` read via `@Query` with SQLite-level predicates (never filter results in Swift). `SyncEngine` and `ClassificationEngine` are `@Observable` for progress and account display only: zero `ModelContext`, all writes delegated to `DataWriter`. Each main window has one `TimelineState` (`Feeder/Views/Support/`). It owns the refresh scheduling of the article list and the sidebar, and the read intents of the window. It bumps a refresh version only after a committed write that it started, or after a commit signal of an engine. `FeederApp` passes the writer and the reader to the window as `StoreActors`.
- **Domain** (pure, `nonisolated`) — stateless helpers in `Feeder/Helpers/` (`stripHTMLToPlainText`, `formatEntryDate`, `EntryFormatting`, `HTMLToBlocks`) and `detectLanguage` in `Feeder/Classification/ClassificationEngine.swift`. Zero side effects; same input, same output; reusable from migration closures and tests.
- **Infrastructure** (background actors) — `DataWriter` (`@ModelActor`; owns a read-write `ModelContext`; ALL persistence writes; pre-computes display fields at write time), `DataReader` (`@ModelActor`; a SECOND **read-only** `ModelContext` on the SAME app container; `autosaveEnabled = false`, zero writes; owns the article-list + sidebar-count reads so they run on their own actor and are never queued behind the writer's backlog — §5, §14), and `FeedbinClient` (`actor`; all HTTP requests). Never on MainActor.

**Actor boundaries:**

- DTOs crossing actors are `nonisolated struct` + `Sendable`.
- `@Model` objects never cross actor boundaries — pass `PersistentIdentifier` or DTOs.
- `DataWriter` init happens on a background thread.

**Why this matters:**

| Rule                                       | Reason                                                       |
| ------------------------------------------ | ------------------------------------------------------------ |
| No `ModelContext` on MainActor for writes  | `save()` triggers `@Query` re-evaluation and list re-render  |
| No computed filters on `@Query` results    | O(n) filter on every update defeats lazy rendering           |
| No expensive computation during rendering  | Calendar, regex, loops block MainActor = visible lag         |
| A `@ModelActor` is NOT automatically off-main | `DefaultSerialModelExecutor` only *serialises* context access; `await`ed from a MainActor caller the fetch runs on **main**. Bind a dedicated background executor (§5, §14) + assert `dispatchPrecondition(.notOnQueue(.main))` |

### Target membership

The two apps share the platform-neutral code in place. Both apps compile under the module name `Feeder`, so each test bundle uses `@testable import Feeder`.

- `Feeder/` is a group. Each subfolder is a synchronized folder with its own target membership. `Models/`, `Data/`, `FeedbinAPI/`, `Classification/`, `Helpers/`, `Bootstrap/`, and `Resources/` belong to both apps. `Previews/` belongs to both apps. `Views/` belongs to the Mac app; the folder names the files that the iPhone app also compiles.
- Each loose file at the top level of `Feeder/` is a file reference with a build-phase membership, for example `FeederiOS/compile-sources`. `FeederApp.swift` and `Feeder.entitlements` serve the Mac app only. Both apps package `PrivacyInfo.xcprivacy`, `AppIcon.icon`, and `Assets.xcassets`.
- `FeederiOS/` holds the files of the iPhone app only. `FeederiOSTests/` holds the tests of those files. The folder excludes `Info.plist`: the target reads it through `INFOPLIST_FILE` and merges it with the generated keys, because no `INFOPLIST_KEY_` build setting holds the arrays `UIBackgroundModes` and `BGTaskSchedulerPermittedIdentifiers`.
- `FeederTests/` belongs to both test bundles. The folder names the Mac-only test files as exclusions of `FeederiOSTests`.
- Git holds five shared schemes in `Feeder.xcodeproj/xcshareddata/xcschemes/`. Each `make` target that builds or tests uses one of two: `Feeder` builds the Mac app and holds `FeederTests` and `FeederUITests`; `FeederiOS` builds the iPhone app and holds `FeederiOSTests`. A new target needs a scheme edit: no `make` target depends on a scheme that Xcode creates automatically. Only Xcode Cloud uses the other three: `FeederCloudTests`, `FeederiOSCloudTests`, and `FeederCloudUITests` (§ 3 → Xcode Cloud). A new test bundle also goes into each cloud scheme that must run it.
- An exception list of a synchronized folder takes file paths only, not a subfolder. A new subfolder or a new loose file at the top level of `Feeder/` needs a project edit. A file in a shared folder must compile for both platforms: an AppKit import fails the iPhone build.

---

## 1. Language & Runtime

- **Primary language:** Swift 6.4
- **Strictness mode:** `SWIFT_VERSION = 6.0`, `SWIFT_STRICT_CONCURRENCY = complete`, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, `SWIFT_APPROACHABLE_CONCURRENCY = YES`. No new warnings; no `@preconcurrency` ratchet-loosening.
- **Target runtime:** macOS 27.2+ (`Feeder`); iOS 27.2+ on iPhone (`FeederiOS`)
- **Minimum runtime version:** macOS 27.2 and iOS 27.2 (no back-deployment, no `#available` for older OSes). Do not use 27.1 on either platform: the Xcode 27.2 SDKs accept 27.1 as a deployment target by mistake. The Mac target builds for Apple silicon only, because `ARCHS_STANDARD` excludes x86_64 for a macOS 27 target. The `make` commands build the iOS Simulator app for arm64 only, for the same Macs.
- **iPhone target:** `TARGETED_DEVICE_FAMILY` 1, the iPhone only. Mac Catalyst, Designed for iPhone on the Mac, and visionOS are off. Bundle identifier `com.calmdonut.feeder.ios`, display name Feeder. Automatic signing with the team of the Mac target; a simulator build needs no provisioning profile.
- **Package manager:** Swift Package Manager (`Package.resolved`)
- **Lockfile:** `Feeder.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`
- **Dev-environment provisioning:** Xcode 27.2+ with the iOS 27.2 Simulator runtime; everything else is driven through `make` (§3). No additional toolchain files.

---

## 2. Frameworks

| Concern             | Framework / library                                                            | Notes                                                                                          |
| ------------------- | ------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------- |
| UI / view layer     | SwiftUI                                                                        | AppKit only as a wrapped adapter                                                               |
| Design language     | macOS system components, system colors / fonts / materials                     | No custom chrome; see §11                                                                      |
| State / observation | Observation (`@Observable`, `@State`, `@Bindable`, `@Environment`)             | No `ObservableObject` / `@StateObject` / `@ObservedObject` / `@EnvironmentObject` for new code |
| Concurrency         | async / await, `AsyncSequence`, actors, structured concurrency                 | Full prohibition list in §7                                                                    |
| Navigation          | `NavigationSplitView`, `NavigationStack`                                       | No `NavigationView`                                                                            |
| Networking          | `URLSession` async / await                                                     |                                                                                                |
| Persistence         | SwiftData (`@Model`, `ModelContainer`, `@Query`) via `DataWriter` (`@ModelActor`) | See §5                                                                                      |
| Feedbin sync        | Custom `FeedbinClient` (`actor`)                                               | The only ingest source (`VISION.md → Non-Goals`)                                               |
| HTML parsing        | macOS: `XMLDocument` with its tidy option. Other platforms: the libxml2 HTML parser of the SDK | libxml2 is an SDK system library, not a third-party package (§ 6); the iOS SDK has no `XMLDocument` |
| Classification      | Apple Foundation Models (on-device); Vercel AI Gateway decision models: JEV, Decision-1.1, or GPT-6 Luna Decisions (user-supplied key) | Both first-class; the user chooses (`VISION.md → Core Principles`)                             |
| Localization        | None — English-only UI in MVP                                                  |                                                                                                |
| Logging             | `os.Logger` per subsystem / category; `OSSignposter` for hot paths             | No `print()` in shipped code                                                                   |
| Telemetry           | None                                                                           | No third-party analytics, no crash reporter                                                    |
| Testing             | Swift Testing (`@Test`, `@Suite`, `#expect`); XCTest / XCUITest for end-to-end UI |                                                                                             |
| Formatting          | `swift-format` with repo `.swift-format`                                       | No SwiftLint                                                                                   |
| Build               | Xcode 27.2+, Swift 6 language mode, complete strict concurrency                |                                                                                                |

---

### Cloud classification

Categorization runs without interruption when Feeder can heal a failure by itself. One article that keeps failing does not stop categorization of the other articles. The user sees a status banner only when categorization stops after the request retries, when a short retry cannot heal the failure, or when the user must act. Examples of a failure that a short retry cannot heal: an offline Mac, an invalid response, or a long `Retry-After` wait. Examples of a failure where the user must act: a problem with the key, the model, the categories, or the budget. The rules below serve this outcome. The code and the tests set the retry counts and the delay values.

- Classification starts only after the setup is complete (§ 8 → Feedbin account). `ClassificationEngine` keeps one set of holds: the setup hold, the account-switch pause, and the background hold of the iPhone (§ 9). While any hold is set, no entry point starts a task. A launch with the Feedbin account starts with the setup hold. The headless test host and previews start without it. `AppLaunch.bootstrap` connects the hold to `SyncEngine` before it attaches the writer. When the marker is already `complete`, the bootstrap releases the hold at once. Otherwise the hold ends when the setup marker becomes `complete`, before the account phase changes.
- Only the article title, the article content, and the category definitions go to the provider that the user selected. The request also carries the API key of that service. Feeder has two providers: Apple Foundation Models and Vercel AI Gateway. Vercel AI Gateway uses the decision model that the user selects at `POST /v1/evaluate`: `typesafe-ai/jev` (the default), `microsoft/decision-1.1`, or `openai/gpt-6-luna-decisions`. The article data then goes through Vercel to Typesafe, to Microsoft, or to OpenAI. One Choice question contains the category descriptions and keywords. The state contains only the article title and content. The request excludes the article URL. Feeder uses the unversioned gateway model ID when the model provider offers one, so the gateway serves the newest version of that model. Typesafe offers `typesafe-ai/jev`. Microsoft and OpenAI offer no unversioned ID, so a newer Microsoft or OpenAI decision model needs a code change. A stored provider value with no provider, such as the value `openai`, resolves to Apple Foundation Models. The stored model ID `microsoft/microsoft-decision-1` resolves to `microsoft/decision-1.1`, so the article data goes to the same model provider. Any other unknown stored model ID resolves to `typesafe-ai/jev`. Feeder never reads or deletes the API key item that the OpenAI provider used. Feeder stores API keys only in the Keychain. Classification settings access the Keychain through a background actor. The key sheet owns its save task and reports completed writes to the engine. Each device keeps its own provider, decision model, and API key: the iPhone does not copy the choice of the Mac, and Apple Foundation Models is the default on both. On the iPhone, the drain runs only while the app is in the foreground (§ 9).
- A Vercel decision model returns a validated category choice directly. Only generative Apple Foundation Models results use the confidence and keyword gates. The request contains at most 255 distinct categories, including one `uncategorized` fallback. The limit of 255 options is the documented Typesafe Choice limit for JEV. Decision-1.1 and GPT-6 Luna Decisions document no option limit through the gateway, so Feeder applies the same limit to them.
- The final JSON body of a Vercel request is at most 24,000 UTF-8 bytes for every decision model. Keep all category metadata. Bound the title to 512 characters and truncate article text at character boundaries. This is a conservative byte policy, not token counting or a guarantee of the model context size. A blank or duplicate category label, or more than 255 categories, has the `.invalidCategories` abort reason. Category definitions that do not fit the byte limit have the `.inputTooLarge` abort reason. Both reasons have the blocked disposition: the drain waits for explicit Retry, a settings change, a category change, or the hourly recheck. A committed category create, category edit, or category removal restarts the drain at once.
- Validate the key and taxonomy locally before any reclassification reset. A classification failure never makes Feeder select another provider. A missing API key, an empty API key, or a failed Keychain read for the selected cloud provider never makes Feeder select another provider. Provider, model, and key changes cancel the owned task, wait for termination, and restart with current settings.
- `KeychainHelper.read(key:)` holds the one Keychain status rule. The status `errSecItemNotFound` means that no key is saved. Every other failed status, and stored data that is not valid UTF-8, is a failed read. The banner and the Settings screen never show a failed read as a missing key. A missing key has the `.needsKey` abort reason, and a failed read has the `.keyUnreadable` abort reason. Both reasons have the blocked disposition: the drain waits for explicit Retry, a settings change, or the hourly recheck. An in-app key save, a key removal, a provider change, or a model change restarts the drain at once, except while a Keychain access dialog waits for an answer. While that dialog waits, the drain and the in-app fixes wait too. This wait is not bounded and not cancellable. This is a known gap, not an accepted divergence. Issue #318 tracks the cause. § 16 → Signing states when the dialog shows. The Settings screen shows whether a key is saved with a query that returns attributes only. That query never reads the secret, so it never shows the Keychain access dialog. A key save deletes the old item first and then adds the new item, so the new item gets a new access list. Each failed read writes one log line with the account name and the status as public values, and with no key material.
- A reclassification reset marks each article as pending a new result. The reset keeps the category assignment of the article. The article stays in its category timeline and in the unread counts until a new result commits. A provider failure or a cancellation therefore never removes an article from its category timeline. The article list and the unread counts select articles by the stored assignment, not by the pending state. A new article has no assignment, so no folder or category timeline shows it before its first result commits. The All Articles timeline at the top of the sidebar shows every article in canonical order, also an article with no assignment. Its unread badge counts every unread article. A classification failure therefore never hides a new article.
- Every cloud request uses an ephemeral session with no cache and no cookies. The resource timeout is 60 seconds. The Vercel request timeout is 30 seconds. One session serves all classification requests in a drain, so the requests can share an open connection. The session ends when the drain ends. Feeder sends no model-list request. `URLSession` chooses the HTTP version.
- A transient cloud failure does not assign a category. The article stays pending. Only the strike rule below can give that article the uncategorized fallback. A per-entry failure takes the uncategorized fallback at once, and the drain continues. Only Apple Foundation Models reports a per-entry failure.
- HTTP 408, HTTP 429, HTTP 500 to 599, a transport timeout, and a lost connection get a request retry when the failure takes the loop backoff. A request retry sends the same request to the same service after a short wait. The wait grows with each retry. A short valid `Retry-After` extends the retry wait. A longer valid `Retry-After` stops the drain at once without a request retry, and the loop honours the value. An Apple Foundation Models rate limit gets the same request retry. Other failures get no request retry.
- A failure that is not a per-entry failure stops the drain when it remains after the request retries. One exception applies: the drain skips the article when the failure has the transient disposition, no valid `Retry-After` value, and an abort reason other than `.rateLimited`. A failure that meets these three conditions is a skippable failure. The skipped article stays pending, and the drain sends the next article. A rate limit is a service limit, not a problem of one article, so it stops the drain. A billing failure has the blocked disposition, so it also stops the drain.
- A success is an article for which the provider returns a category. A local fallback and a per-entry failure are not a success. A second skippable failure before the next success stops the drain. A drain that skips an article and has no success stops after its last article. The banner and the loop backoff then apply, as for any drain that stops.
- A drain with at least one success gives one strike to each article that it skipped, also when the drain stops later. A drain with no success gives no strike. A failure that is not skippable never gives a strike. At three strikes, the next drain assigns the uncategorized fallback to the article and sends no request for it. The drain fetches pending articles in chunks. In each chunk, the drain sends the articles that an earlier drain skipped after the other articles. Timeline order does not change.
- `ClassificationEngine` keeps the strikes in memory only. The strikes reset when the app starts, when the provider, the model, or the key changes, when the user creates, edits, or removes a category, when the user reclassifies all articles, and when the Feedbin account changes to another username. Every reset also replaces the classification task. Manual Sync and Retry keep the strikes. A cancelled drain records no skip and no strike.
- Apple Foundation Models follows the same drain rule. The provider maps each Foundation Models error to a classification failure. After each error, the provider reads the model availability again. When the model is not available, the drain stops at once with the `.appleIntelligenceUnavailable` reason and the poll disposition. Every unavailability cause gets this reason: Apple Intelligence is off, the model is not ready, or the device is not eligible. The banner tells the user to check System Settings on the Mac, or Settings on the iPhone, and offers no button. The article stays pending and gets no strike. The next drain reads the availability before it sends a request. Before the drain, the provider counts the tokens of the category instructions with an empty prompt. When the count exceeds the context size of the model less the output reserve, the drain stops with the `.inputTooLarge` reason and the blocked disposition, before any request. An unavailable model skips this check, so the availability check reports the cause. A rate limit gets the request retry of a cloud rate limit. A known reset date extends the retry wait, as a valid `Retry-After` value does. A rate limit that remains after the request retries stops the drain with the `.rateLimited` reason and takes the loop backoff. While the loop waits after an Apple Foundation Models stop with a self-healing reason, the activation of the app ends the wait and starts a drain at once. The activation keeps the strikes. The activation does not end a blocked wait or a wait after a cloud provider stop. The activation does not cancel a running Sync or Reclassify All drain, also before its first progress report. Four errors are per-entry failures: the context size is exceeded, a guardrail rejects the content, the model refuses, or the model does not support the language. Three consecutive guardrail failures in one drain stop the drain with the `.categoriesDeclined` reason and the blocked disposition. The third article stays pending and gets no fallback. The first two articles keep the per-entry fallback. Any other request outcome starts a new count. Every other error, also an unknown error, is a skippable failure with the provider-unavailable reason.
- After the drain stops, the continuous loop waits before the next batch. The wait grows after each failed batch and resets when progress is persisted. A valid `Retry-After` extends the wait, up to one hour. Local configuration failures can be rechecked without HTTP. Every retry and every wait is bounded and cancellable. Cancelled work cannot change classification fields.
- The providers share one retry policy when a failure has the same meaning. When the drain stops, a transport failure, HTTP 408, HTTP 429, and HTTP 500 to 599 take the loop backoff. Other HTTP failures wait for explicit Retry, a settings change, or an hourly recheck. A provider differs only when its service gives a failure a different meaning, and this section states the reason. Vercel sends HTTP 402 for a billing failure: the team has no credit balance, or a budget reached its limit. A retry does not restore access after a billing failure. Vercel also sends HTTP 403 with the error type `customer_verification_required` when the team must add a payment method. This HTTP 403 is a billing failure too. Vercel sends HTTP 403 with the error type `no_providers_available` when a team model allowlist or a team provider allowlist blocks the model. Vercel sends HTTP 403 with the error type `forbidden` and a `ruleId` parameter when a routing deny rule blocks the model. An HTTP 403 with `no_providers_available`, or with `forbidden` and a `ruleId` parameter, has the `.modelRejected` abort reason. Vercel identifies a model outside the free tier only by the error message, not by an error type. An HTTP 403 whose message contains "free tier" or "free-tier", in any letter case, is a billing failure. Every other HTTP 401 or HTTP 403 has the `.keyRejected` abort reason. A billing failure gets no request retry and waits for explicit Retry, a settings change, or an hourly recheck. A valid `Retry-After` value does not shorten this wait. A Vercel budget can refresh at a fixed time. After the refresh, the hourly recheck restarts the drain within one hour. Explicit Retry restarts the drain at once. The banner for a billing failure names the provider that reported the failure.
- A blocked disposition must use an abort reason that the Settings screen can fix. A transient disposition must use a self-healing abort reason. A poll disposition is for a local re-check or a per-entry defect and carries no pairing obligation.
- Live JEV, Decision-1.1, and GPT-6 Luna Decisions classification quality requires owner evaluation. Offline wire and state tests do not establish model accuracy. The tests do not establish that the gateway returns the documented Choice answer for Decision-1.1 or GPT-6 Luna Decisions, or which Jev version `typesafe-ai/jev` serves. The `providerMetadata.gateway.routing` object of a live response names the model that ran.

---

## 3. Build & verify commands

| Variable         | Command                                                                              |
| ---------------- | ------------------------------------------------------------------------------------ |
| `$FORMAT_CMD`    | `make lint-fix` (`swift-format`, then `xcprojformatter` on the project file)         |
| `$LINT_CMD`      | `make lint` (`swift-format`, then a canonical-form check of `project.xcproj`)        |
| `$BUILD_CMD`     | `make build` (build for testing: the Mac app, then the iPhone app for the iOS Simulator) |
| `$TEST_CMD`      | `make test` (unit tests on the Mac, then on the iOS Simulator); `make test UNIT_TEST=FeederTests/<Suite>` or `UNIT_TEST=FeederiOSTests/<Suite>` runs one suite on one platform |
| `$VERIFY_CMD`    | `make test-all` (lint → build → Mac unit tests → iOS Simulator unit tests → `verify:` line) |

The Xcode Cloud workflow `Pull Request Gate` does the work of `$VERIFY_CMD` and is the full verification run of each version to be merged (`DOCTRINE.md` P6 and P9). The local `$VERIFY_CMD` is its fallback (§ 3 → Xcode Cloud). Name additional checks below.

- **Fast check:** `make light` (lint → build of both apps). Run it during development with the tests of the changed parts: `make test UNIT_TEST=FeederTests/<Suite>` or `UNIT_TEST=FeederiOSTests/<Suite>`, one suite per run. A change to a shared file runs a shared suite on both platforms. It needs no network. It does not replace the full verification run.
- **Tests that CI does not run:** Xcode Cloud runs the lint, the unit tests of both platforms, and the two UI checks (§ 3 → Xcode Cloud). It does not run `make test-stress-tsan`, the mutation check, or the hot-path evidence. The table in § 3 → Gates names their trigger and their runner. The triggered gates stay required for the surface that triggers them.
- **Sandbox:** `.claude/settings.json` runs the agent-run `make` targets (`lint`, `lint-fix`, `build`, `light`, `test`, `test-all`, `test-stress-tsan`) outside the Claude Code sandbox, with and without the `nice -n 19` prefix. Each entry matches only a plain call of that one target; only `make test` also takes arguments, for `UNIT_TEST=`. A call with a second target, another prefix, a redirect, or a `cd` stays in the sandbox. Inside the sandbox, CoreSimulator does not answer, so the iOS Simulator steps run only outside it. Inside the sandbox, a heavy target also stops at the build queue, because the sandbox blocks the lock in `/tmp` (§ 3 → Build queue).
- **Vulnerability check:** none. Feeder has no third-party package (§ 6); § 16 → Known gaps records the gap.
- **Local services:** the iOS Simulator only. No command needs a database server, a container, or the network. The headless test host uses an in-memory store and no Keychain item, on both platforms. `make build` needs no simulator device.
  - **Test device:** `make test` with a `FeederiOSTests` selector, and `make test-all`, start the test device first, in the background, so that its boot overlaps the lint, the builds, and the Mac suite. `Tools/SimulatorDevice/simulator_device.sh` clones the device from the template device and boots it; the iOS suite waits until the boot ends. The run deletes the clone after the iOS suite, and also after a failure, an interrupt, or the end of the `make` process. The clone name holds a hash of the checkout path, so parallel checkouts never share a device, and a run first deletes a clone that an interrupted run of the same checkout left. The boot has a limit of 300 seconds.
  - **Priority:** CoreSimulatorService starts the device processes, so they do not inherit the priority of `make`. The run sets nice 19 on every process of the device every 0.2 to 1 second, from the boot until the clone is deleted, and new processes inherit it; a new process that starts at another value runs at it until the next pass. A failed `renice` on a running process stops the run with the cause, so the gate never runs the device at a higher priority without notice.
  - **Busy device:** a booted device keeps several CPU cores busy for minutes after its boot ends. The iOS suite starts when the boot ends and runs beside that work, so an iOS test can take many times longer than on an idle device. A new or changed test that waits for a state uses `waitUntil`, whose limit is `asyncTestWaitLimit`, or a wait that a suite `.timeLimit` bounds. It does not expect the state within a short fixed time.
  - **Template device:** `feeder-unit-tests-template-27.2` (iPhone 18 Pro, runtime `com.apple.CoreSimulator.SimRuntime.iOS-27-2`). The first run on a Mac that finds no template makes it: it takes the lock folder `$TMPDIR/feeder-unit-tests-template-27.2.lock`, deletes a `feeder-unit-tests-template-27.2-draft` device that an interrupted run left, creates the draft, boots it at nice 19, waits until it is quiet, shuts it down, and renames it. The run samples the summed CPU of the processes of the draft every 5 seconds. The draft is quiet after two samples in a row below 100 %. A draft that stays busy for 600 seconds stops the run with the cause. A concurrent first run waits for the lock and then uses the template. A lock whose holder no longer runs, or that has had no holder for a minute, is a leftover and goes. All checkouts of the Mac share the template. No run boots, changes, or removes it after that. To remove it, stop every running `make test` and run `xcrun simctl delete feeder-unit-tests-template-27.2`; the next run makes it again.
  - **Missing runtime:** `make build` and the iOS test run stop with the install command `xcodebuild -downloadPlatform iOS -buildVersion 27.2`.
- **Dependency freshness check:** `DOCTRINE.md` P7 states when this check runs. Run this read-only procedure on the current `main`. The task PR records the result: "no due update", the deps PR link, or a recorded gap. An unavailable check is a recorded gap, not a pass.
  - **Xcode and SDK:** compare the installed Xcode release, its macOS SDK and iOS SDK, and the iOS Simulator runtime that the `Makefile` pins (`IOS_RUNTIME`, `IOS_RUNTIME_VERSION`, now 27.2) with the latest stable Xcode release and its iOS runtime. A newer runtime changes the pin, the template name, and § 1 in a deps PR. Do not adopt a prerelease, such as a beta or a release candidate. Report a newer stable Xcode to the owner, who installs it. A deps PR follows only when the new SDK needs a change in the repository.
  - **Swift packages:** none (§ 6). A future `Package.resolved` pin is compared with its latest upstream release.
  - **Vercel decision models:** read `GET https://ai-gateway.vercel.sh/v1/models`. This request needs no API key. Select the entries with the type `evaluation` and the `owned_by` value `typesafe-ai`, `microsoft`, or `openai`. Feeder keeps an unversioned ID, such as `typesafe-ai/jev`, so the check compares only the vendors without one. For such a vendor, an update is due when the list holds a decision model with a newer `released` value than the ID in `VercelDecisionModel`, or when the list no longer holds that ID. The check cannot see which version an unversioned ID serves. The owner reads `providerMetadata.gateway.routing.canonicalSlug` in a live response. A user who selected a replaced model keeps the same vendor after the update. Live classification with the new model is an owner check.
  - **Apple Foundation Models:** after a new SDK, read the `FoundationModels` documentation of that SDK for a new model, use case, or variant. Record a finding in an issue labelled `follow-up`.
  - **Delivery:** deliver a due model update first, in a dedicated `chore/deps-<topic>` PR through the normal review path. After the owner merges it, the owner builds and installs the app with `make install` (§ 16).

The `Makefile` at the repository root is the single source of truth for these commands. Never invoke `swift-format`, `xcprojformatter`, `xcodebuild`, or `xcrun` directly from commits, CI, or agent scripts — always go through `make`. The Xcode Cloud test actions run `xcodebuild` themselves, with the cloud schemes; `ci_scripts/` calls only `make` (§ 3 → Xcode Cloud). An agent edits `Feeder.xcodeproj/project.xcproj` as text and then runs `$FORMAT_CMD`.

One narrow exception: when an issue or the owner names an owner trace (§ 4 → Owner trace), an agent may read that trace with `xcrun xctrace export`, also with `--toc`. The raw export stays on the Mac. Only counts and durations go into an issue or a PR. An agent never runs `xctrace record` or `xctrace import`, and never uses `--launch` or `--attach`.

### Testing strategy

A test must protect a `VISION.md` invariant or a doctrine risk that an edit can break without notice. Delete a test that protects neither.

| Layer | What to test | How |
| ----- | ------------ | --- |
| Domain (`Feeder/Helpers/`, pure types) | Each rule and each edge case: chronology, the single category and its fallback, UTC at the boundary (§ 10), parsing, formatting. | Unit tests with fixed input and a fixed `Date`. |
| State owners (`SyncEngine`, `ClassificationEngine`, `ClassificationSettingsModel`, `SetupFlow`, `TimelineState`, and on the iPhone `ForegroundSession`, `StoreLaunch`, `BackgroundRefresh`, `TimelineListModel`, and `ArticleContentModel`) | The phase timeline: success, degraded, blocked, retry, cancellation. For `TimelineState`: no refresh after a failed write, and no stale effect after an account switch. | Fakes, an injected clock, and an in-memory container. `TimelineState` uses the real `SyncEngine` with isolated defaults, and a failing-trigger store. |
| Persistence (`DataWriter`, `DataReader`, `FeederMigrationPlan`) | One test per contract: each write, each read predicate, the off-main guard, each migration stage. | The real actors on an in-memory container. A migration test uses an on-disk store in a unique temporary folder. |
| Services (`FeedbinClient`, classification providers, key stores) | The request shape, the private fields, the map from status to disposition. | A stub transport or a memory store. No network. |
| Interface (`Feeder/Views/`, the views in `FeederiOS/`) | Each applicable state (§ 0). | One `#Preview` per state. Logic moves to a tested owner. A layout test only pins a documented platform defect (§ 7, § 14) or the selection-text rule (§ 11). The pending first fetch of the article list has no preview. `EntryListDisplayStateTests` pins its display rule. |
| AppKit focus and first responder (the focus check) | Focus after a click, keys while the web view has focus, and the VoiceOver label of the detail pane. | One XCUITest method in one launch, in the Xcode Cloud workflow `UI Checks`. |
| Settings keyboard path (the settings check) | The keyboard path of the API key sheet and of the Reclassify prompt in the running app. | One XCUITest method, in the Xcode Cloud workflow `UI Checks`. |

Add no other XCUITest.

Do not test Apple framework behaviour, styling, a private helper whose owner has tests, or a timing budget (§ 4 owns performance evidence). Keep key storage, privacy, retry, and state-transition coverage in unit tests.

Platforms: `FeederiOSTests` compiles every file in `FeederTests/` except the files that `project.xcproj` names as its exclusions (§ 0 → Target membership). A new test file therefore runs on both platforms. Exclude a test file from `FeederiOSTests` only when it imports AppKit, names a Mac-only type or a declaration of a Mac-only test file, or pins the macOS HTML parser output.

Hygiene for a new or changed test:

- Do not use a real Keychain item, `UserDefaults.standard`, `URLCache.shared` or another shared URL-loading store, the general pasteboard, or the app's on-disk store. The Mac unit-test host runs in the owner's app container. The iOS Simulator host runs in the container of the device of its run. App code reads and writes its settings and sync keys through `AppDefaults.current`. A launch without the Feedbin account, also the unit-test host, gets the isolated suite `com.calmdonut.feeder.accountless`, and the first read empties that suite. AppKit still writes its split-view autosave keys to `.standard`.
- Do not use a fixed sleep over 100 ms. Wait for a state, or inject a clock.
- An on-demand test uses `.enabled(if:)`.

### Gates

| When | Who | Check |
| ---- | --- | ----- |
| Development | dev | `$FORMAT_CMD`, then `make light` and the suites of the changed parts, before the push for review. |
| Each version to be merged | Xcode Cloud runs it. The lead confirms the result before the hand-off, and qa confirms it for a change with a high-class part (§ 0). | The workflow `Pull Request Gate` passes on the PR head (§ 3 → Xcode Cloud → Gate evidence). Fallback: `$VERIFY_CMD` (§ 3 → Xcode Cloud → Fallback). |
| Mutation check | dev | `make test UNIT_TEST=FeederTests/<Suite>` or `UNIT_TEST=FeederiOSTests/<Suite>`, one suite per run, in a detached worktree. |
| A change to the `DataReader` or `DataWriter` container or executor (§ 14) | dev | `make test-stress-tsan` |
| UI trigger | Xcode Cloud runs it. The lead and qa read the result. | The workflow `UI Checks` passes on the PR head: the focus check (`testFocusFlows`) and the settings check (`testVercelSettingsKeyboardSmoke`). |
| Hot-path trigger (§ 4) | dev | The § 4 evidence, or "no new hot-path work" and the reason |
| After-trace trigger | owner | An owner trace of the slow action after the fix (§ 4 → Owner trace) |

The local fallback run (§ 3 → Xcode Cloud → Fallback) uses this stamp. `make test-all` ends with one stamp line: `verify: head=<sha> tree=clean|dirty result=<result> tests=<n> ios_result=<result> ios_tests=<n>`. `tree=clean` means that HEAD did not move, and that `git status` showed no change and no untracked file at the start and at the end of the run. `result` and `tests` belong to the Mac unit suite, and `ios_result` and `ios_tests` to the iOS Simulator unit suite. Each `tests` value counts the passed tests of its suite. A failure of either suite stops `make` before the stamp line. Only a `tree=clean` line with `result=Passed` and `ios_result=Passed` is fallback gate evidence. Its head is the PR head. The lead compares the line with the PR head before the hand-off. `make test-all` refuses a `UNIT_TEST` selection.

The bundle name at the start of each `UNIT_TEST` selector routes it: `FeederTests` runs on the Mac, and `FeederiOSTests` runs on the iOS Simulator. The default selects both bundles. A run skips a platform that no selector names. An empty list, or a selector with another bundle name, stops `make` before the build.

A run with `UNIT_TEST` or `UI_TEST` fails when fewer tests pass than there are selectors, counted for each platform. The guard counts passed tests. The guard proves that a selector matched a test only when the run has one selector, or when each selector names one test method. A mutation check therefore selects one suite per run. A Swift Testing single-test selector can match no test, so select the suite. Use the suite type name, not the file name.

The UI checks run in Xcode Cloud, in the workflow `UI Checks` (§ 3 → Xcode Cloud). The workflow starts by itself for a pull request that changes a file of the UI trigger. Before the hand-off, such a PR has the status `Feeder | UI Checks` with the value success on its head. When the workflow did not start for the head, the lead starts it by hand on the PR, in Xcode or in App Store Connect. A PR that changes no file of the UI trigger does not trigger the UI checks. The PR and the qa review list the result as `UI Checks: success on <SHA>` or `not triggered`. After a failure, fix the cause and push; the push starts a new run. `make test-focus` and `make test-ui` are the local way to debug a failure. They take over the screen, so the owner runs them. An agent runs one only when the owner asks in that task, in the foreground, and never detached. Quit the installed Feeder first.

The owner trace needs the owner's real data, so the owner records it. When the after-trace trigger matches, the PR and the qa review list the trace as `ran on <SHA>: PASS` or `triggered, pending owner run`. A pending owner trace does not block a PASS. The owner merges, so the owner decides whether a pending check must pass before the merge.

- **UI trigger:** the PR changes a file in the folder `Feeder/Views/`, `FeederUITests/`, `Tools/UITestRunner/`, `ci_scripts/`, or `Feeder.xcodeproj/xcshareddata/`, or one of the files `Feeder/Data/UITestDataSeeder.swift`, `Feeder/Classification/ClassificationSettingsModel.swift`, `Feeder/Classification/APIKeyEdit.swift`, and `Makefile`. A folder includes its subfolders. The pull-request start condition of the workflow `UI Checks` holds the same list, so a change of the list changes both.
- **After-trace trigger:** the PR closes an issue that names an owner trace.

### Build folders

A full clone uses `/tmp/FeederDerivedData`. A linked `git worktree`, or a copy without `.git`, uses its own `.build/DerivedData`. A second full clone therefore shares the folder of the main checkout. Both apps build into the same folder: the Mac products in `Build/Products/Debug`, the iPhone products in `Build/Products/Debug-iphonesimulator`. The local fallback run and mutation checks use a linked worktree under `$TMPDIR`. The agent removes each worktree after use (`git worktree remove` deletes the folder). Do not pass `DERIVED_DATA` to a gate run.

### Build queue

- **Lock:** only one heavy `make` run of a user runs on the Mac at a time. All checkouts, linked worktrees, and clones share the lock `/tmp/feeder-build-queue-<uid>/lock`. The path does not use `TMPDIR`, because each Claude Code session has its own `TMPDIR`. The folder has mode 0700 and its files have mode 0600. A run refuses the folder when another user owns it.
- **Heavy targets:** `build`, `light`, `test`, `test-all`, `test-stress-tsan`, `install`, `test-ui`, and `test-focus`. A call that names one of them takes the lock. `lint`, `lint-fix`, `help`, `clean`, and `artifacts` alone take no lock.
- **Scope:** the run waits while `make` reads the `Makefile`, before the first recipe. The lock therefore covers every prerequisite, also the background start of the test device. A nested `make` of the run does not wait.
- **Release:** `Tools/BuildQueue/build_queue.sh` holds the lock in a background process. That process ends when the `make` process ends: after success, a failure, an interrupt, or a kill. The kernel releases the lock when that process ends, also after `SIGKILL`, so no lock stays behind. A recipe process that outlives a killed `make` process runs outside the queue. A kill of only the hold process also frees the lock while the run continues. A `make` process that ended but is not reaped (a zombie) counts as ended.
- **Wait:** a waiting run prints the PID and the checkout of the holder when it starts to wait, and again every 30 seconds. The file `/tmp/feeder-build-queue-<uid>/holder` holds the same values. When the holder is unknown, the line says so. The wait has no time limit, because a long queue and a stopped holder look the same. Ctrl-C ends the wait and does not change the holder.
- **Job cap:** each `xcodebuild` call that builds passes `-jobs $(XCODEBUILD_JOBS)`. The default is 4, half of the 8 cores of the owner's Mac. A `test-without-building` call builds nothing and takes no cap.

### Xcode Cloud

- **Gate:** the workflow `Pull Request Gate` is the full verification run of each version to be merged (`DOCTRINE.md` P6 and P9). It runs in a clean cloud checkout, so no party runs `make test-all` for a PR while Xcode Cloud is available. Development stays local: `make light` and the suites of the changed parts, through the build queue (§ 3 → Gates).
- **Gate evidence:** on the PR head, the status `Feeder | Pull Request Gate` is success, and the checks `Feeder | Pull Request Gate | Test - macOS` and `Feeder | Pull Request Gate | Test - iOS` are success. `gh pr checks <N>` lists the status and the checks of the current PR head, and `gh pr view <N> --json headRefOid` gives that head. The lead before the hand-off, and qa for a change with a high-class part, read both and record the head SHA with the result. A non-Markdown PR with no `Pull Request Gate` status on its head has a missing run: start the workflow by hand on the PR, in Xcode or in App Store Connect. A missing or failed run is FAIL.
- **Integration base:** for a pull request, Xcode Cloud merges the PR branch and its target branch before the build ([Configuring start conditions](https://developer.apple.com/documentation/xcode/configuring-start-conditions)). The GitHub result names only the head, so the PR head must contain the current `main`: `git merge-base --is-ancestor origin/main <head>` exits 0. The head is then the tested integration. When `main` moves, the lead merges `main` into the PR branch (a merge, no rebase) and pushes. The push starts a new run.
- **No run needed:** a pull request that changes only Markdown files (`.md`) starts no run and needs none (`DOCTRINE.md` P6). Markdown is not an input of the build or the tests.
- **Fallback:** when Xcode Cloud is not available, for example when the quota of the month is used up or the service is down, the full run is local. The party that `DOCTRINE.md` P9 names (qa for a change with a high-class part, otherwise the lead) runs `$VERIFY_CMD` once, in a clean linked worktree of the PR head that contains the current `main`, and quotes the `verify:` line and the head (§ 3 → Gates). No run in a FAIL round. A triggered UI check is then `pending`, and the owner decides about the merge. The lead tells the owner about the fallback.
- **Work:** one run does the work of `make test-all` without the `verify:` line: the lint, the build and the unit tests of the Mac app (`FeederTests`), and the build and the unit tests of the iPhone app (`FeederiOSTests`) on the iOS Simulator. A run takes about 7 minutes, and its two actions run for about 12 minutes together.
- **Workflow:** the workflow `Pull Request Gate` of the Xcode Cloud product `Feeder`. Apple's server holds the workflows, not the repository, so the PR that changes a workflow records the change. Xcode 27.2 on macOS 27.2.1, with no clean build. The action `Test - macOS` uses the scheme `FeederCloudTests` on a Mac with the same macOS. The action `Test - iOS` uses the scheme `FeederiOSCloudTests` on an iPhone 18 Pro simulator with iOS 27.2. A run starts when a pull request that targets `main` opens or gets a push, and a newer run cancels an older run of the same pull request. The open of a draft pull request and the change to ready for review start no run. A manual start works on any branch, and on a pull request that targets `main`.
- **UI checks:** the workflow `UI Checks` of the product `Feeder` runs the focus check and the settings check, the two methods of `FeederUITests`, with the scheme `FeederCloudUITests` on a cloud Mac with the same Xcode and macOS. It does not take over the owner's screen. A run starts when a pull request that targets `main` opens or gets a push and changes a file of the UI trigger (§ 3 → Gates), and a newer run cancels an older run of the same pull request. A manual start works on any branch, and on a pull request that targets `main`. A run takes about 3.5 minutes.
- **Other workflows:** no workflow starts on a push to `main`. The product `FeederiOS` has one workflow, `Default`. It is off, and it starts no run. Xcode Cloud requires one workflow for each product.
- **Repository parts:** the schemes `FeederCloudTests` and `FeederiOSCloudTests` each hold one unit-test bundle. They set `FEEDER_HEADLESS=1` for the test host and mark the bundle not parallelizable, as `make test` does with `TEST_RUNNER_FEEDER_HEADLESS=1` and `-parallel-testing-enabled NO` (§ 14). `ci_scripts/ci_post_clone.sh` runs `make lint` only in the action of the scheme `FeederCloudTests`; a failed lint fails that action. `Feeder.xcodeproj/xcshareddata/xcodecloud/manifest.json` links the project to its Xcode Cloud products.
- **Change:** edit a workflow in Xcode or in App Store Connect. An edit through the App Store Connect API sends every start condition: a request that names one start condition removes the others.
- **Result:** Xcode Cloud reports each run as checks on the PR in GitHub (`gh pr checks <N>`): one check for the workflow and one for each action. The build report in Xcode (Report navigator → Cloud) or in App Store Connect (Xcode Cloud) holds the logs and the test results.
- **Quota:** the plan gives 25 compute hours each month. The owner reads the usage in App Store Connect (Xcode Cloud → Usage); the API shows no usage figure. To keep the runs few, push to a PR only after the fast check and the suites of the changed parts pass, and push related commits together.

---

## 4. Performance budgets

- **UI frame budget:** 16 ms baseline; 8.3 ms on ProMotion displays.
- **Cold start:** < 2 s on supported Macs.
- **Memory ceiling:** < 500 MB resident during normal browsing.
- **Article list scroll:** 120 fps achievable on ProMotion.
- **Sync / classification:** background work must not block the UI; long-running classification batches are cancellable and yield cooperatively.

Profile before optimizing. Stay inside these budgets unless a measurement-backed Intentional Divergence (§14) is recorded. No automated check measures these budgets. An owner trace (§ 4 → Owner trace) measures the frame, cold-start, scroll, and sync budgets. No check measures the memory ceiling.

### Hot-path gate

- **Trigger:** the diff changes `ContentView.swift`, `SidebarView.swift`, `EntryListView.swift`, `EntryRowView.swift`, `EntryDetailView.swift`, or `Support/ScrollAnchorKeeper.swift` under `Feeder/Views/`, `DataReader.swift` or `DataWriter.swift` under `Feeder/Data/`, `EntryListScrollAnchor.swift` under `Feeder/Helpers/`, or the `UnreadCountsSnapshot` declaration in `Feeder/Data/DataWriterDTOs.swift`.
- **New hot-path work:** new main-actor work that runs for each frame, row, keystroke, or selection change, or a new `DataReader` or `DataWriter` read or write.
- **Answer:** the PR answers the gate in one line: `not triggered`; or `no new hot-path work` and the reason; or the evidence for each unit of new hot-path work.
- **Evidence:** a test and a `PerformanceSignpostName` interval around the work. For work that runs off the main actor, the test is a `@MainActor` off-main test (§ 5). For work that stays on the main actor, the test bounds the input size of the work through the existing API, for example the page limit or the visible rows. The test adds no production hook. No test bounds a duration.
- The gate needs no owner run.

### Owner trace

When one of these feels slow more than once, the owner records a trace: a sidebar move, an article open, a scroll, the UI during a sync, or a launch. The owner records every trace.

- Record in the daily app with the real data, and do not relaunch the app first. For a slow launch, let Instruments launch Feeder.
- Use the Time Profiler template, which includes Hangs, and add the os_signpost and Swift Executors instruments. For a scroll hitch, use the Animation Hitches template. Record for 30 to 60 seconds, and repeat the slow action three to five times.
- Save the trace as `~/Desktop/feeder-<topic>.trace`. The trace stays on the Mac, because the repository is public.
- Add one sentence to the issue: what felt slow, the trace file name, and the build identity. The build identity is the branch and the `git log -1 --oneline` of the installed build.
- Find the `read-fetch-sections` track in the os_signpost instrument. Each signpost name has its own track below the `com.calmdonut.feeder` subsystem and the `PointsOfInterest` category. The interval runs on a background thread, and the instrument shows the start thread and the end thread of each interval. A failed executor binding (§ 5) stops the app at a `dispatchPrecondition` guard before the interval begins. The end message holds the paging mode and the row count: `mode=first|above|after rows=<n>`.
- Check the executor of slow work in the Swift Executors instrument. It shows a track for the Main Actor and a track for each serial executor, so it shows `DataReader` and `DataWriter` work (§ 5) apart from Main Actor work.

### Signposts

`PerformanceSignpostName` holds every name. A PR that adds or removes a name updates this list. `row-body-build` is an event. Each other name is an interval.

| Name | The felt symptom that it attributes |
| ---- | ----------------------------------- |
| `sidebar-click` | A sidebar move is slow. The interval is the SwiftUI commit after the selection changes. |
| `article-click` | An article open is slow. The interval is the SwiftUI commit after the row selection changes. |
| `detail-render` | The article body appears late. The interval covers the HTML render in a detached task. |
| `read-fetch-sections` | The article list appears late. The interval is the fetch, the projection, and the grouping on the `DataReader` actor. |
| `read-article-content` | The text of an article appears late on the iPhone. The interval is the read of the article on the `DataReader` actor. |
| `structural-reload` | The article list stays blank after a sidebar move. The interval runs from the start of the reload, after the debounce, to the new rows. |
| `reload-diff` | A list reload is slow on the main actor. The interval is the row comparison. |
| `reload-state-assign` | A list reload is slow on the main actor. The interval is the state assignment. |
| `scroll-anchor` | A refresh moves the rows of the article list, or the list stutters when a refresh lands. One interval is the capture of the on-screen rows before the assignment. The other interval is the compensating scroll after the table update. The end message holds `phase=capture` with the result, or `phase=compensate` with the scroll distance. |
| `tab-select` | Tab from the sidebar into the article list is slow. The interval is the viewport read that picks the row to select. The end message holds the count of rows on screen: `rows=<n>`. |
| `contentview-reeval` | A list reload makes the whole window stutter. The interval runs from the new visible rows to the next `ContentView` render. |
| `row-body-build` | A list reload is slow for a large category. More events inside one `structural-reload` interval than visible rows show that the `List` builds rows that are not visible. |
| `net-fetch-page` | A sync is slow. The interval is the network request for one page. |
| `write-persist-page` | The UI is slow during a sync. The interval is the persist of one page. A `read-fetch-sections` interval that overlaps it shows that the persist delays the article-list read on the shared SwiftData coordinator. The page fetch is pull-based, so a `net-fetch-page` interval separates each pair of persists. |
| `account-reset` | A switch to another Feedbin account is slow. The interval is the delete of the previous account's feeds and entries on the `DataWriter` actor. |
| `mark-unread` | Mark as Unread is slow to show in the article list. The interval is the store write on the `DataWriter` actor. |
| `read-state-refresh` | Read state from another device shows late after the app becomes active, or the UI is slow at activation. The interval is one read-state routine: the push, the unread-IDs request, and the store write on the `DataWriter` actor. |
| `read-intent-queue` | An article open or a mark as read or unread is slow. The interval is the `UserDefaults` write of the read-state queues on the main actor (§ 14). |

### Rollback

Commit `c27208c3b1f588b9a6332110196a2458f8c4d139`, the base of the removal, holds the full automated performance harness. Restore a part of the harness only when an owner trace shows a regression that a repeatable measurement must guard.

---

## 5. Persistence shape

- **Storage primitive:** SwiftData (`@Model`, `ModelContainer`, `@Query`).
- **Writes:** ALL writes go through `DataWriter` (`@ModelActor`). No `ModelContext` on MainActor (§0). Each write operation runs every throwing fetch before its first mutation and saves once through `DataWriter.commit()`. A failed save discards every pending change, so a later save cannot commit it (§ 14). `DataWriterSaveFailureTests` pins the contract with a forced save failure on an on-disk store.
- **Reads (article list + sidebar counts, and the open article on the iPhone):** go through `DataReader` (`@ModelActor`) — a SECOND **read-only** `ModelContext` on the SAME app container as `DataWriter` and the SwiftUI main context (`autosaveEnabled = false`; zero `insert`/`save`). The separate actor keeps these reads off the writer actor's mailbox; the shared container keeps `PersistentIdentifier`s interoperable so the Mac render/selection path (`modelContext.model(for:)`) is unchanged (§0, §14). The iPhone article screen reads no `Entry` model on the main actor: it shows the title of its row, and `ArticleContentModel` reads the article, with the date line of its header, through `DataReader.fetchArticleContent`.
- **Off-main is the EXECUTOR, not the actor.** `@ModelActor` + `DefaultSerialModelExecutor` guarantee only *serialised, thread-safe* context access — NOT background execution. Awaited from a MainActor caller (every SwiftUI read site is one), a bare model actor's fetch runs **on the main thread**, silently (measurement in §14). So every SwiftData actor (`DataReader`, `DataWriter`) MUST bind its executor to a dedicated **background** queue (a custom `SerialModelExecutor`, §14) and assert `dispatchPrecondition(condition: .notOnQueue(.main))` at the top of each fetch/write. Never assume off-main execution from the actor keyword. A `@MainActor` test proves the executor binding: the actor's isolated methods do not run on the main thread (`DataReaderOffMainExecutorTests`, `DataWriterOffMainExecutorTests`). An owner trace (§ 4) shows main-thread time on real data.
- **Persisted entities:** declared by `VISION.md → Persistence and Privacy Posture`.
- **Schema versioning:** SwiftData first-party migration. Every shipped schema shape is a `VersionedSchema` (e.g. `FeederSchemaV1`). `FeederMigrationPlan: SchemaMigrationPlan` lists the versions in order plus the stages between them. The `ModelContainer` is opened with the plan so SwiftData runs the right stage at launch. **Prefer lightweight stages** (`.lightweight(fromVersion:toVersion:)`) for additive / removal-only changes — no data movement needed. **Use custom stages** (`.custom(fromVersion:toVersion:willMigrate:didMigrate:)`) when a denormalized display field needs recomputing or when data has to be transformed. **No auto-wipe on schema change.** Feeder never deletes a store file. When the on-disk store does not open, Feeder logs the error, changes no store file and no defaults key, and shows the store recovery view with two actions: Quit Feeder and Start Over. On the iPhone the view has one action, Start Over, because an iPhone app does not quit itself. `StoreOpenTests` pins on both platforms that a failed open of a store with an unknown schema, or of a file that is not SQLite, leaves no store file open, and that Start Over keeps the new store and the backup also while another connection holds the moved files. Start Over removes `lastSyncDate`, the entry coverage cursor (`entryCoverageCursor`), and the seeded flag, moves `Feeder.store`, `Feeder.store-shm`, and `Feeder.store-wal` into a new backup folder next to the store, and then opens a new store. A failed move stops Start Over and moves the earlier files back. `StoreRecovery` owns these rules, and `StoreOpenTests` pins them. An in-memory store that does not open stops the launch. Each app keeps its own store, `Feeder.store`, in the Application Support folder of the app. User folders, categories (with `displayName`, `categoryDescription`, `keywords`, `sortOrder`), classified entries (`primaryCategory`, `primaryFolder`), and feeds must survive every schema bump.
- **Pre-computed display fields:** `DataWriter` pre-computes `plainText`, `formattedPublishedTime`, `primaryCategory`, `primaryFolder`, `displayDomain`, `summaryPlainText`, `articleBlocksData` at write time. **Any future schema change that touches the inputs to these fields requires a custom migration stage that recomputes them** so older rows render consistently with newly synced rows. The pure helpers in `Helpers/EntryFormatting.swift` and `Helpers/HTMLToBlocks.swift` are `nonisolated` and reusable from inside `willMigrate` / `didMigrate` closures.
- **Migration stages run inside the container open**, not through `DataWriter`. They receive a raw `ModelContext`, which is the documented Apple pattern and an intentional, bounded exception to "all writes through `DataWriter`" (§0) — migration stages only.
- **Forbidden persistence:** anything declared forbidden in `VISION.md → Persistence and Privacy Posture`.

---

## 6. Approved dependencies

Default answer to "should we add a library?" is **no** — especially for what Apple frameworks already solve. A new third-party SPM dependency requires an entry in this table **before** it lands in `Package.resolved`.

| Dependency                       | Version | Why it earns its place | Approver | Date |
| -------------------------------- | ------- | ---------------------- | -------- | ---- |
| _(none — Apple frameworks only)_ | —       | —                      | —        | —    |

---

## 7. Stack-specific reject-list additions

Hard rules for this stack; `/codereview` enforces every entry on every reviewed PR.

**Concurrency — prohibited pattern → replacement:**

| Prohibited                     | Replacement                           |
| ------------------------------ | ------------------------------------- |
| `DispatchQueue` / GCD          | `Task {}`, `async let`, `TaskGroup`   |
| `OperationQueue`               | `TaskGroup`                           |
| `NSLock` / semaphores          | `actor` isolation                     |
| `Timer.scheduledTimer`         | `Task.sleep(for:)` loop               |
| Completion handlers            | `async` functions                     |
| `Combine` for async            | `async` / `await`, `AsyncSequence`    |
| `withCheckedContinuation`      | Native async API or redesign          |
| `[weak self]` in Task closures | Structured concurrency                |

**Further reject-list entries:**

- `ObservableObject`, `@StateObject`, `@ObservedObject`, `@EnvironmentObject`, `@Published` in new code — Observation framework only.
- `NavigationView` — `NavigationSplitView` / `NavigationStack` only.
- `ModelContext` on MainActor for writes — all writes through `DataWriter` (§0, §5).
- A SwiftData actor (`@ModelActor` / `DefaultSerialModelExecutor`) whose fetches/writes are NOT bound to a dedicated **background** executor and NOT guarded by `dispatchPrecondition(condition: .notOnQueue(.main))` — the bare `ModelActor` pattern only *serialises* access; awaited from a MainActor caller it executes on the **main** thread, silently. Off-main means a custom `SerialModelExecutor` on a background queue (§5, §14), asserted, and proved by a `@MainActor` off-main test for each SwiftData actor (§ 5) — never assumed.
- Filtering `@Query` results in Swift — push predicates to SQLite via the `@Query` predicate.
- `@unchecked Sendable`, `nonisolated(unsafe)`, `@preconcurrency`, `MainActor.assumeIsolated` without an inline-justified, audited comment explaining why no safe alternative exists.
- Expensive work in `body` — no regex, loops, or Calendar math during view rendering (§0, §4).
- `print()` in shipped code; `os.Logger` lines that interpolate user-derived values without `.private` (§8).
- `AnyView`, broad type erasure, reflection tricks unless there is a measured benefit.
- Force-unwraps (`!`) and `try!` outside tests and `#Preview`.
- `var` where `let` suffices.
- `TODO`, `FIXME`, `HACK`, or commented-out code in a shipped diff.
- A comment that narrates history — "previously", "used to", "the old …", "before the fix", "replaces", "retired", "now supports" — or that describes a design the diff removes (§ 15 → Comments).
- A comment whose meaning depends on an issue number, a PR number, or a commit reference. Delete the reference: the comment must still read correctly. A named `STACK.md` section is a valid reference; a bare `#170` is not.
- A comment citing a line number, a file offset, or a count of things elsewhere in the tree — a later edit invalidates it silently.
- A comment over 5 lines. This one is a smell, not an automatic FAIL: the reviewer clears it by naming the constraint each line carries. A block that cannot be defended line by line is rationale and moves to the issue, the PR, or §14. Never cut a contract to reach the number.

  These four entries govern comments in **source files**. §14, the issue, and the PR are where the banned content belongs — measured numbers, rejected alternatives, and the history of a rule are the *purpose* of §14, never a violation in it.
- Persisting or computing with local-time / calendar-component values instead of a `Date` instant; manual UTC-offset arithmetic; a `DateFormatter` / `Calendar` without an explicit `timeZone` in logic (§10; the pre-computed display-string field is a documented divergence, §14).
- Custom controls where a standard macOS component exists; private API calls; third-party UI frameworks (§11).
- New SwiftPM packages without a §6 entry approved in advance.
- A modifier placed outside `navigationSplitViewColumnWidth` on a column's content (measured 2026-09-17: an outer `onGeometryChange` hides the width preference from the split view, and the column lays out at the platform default); use `persistedColumnWidth(column:ideal:)`, whose regression test (`PersistedColumnWidthTests`) pins the order.
- A Mac article-list row whose height is not the row floor, `AppFontSettings.entryRowHeight` (measured 2026-09-16: on macOS 27 the `NSTableView`-backed `List` can draw rows at the table's fallback row height, `defaultMinListRowHeight`, until a scroll re-tiles the table). Every row renders at the floor, and the article list sets `defaultMinListRowHeight` to the floor, so a row at the fallback height is whole. The fixed height forces two rules: the title, domain, and summary lines fit the fixed text column, and the summary shows only the whole lines that the title leaves free. `EntryRowGeometryTests` pins the floor, the fit, and the line counts.
- In `EntryListView.apply`, a `sections` assignment without a call to `ScrollAnchorKeeper.prepareForUpdate(from:to:)` immediately before it, or a `ScrollViewProxy.scrollTo` call on that path. Measured 2026-10-02 on macOS 27.0.1: the `NSTableView`-backed `List` keeps the clip origin when rows land above the visible rows, so the visible content moves down by the height of the new rows, also at the top (§ 14). `appendNextPage` and the structural prefix assign `sections` without a capture on purpose: an append adds rows only below the loaded window, and a structural reload starts at the top. `EntryListScrollAnchorLayoutTests` pins the kept offset.

---

## 8. Logging & privacy

- **Logger:** `os.Logger` per subsystem / category; `OSSignposter` for hot-path measurement. Log significant state changes only.

```swift
// In @MainActor files (default isolation):
private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "ModuleName")

// In non-MainActor actors:
actor FeedbinClient {
  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "FeedbinClient")
}
```

- **PII redaction:** use `os.Logger` `.private` interpolation for any value derived from user data (article URLs, feed URLs, API keys, classification prompts).
- **Crash reporter:** none. No Sentry / Crashlytics / equivalent.
- **Privacy declaration:** keep `PrivacyInfo.xcprivacy` accurate. Every required-reason API call is declared.
- **Secrets:** never in the repo. Configuration via the macOS Keychain or `.env` (gitignored). Agents never read `.env` files (enforced by a settings hook). A request that carries a credential uses an ephemeral session, never `URLSession.shared` or a `.default` configuration.
- **Article resources:** `ArticleResourcePolicy` holds the one policy for the web reader and the native reader. An article loads only its images, from the original hosts, over https. Feeder upgrades an http image URL to https. A blocked image does not show. The web reader blocks scripts, frames, stylesheets, fonts, media, and every other remote resource with a CSP in `article-template.html`. The renderer replaces an unknown iframe with a link to its source. The web view loads only the HTML that Feeder gives it: a meta refresh, a redirect, a form, and a frame navigation are cancelled. A link opens in the default browser only on a user click, and only for http and https. The native reader applies the same link rule. On the iPhone, both readers use the same policy and the same shared code (`ArticleWebLoading.swift`, `ArticleImageSession`). The iPhone web reader turns off the link preview (`allowsLinkPreview`): a long press on a link would show the link destination inside the app. On the iPhone, Open in Browser opens the link of an article only for http and https. An article load starts only after the main-frame decision of the previous article load. Only the newest waiting load starts. A terminated web content process clears the pending decision and starts the waiting load. The terminated load does not restart. The web reader uses one in-memory website data store that refuses cookies. An article load waits until the store refuses cookies. The native reader loads images through `ArticleImageSession`: an ephemeral session with no cookies, no credentials, and a memory-only cache. A redirect of a native image request must stay on https. The web template sets the `no-referrer` policy and turns off DNS prefetch.
- **Feedbin account:** One Keychain item holds the Feedbin username and password: a generic password with the service `com.calmdonut.feeder` and the account `feedbin_account`. Its data is a JSON object with both values, so no Keychain attribute holds the username. One read returns both values, so the read shows at most one Keychain access dialog for the account. The one-time migration deletes the old `feedbin_password` item after it writes the `feedbin_account` item. That unverified delete can show one more dialog or fail with `errSecInvalidOwnerEdit` (-25244). `SyncEngine` reads the `feedbin_account` item once per launch through `FeedbinCredentialStore`, off the main actor. Settings and the setup never read it. The setup marker (`setupMarker` in `AppDefaults.current`) holds `pending` or `complete`. No sync and no classification starts before `complete`. A stored account with a `pending` marker has the `.awaitingStart` phase: the account is not signed in, `SyncEngine` keeps the verified client apart from its active client, and no sync, backfill, read push, or read-state routine sends a request. `SyncEngine.completeSetup()` writes `complete` and signs in. It does nothing while an account save runs. Each app waits in `.awaitingStart` until Start Reading. The headless test host, which also hosts the unit tests, and previews use no account, so their setup counts as complete. Both apps have five setup steps: the Feedbin account, which Feeder verifies; the classification provider, model, and API key; the folders and categories; the sync settings; and a summary with Start Reading. `SetupFlow` owns the step on both apps; only the marker and the values that each pane saves persist. The classification, categories, and sync steps, and the account step of a stored account, show their Settings pane in the setup variant, which hides the sync status, Sync Now, Reclassify All, Retry, the abort banner, and the reclassification prompt. The account step of an install with no account asks for the email and the password. A launch in the `.awaitingStart` phase resumes at the classification step. A launch with the marker `complete` and no account shows only the account step, and the sign-in then shows the articles. Start Reading calls `completeSetup()`, and the sign-in observer of each app then starts the sync and the classification once. A Vercel AI Gateway with no API key, and an Apple Intelligence that is not available, do not block the start. On the Mac, `SetupWindowRoute` gives the no-account phase and the `.awaitingStart` phase to the Set Up Feeder window, and every other phase to the main window. A window that opens in a phase of the other window opens the other window and then closes itself. The checking phase belongs to the main window, so the stored articles stay readable while a Keychain access dialog waits. Command-[ goes back, so the categories step has no folder move shortcuts. The Settings window uses the setup variant in the `.awaitingStart` phase, and in the no-account phase while the marker is not `complete`. On the iPhone, the account gate shows the steps in one `NavigationStack` in the no-account phase and the `.awaitingStart` phase. The system back button goes to the previous step, and Continue at the bottom of each step goes to the next step. The checking phase shows a progress view, and the unreadable phase shows the unreadable state. The step stays when the app goes to the background and returns. A launch writes the marker only after a successful read of a stored account. With no marker, a `lastSyncDate` or an entry coverage cursor gives `complete`, and neither value gives `pending`. A launch with no account or with a failed read writes no marker. A save from a phase that is not signed in writes `pending` before the add, unless the marker is `complete`. A save from the unreadable phase with no marker infers the marker as the launch does. A failed add keeps the marker. An account switch and Start Over keep the marker. `errSecItemNotFound` means that no `feedbin_account` item exists. Every other failed status, and data that does not decode, is a failed read: Feeder shows the unreadable state and never the setup. Feeder reads again only on Retry, on a sync request in that state, and at the next launch. While a Keychain access dialog waits, the read waits too. This wait is not bounded and not cancellable (#318). § 16 → Signing states when the dialog shows. A save verifies with Feedbin, deletes the stored `feedbin_account` item, and then adds a `feedbin_account` item with the new values. If that delete fails, for example with `errSecInvalidOwnerEdit` (-25244) for an item that another build wrote, the current account stays in use and the save reports the error. If the add fails after the delete, no `feedbin_account` item is saved: Feeder stops the sync and shows the setup. The one-time migration moves the `feedbin_username` value from `UserDefaults` and the `feedbin_password` item into the `feedbin_account` item. It runs only when no `feedbin_account` item exists, never contacts Feedbin, and removes the old values only after the write. A successful save also removes the old values. A failed delete of the old `feedbin_password` item never fails a save. A save with a failed add does not remove the old values, so the next launch can still move them into a `feedbin_account` item. A save with another username resets the previous account after Feedbin accepts the new credentials and before the Keychain changes. The reset stops the sync, the backfill, the read-state routine, and the extracted-content fetch, and waits for them. It disarms the read-push timer. It waits for a running read push and does not cancel it. It pauses classification and waits for the running classification task. Each main window then clears its article selection and its optimistic reads, because a live entry model must not outlive its row. The reset then deletes all feeds and entries, and clears `lastSyncDate`, the entry coverage cursor, the read queue, the unread queue, and the quit record of unwritten window reads. After the delete, each main window refreshes its article list. Until the list refreshes, a click on a row of a deleted entry selects nothing, and the read-state toggle of its context menu does nothing. Folders and categories stay. The read queue never takes a window read that was recorded before the switch, or the result of a Mark All as Read that started before the switch. Classification restarts after the reset, also after a failed reset. A failed delete keeps the previous account signed in with its data. The optimistic reads of the windows are then lost, so those articles show as unread again, and a running Mark All as Read drops its result. A failed Keychain delete after the reset keeps the previous account signed in with no local data, and the next sync fetches its full retention window. The new account then syncs the full retention window. A save with the same username, for example a password change, resets nothing. A save with another username in the `.awaitingStart` phase also resets the previous account. A save from the unreadable phase resets nothing, because Feeder does not know the previous username. Launches with an in-memory store never reach the Keychain. The iPhone keeps its own items: the owner enters the Feedbin account on each device. On the iPhone, each item that Feeder adds has the accessibility `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: the item is readable after the first unlock since the restart, and it does not migrate to another device, also not through a backup. The iPhone reads no item while protected data is unavailable (§ 9 → iPhone protected data). On the Mac, the add sets no accessibility attribute. A read, a probe, and a delete match an item of either accessibility.

---

## 9. Background & lifecycle

- **Allowed background work:** in-process background actors (`DataWriter`, `FeedbinClient`); periodic Feedbin sync via a cancellable `Task.sleep(for:)` loop; the read push after a short, bounded delay; the read-state routine when the app becomes active; classification batches that are cancellable and yield cooperatively; on the iPhone, one app refresh task that runs the read-state routine (iPhone background refresh below). All background work stops when the app quits. The Mac has no background task.
- **iPhone scene:** `ForegroundSession` owns the Feedbin work and the classification of the iPhone scene. When the scene becomes active, it starts the read-state routine, and then it starts the periodic sync when the account is signed in and no periodic sync runs; the first sync waits for the routine. A sign-in while the scene is active starts the periodic sync; Start Reading at the end of the setup is a sign-in. Without a signed-in account, also in the `.awaitingStart` phase of the setup (§ 8), the session starts no read-state routine, no sync, and no classification, and submits no background refresh request. Each start of the periodic sync reads the interval of the Sync Schedule setting. An inactive scene, for example during an incoming call or with the app switcher open, keeps every task. When the app goes to the background, the session stops the periodic sync, cancels a sync that Try Again or Sign In Again started, and cancels the read-state routine. For a signed-in account, it then submits a background refresh request. Pull to refresh runs the read-state routine; during a sync it does nothing more, because the sync pushes and pulls the read state. When the scene is not active, the reading stack writes the read overlay to the store. When the account gate removes the reading stack, the stack writes the read overlay to the store and releases it, as a closed Mac window does. At each start of the periodic sync, the reading stack runs the retention purge: it deletes the entries older than the 30-day ceiling (`maxRetentionAge`), except the open article. The deleted entries join the guard of the entries that an account switch deleted, so a row that still shows one opens nothing, and the article lists refresh. The guard covers the deleted entries only after the purge returns: a tap while the purge runs can still open an article that the purge deletes, and that article then closes. The read intents are already in the queue, so a push at suspension is not necessary, and an app that iOS ends while it is suspended loses no intent: the next activation or background refresh pushes the queue, and the next launch writes the queued reads to the store.
- **iPhone classification:** classification never runs in the background. When the scene becomes active with a signed-in account, `ForegroundSession` starts the classification loop; a loop that runs keeps its state, as at a Mac activation. A sign-in while the scene is active starts the loop too. When the app goes to the background, the session stops every classification task, also a Sync or Reclassify All run, and no entry point starts a task until the scene is active again. The stopped drain records no skip and no strike, and the banner stays. The next activation first waits for the rest of the loop wait that the stop cancelled, so a blocked or transient stop keeps its wait (§ 2 → Cloud classification). A self-healing Apple Foundation Models stop, and a provider, model, key, or category change in the background, end that wait. The kept wait has three known gaps. The transient backoff starts again at 10 s after each return to the foreground. A request-retry wait inside a batch is not kept. A stop between an abort and the report of its wait leaves no deadline, so the next activation sends at once.
- **iPhone background refresh:** with the scene modifier `.backgroundTask(.appRefresh("com.calmdonut.feeder.ios.refresh"))`, SwiftUI runs `BackgroundRefresh.run()` when the system launches or wakes the app for the app refresh task. SwiftUI completes the task when the action returns and cancels the action when the time expires, so Feeder has no completion call and no expiration handler of its own. `FeederiOS/Info.plist` holds `UIBackgroundModes` (`fetch`) and the task identifier in `BGTaskSchedulerPermittedIdentifiers`. A run checks protected data, opens the store, runs the bootstrap, reads the account, and then runs the read-state routine. It starts no sync, no periodic sync, no backfill, no extracted-content fetch, and no classification. A run submits the request for the next run, with the earliest start 15 minutes later; a new request replaces the pending one, and iOS decides when the task runs. The task has no delivery deadline. With a signed-in account, the run submits before the routine starts. A run that ends before the account read submits at its end. A run whose account read finds no signed-in account, also after a failed Keychain read or in the `.awaitingStart` phase (§ 8), submits no request, as the background step does. The submit runs off the main thread, because the SDK forbids the main thread. The run waits for the end of the submit before it returns, because iOS can suspend the app after the return. An expiration ends the wait for the submit and the wait for the bootstrap at once. The bootstrap continues, because the scene shares it. An expiration does not end the Keychain read: the run returns, and submits, only after the read ends. This wait is not cancellable (#318). A launch in the background can have no scene phase: the run then sets the classification hold of the background step. The session owns the routine of the run, so an activation joins it and the background step cancels it. An expiration cancels the routine only in the background or with no scene phase, and the run then returns at once. An active or inactive scene keeps the routine at the expiration. A push that started still ends in its own task, and a push that iOS suspends first retires nothing, so its intents stay queued.
- **iPhone protected data:** the store, the `UserDefaults` queues, and the Feedbin account item become readable at the first unlock after a restart. Until then, the iPhone app opens no store and reads no Keychain item, because a failed store open would offer Start Over. `StoreLaunch` opens the store only when `UIApplication.isProtectedDataAvailable` is true, or, on a locked device, when the first byte of the store file reads. A store file that does not exist, or any failed read, counts as unavailable. The scene waits and opens the store when it shows or becomes active. A background refresh before the first unlock only submits the next request. The scene and the background refresh share one store open and one bootstrap for each launch. The launch reads the keep-days setting before this check, so the bootstrap computes the article cutoff again.
- **Read state:** `SyncEngine` stores each accepted read and unread intent in its `UserDefaults` queue before any push. One push starts a short, bounded delay after the first intent that no push covers yet; a later intent does not move that deadline. A push retires an ID only when Feedbin returns it as applied and the intent did not change during the request. While an unread-IDs pull is in flight, a retired ID stays queued until the pull applies, so a pulled list that predates the push cannot undo it. When the app becomes active, `refreshReadState()` pushes the queues, pulls the unread IDs, and applies them with `DataWriter.updateReadState`. Every platform and trigger uses this entry point. A call during a routine joins it. A routine that is cancelled before its apply does not apply its pull, so a call after a cancel starts a new routine. The new routine waits for the end of the cancelled routine, and then pushes and pulls. The periodic sync also pushes and pulls. A pull keeps the stored state of a read that a window shows but did not write yet, so its row stays in the list. Correctness does not depend on a push at quit: the next activation, sync, background refresh, or launch pushes the queue. At quit, `FeederAppDelegate` records the window reads that no flush wrote, and the next launch writes them to the store.
- **Forbidden background work:** launch agents, daemons, login items, or any execution outside the app's lifetime; polling loops that cannot be cancelled; background work that blocks or contends with the MainActor (§4).

---

## 10. Time & timezones

UTC everywhere internally, converted only at the boundary (§ 15 → Time). Concrete mechanics:

- **Internal representation:** all timestamps in logic, SwiftData persistence, caches, and logs are `Date` instants. Canonical timeline ordering (`VISION.md → Core Principles`) sorts on `Date`, never on formatted strings.
- **Boundary conversion:** inbound Feedbin timestamps parse to `Date` immediately (`ISO8601DateFormatter`, GMT by default); user-facing values convert at the last moment via `Text(date, format:)` / `.formatted(...)` or a `DateFormatter` / `Calendar` with an explicit `timeZone`.
- **Banned:** storing or computing with calendar components or local-time strings in logic; manual UTC-offset arithmetic; `DateFormatter` / `Calendar` without an explicit `timeZone` outside the display boundary. *Documented exception:* the pre-computed display-string field `formattedPublishedTime` (§5) is an Intentional Divergence (§14) — it is a display artifact, never an input to logic or ordering.
- **Tests:** inject a fixed `Date` rather than reading `Date.now`; no timezone-dependent assertions. A test reads the clock only for code that reads the clock itself and takes no `now` input, such as `articleCutoffDate()`. No assertion then depends on the local day. An instant that must stay newer than a cutoff that the code computes from the clock is at least five seconds newer than the test's cutoff.

---

## 11. Design guidelines & UX thresholds

- **Design authority:** Apple Human Interface Guidelines (macOS). The app must look and feel like Apple built it — no custom design language.
  - Standard SwiftUI components (`List`, `NavigationSplitView`, `Table`, `Form`, `Toggle`, …); no custom controls when Apple provides an equivalent.
  - System colors (`Color.primary`, `Color.secondary`, `.background`) and system fonts (`.body`, `.headline`, `.caption`); dark mode honoured.
  - Text in a selectable `List` row uses a hierarchical style (`.primary`, `.secondary`, `.tertiary`). A fixed color such as `Color(nsColor: .secondaryLabelColor)` does not adapt to the emphasized selection.
  - Target the newest macOS APIs. No private API calls. No third-party UI frameworks.
- **Keyboard (first-class, `VISION.md → Core Principles`):** every core action has a shortcut, discoverable in menus; focus behavior predictable and consistent; sidebar ↔ article list ↔ detail pane fully keyboard-navigable; the app is operable without a mouse.
- **Readability:** good contrast at all times; comfortable body-text sizes for long sessions; clear information hierarchy at a glance; premium / calm / harmonious — reduce noise, not information.
- **Accessibility:** VoiceOver labels/hints, Dynamic Type, Reduced Motion respected on every surface.
- **Documented thresholds to exercise at the threshold** (HIG-documented limits are exactly where bugs sit; testing below them is a false pass — the preview matrix must include the threshold case):
  - Alert / `confirmationDialog` button count — at most three buttons (HIG → Alerts → Content). Use a sheet with a picker for more choices.
  - `Picker` style — a `.radioGroup` holds two to five options. Use `.menu`, a pop-up button, for more than about five options (HIG → Toggles → Radio buttons).
  - Sheet size — HIG → Sheets gives no width limits. Use a reasonable default size that fits the content. Support resizing when people need to expand the content (HIG → Sheets → macOS).
  - `NavigationSplitView` sidebar nesting depth — at most two levels of hierarchy (HIG → Sidebars → Best practices).
  - Reference shape: the `Recategorize Sheet — Large N` preview in `CategoryEditSheet.swift` (22 targets).

---

## 12. Best practices source

`architect` and `ux-guardian` fetch Apple's current best practices and Human Interface Guidelines via the `ctx7` tool (see `~/.claude/rules/context7.md`) before every design and review pass, and cite the doc / HIG section in their reports. Topics include: Swift Concurrency, SwiftData `@ModelActor` and schema migration, Observation framework, `NavigationSplitView`, keyboard navigation patterns, accessibility, focus management, Dynamic Type.

Training-data memory is not an acceptable source for API syntax or HIG specifics.

---

## 13. Code conventions (Swift specifics)

Universal conventions (value types, immutability, composition, comments, dead code) live in § 15 → Code conventions. Feeder pins these Swift specifics on top:

### Change discipline

- **DRY:** if logic is similar to existing code, refactor to reuse — never copy-paste.
- **Single-purpose functions:** split when a function grows past one responsibility.
- **Minimal-scoped changes:** change only what the task needs; no unrelated refactors mixed into a fix.
- **Migrate on contact:** when touching code that uses a §7-prohibited pattern, migrate it as part of the change. Do not introduce files with legacy patterns "to be fixed later". Build stays clean after every commit.

### File organization

- **Models (`@Model`):** properties → relationships → classification fields → `init()`.
- **Actors / classes:** static properties (logger) → instance properties → init → methods by purpose.
- **Views:** `@Environment` / `@Binding` → `@State` → `@Query` → `var body` → helper views → `#Preview`.
- **DTOs:** properties only, marked `nonisolated` + `Sendable`.
- Use `// MARK: - Section Name` to separate logical concerns.

### Naming

- All identifiers in English; descriptive, intention-revealing names.
- Booleans in predicate form — `isRead`, `isClassified`, `isTopLevel`.
- Functions with a descriptive verb prefix — `persist`, `fetch`, `apply`, `detect`, `strip`.

### Formatting

Mechanical formatting is enforced by `swift-format` (§2). Beyond it: blank line between methods and between MARK sections; no blank lines between grouped property declarations.

Comment rules live in § 15 → Comments. Swift specifics on top: doc comments use `///` (`swift-format` `UseTripleSlashForDocumentationComments`); `// MARK:` lines are navigation, not prose, and sit outside the 5-line comment budget. Keep `.swift-format` `AllPublicDeclarationsHaveDocumentation` **off** — it mandates a doc comment on every public declaration, which is the mandate the comment policy removed.

### Access control

- Default: implicit `internal` (no keyword); `private` for implementation details.
- `nonisolated` on helpers and DTOs crossing actor boundaries.

### Error handling

- Shorthand unwrapping preferred: `guard let entry else { return }`.
- `if let` only when the unwrapped value is used in the immediately following block.
- `throws` for data operations that can fail; typed throws when the error domain is known: `func fetchEntries() throws(FeedbinError) -> [EntryDTO]`.

### Collections

- `Dictionary(uniqueKeysWithValues:)`, `Dictionary(grouping:by:)` over manual loops.
- `map` / `filter` / `compactMap` over `for` loops for pure transformations.
- `stride(from:to:by:)` for batching; `lazy` for chained operations to avoid intermediate allocations.

### Mandatory async patterns

```swift
// Periodic work — owned, cancellable:
private var periodicTask: Task<Void, Never>?

func startPeriodicWork(interval: TimeInterval) {
  periodicTask?.cancel()
  periodicTask = Task {
    while !Task.isCancelled {
      await doWork()
      try? await Task.sleep(for: .seconds(interval))
    }
  }
}

// UI-triggered async:
Button("Sync") {
  Task { await syncEngine.sync() }
}
```

---

## 14. Intentional Divergences

A divergence requires a measurement-backed reason, a clear benefit, and an isolated exception. Document it here when you take it. A divergence from `VISION.md` needs the product owner.

This table is also the exception record of `DOCTRINE.md → Exceptions`. A new entry states the scope, the reason and consequences, the compensating evidence, the responsible lead, the approving independent reviewer, and the reassessment condition. The implementer never approves its own exception.

| Date | Rule | Divergence | Reason |
| ---- | ---- | ---------- | ------ |
| 2026-05-14 | MainActor must not perform synchronous IO (§ 15 → Responsiveness & resource budget) | `SyncEngine.lastSyncDate`, `entryCoverageCursor`, `pendingReadIDsToSync`, `pendingUnreadIDsToSync`, and `unflushedReadIDs` accessors keep synchronous `UserDefaults` reads/writes on MainActor. Each accepted read or unread intent (the open of an unread article, a mark as read or unread, Mark All as Read) reads both read-state queues once and writes each changed queue once. A push request that retires IDs writes its queue once. Only `sync()` reads and writes `entryCoverageCursor`: two reads and one write per sync. This includes the `unflushedReadIDs` write in `FeederAppDelegate.applicationWillTerminate(_:)` and the queue reads in `SyncEngine.applyQueuedReads()` at launch. | Reads and writes occur at human-event frequency (an article open, a mark, sync completion, app quit, app launch) and are `CFPreferences`-cached in-process. The cost of one accepted intent is linear in the queue length. Measured 2026-12-01 in the Debug unit-test host, the median is 0.2 ms with an empty queue, 0.6 ms with 1,000 queued IDs, 4.3 ms with 10,000, and 22.9 ms with 30,000; the last value exceeds the 8.3 ms frame budget. While Feedbin is reachable, a push retires the read queue within seconds, because Feedbin applies every read ID that it receives. The unread queue keeps an ID that Feedbin does not apply. No check bounds the queue length; the `read-intent-queue` signpost (§ 4) attributes the cost in an owner trace. Wrapping in an actor adds Task-hop latency on the very path it would protect and forces `ContentView` mark-read handlers to become async. The quit write must be synchronous: the process exits when `applicationWillTerminate(_:)` returns, so a Task or an actor hop that the method starts can be lost. Revisit if Instruments shows MainActor hang attributable to these accessors, if call frequency rises (e.g., per-scroll persistence), or if the read queue often holds more than 1,000 IDs. Responsible lead: the #351 delivery lead. Approver: the independent reviewer of the #351 M2 PR. |
| 2026-05-15 | Evidence over opinion (`VISION.md → Core Principles`) | `ClassificationEngine` heuristics — `applyConfidenceGate` (threshold 0.3), `keywordMatchConfidence` weights (title 0.8 / body 0.4), `keywordOverrideThreshold` (0.8), and language-gating — ship as calibrated values without precision/recall measurement. | MVP has one user (the developer); synthetic 30-fixture evals lack statistical power (95% CI ±10–15%) and risk confirmation bias when written by the same person tuning the gates. `VISION.md → Success Definition` frames classification correctness as human-verifiable, not benchmark-driven. Revisit when: (a) real user base produces a labeled-by-third-party corpus of ≥100 entries per major category, OR (b) production evidence shows user-facing miscategorisation > 10%. |
| 2026-05-19 | Persistence shape — "Never write migrations" (lifted) | Previous rule was: bump `currentSchemaVersion`, let the store auto-reset on mismatch. This was always destructive — folders, categories, classifications, and feeds were wiped on every schema bump even though articles re-sync from Feedbin. Lifted in favour of SwiftData `VersionedSchema` + `SchemaMigrationPlan` (`FeederSchemaV1` + `FeederMigrationPlan`). User data is now durable across schema changes per `VISION.md → Core Principles` (every ingested article keeps its category assignment). | Revisit only if the migration framework itself becomes a maintenance burden disproportionate to the value of preserved user data. |
| 2026-07-07 | Time (§ 15 → Time, §10) | `DataWriter` persists `formattedPublishedTime` — a display-formatted local-time string pre-computed at write time. | Render-time date formatting is banned on the hot path (§0, §4: no Calendar work in `body`); the field exists precisely to keep that work off the frame. It is a display artifact only — ordering and logic always use the `Date` instant. Staleness after a timezone change is bounded: the field recomputes on the next write and in every custom migration stage (§5). Revisit if timezone-change staleness becomes user-visible, or if profiling shows render-time formatting fits the frame budget. |
| 2026-07-08 | §0/§5 single writer-context (multiple `ModelContext` per container) | `DataReader` runs a SECOND **read-only** `ModelContext` on the SAME app container as `DataWriter` + the SwiftUI main context — the supported SwiftData multi-context pattern (one coordinator serialises store access; a concurrent op briefly blocks, never throws). Reads decouple onto their own actor to end the panel-2 spinner starvation. | A SEPARATE reader container on the same store URL was evaluated and REJECTED — its coordinator mints `PersistentIdentifier`s that do NOT resolve via `model(for:)` in the app container (hard crash on the selection path). The Core Data `NSException` seen with a shared context was a TEST-PARALLELISM artifact (dozens of concurrent containers/coordinators in the parallel test target), NOT a production hazard: an isolated 1+1 production-shape stress test (`DataReaderConcurrencyTests`, clean under Thread Sanitizer) proves it. The gate caps that test-only concurrency by running the unit target SERIALLY — `make test` passes `-parallel-testing-enabled NO`. This is the load-bearing cap: `@Suite(.serialized)` only serialises WITHIN a suite (Apple's docs: "This trait doesn't affect the execution of a test relative to its peers or to unrelated tests."), so it does NOT stop the many container-creating suites running in parallel with each other; the reader-using suites keep the trait only for intra-suite ordering and single-suite Xcode (Cmd-U) runs. Revisit if Apple ships first-party read-replica support, or if a SwiftData release makes cross-container `PersistentIdentifier` resolution reliable (a separate reader container could then further decouple store access). |
| 2026-07-13 | §7 GCD ban (`DispatchQueue` / GCD → `Task` / actors) | `BackgroundSerialModelExecutor` (a custom `SerialModelExecutor` shared by `DataReader` AND `DataWriter`, one instance — one queue — per actor) backs each actor's serial executor with a dedicated background `DispatchQueue` (SE-0392 custom actor executor; `enqueue` → `UnownedJob.runSynchronously(on:)`). | `DefaultSerialModelExecutor` guarantees only SERIALISED context access, NOT off-main execution — Instruments per-thread attribution proved `DataReader`'s reads ran on the MAIN thread (18.85 s main vs 0.99 s background; issue #135), the felt category-nav lag; `DataWriter` shared the identical code shape and defect (issue #159). SE-0392 custom actor executors REQUIRE a `SerialExecutor`; a background `DispatchQueue` (which the actor never touches directly) is the stdlib primitive for a dedicated off-main serial context, and no pure-`Task` primitive binds a serial actor executor to a fixed `ModelContext`. This is an ACTOR EXECUTOR, not app-level GCD scheduling — the §7 ban targets ad-hoc `DispatchQueue.async` concurrency, which this is not. `DispatchSerialQueue` vends no public `asUnownedSerialExecutor()` in the macOS 26 SDK, hence the wrap-a-`DispatchQueue` form. A `dispatchPrecondition(.notOnQueue(.main))` at the top of every `DataReader` fetch and every `DataWriter` fetch/write fails loudly if a regression returns them to main. The two actors NEVER share one executor instance — that would re-serialise reads behind writes and reintroduce the panel-2 starvation. Revisit if SwiftData ships a first-party off-main model-actor executor. |
| 2026-09-17 | Undocumented behaviour / public API only (§ 15 → Reject changes, § 7) | `SplitViewAutosaveReset` removes every `UserDefaults.standard` key prefixed `NSSplitView Subview Frames` in `FeederApp.newMainWindowContent`, before the split view of each new main window exists (launch, Dock reopen, Window → Feeder); Feeder persists both leading column widths itself (`ColumnWidthSetting`, `ColumnWidthRecorder`). | On macOS 27 the `NavigationSplitView` bridge autosaves the content frame with `x = sidebar width` and restores `width − x` (five-launch log, issue #170: stored 586 → restored `ideal` 586 → settled 348 = 586 − 238; a value below the column minimum lands at the ~200-pt default), overriding the launch `ideal` ~0.5 s after creation; a late `ideal` change is ignored, `min = max` is honoured (headless spike). AppKit `autosaveName` is documented, the key NAME is not. Fails safe: a renamed key makes the removal a no-op and the recorder's launch-layout skip protects the stored widths (the settled log line then shows `skippedLaunchLayout`). FB pending (owner files). Revisit: remove when the Feedback resolves or a macOS release restores the content frame correctly (verify with a diagnostic build that logs the autosave frames). A removal at launch only is not enough: AppKit writes the key again during the session, and a window that reopens in the same process restored `width − x` (owner log 2026-10-22, issue #319: stored 494 → settled 216 = 494 − 278; stored 508 → settled 230.5). |
| 2026-10-02 | Undocumented behaviour / public API only (§ 15 → Reject changes, § 7) | `ScrollAnchorKeeper` depends on four undocumented facts of the `List` bridge. `List` is an `NSTableView` in an `NSScrollView`. Each section header is one table row. The section header floats (`floatsGroupRows`), and its floating copy sits outside the clip view. The table posts `NSView.frameDidChangeNotification` when it applies a row update, before the frame is drawn. Immediately before `EntryListView.apply` assigns new sections, the keeper records the top on-screen data rows. When the table or a recorded row view posts the notification, the keeper scrolls the `NSClipView`, so the first surviving row keeps its offset from the top edge. When Tab moves focus into the article list, the keeper reads the same table geometry to pick a row on screen (`EntryListTabSelection`); the floating header is taken as tall as table row 0, which is a section header; a table that does not match the section layout gives no row, and Tab then moves focus only. A probe view in each section header gives the scroll view through `enclosingScrollView` or, for the floating copy, through the first `NSScrollView` in its superview chain. There is no window search. | Measured 2026-10-02 on macOS 27.0.1 (spikes for issue #265). The `List` keeps the clip origin when rows land above the visible rows, so the content moves down by the inserted height, also at the top. `.defaultScrollAnchor(.bottom, for: .sizeChanges)` gave identical readings, `.scrollPosition(id:anchor:)` never wrote an id, and `onScrollTargetVisibilityChange` never fired on `List`. Rows that were never on screen use an estimated height (106.65 pt against a 109-pt row), so the keeper reads the table geometry after the update and never uses row arithmetic. With the keeper, no drawn frame showed a moved anchor row (0.00 pt in every case). Benefit: a background refresh does not move the rows that the user reads. Isolation: one keeper per article list. Only a refresh apply that changes the rows above the anchor arms it, for one update, and an arm ends at the next display pass at the latest: the keeper arms only when its probe is in the window of the list. The keeper fails safe to the native behaviour in these cases: no section header floats, so no probe resolves a scroll view; no probe is in the window of the list; the table row count does not match the section layout, also after two applies before one display cycle; no on-screen row survives; or a scroll happens that the keeper cannot attribute. Revisit: remove the keeper when a macOS release documents content anchoring for `List`, or when an owner trace shows `scroll-anchor` compensate intervals with `delta=0`. |
| 2026-10-21 | Undocumented behaviour / public API only (§ 15 → Reject changes, § 7) | After a failed save, `DataWriter.commit()` calls `ModelContext.rollback()` and then runs one `fetchCount` on `Folder`. | Measured 2026-10-21 on macOS 27.0.1 with a forced SQLite error on an on-disk store (`DataWriterSaveFailureTests`). Apple documents that `rollback()` restores changed models to their committed state. After `rollback()` alone, `hasChanges` was `false`, but the changed `Entry` kept its new value, and the next unrelated save wrote the value to the store. Any fetch after `rollback()` prevented the leak: a fetch of the changed models, a fetch of other model types only, or one `fetchCount` on `Folder`. Reading the identifiers of the changed models, or `processPendingChanges()`, did not prevent it. The cause is unknown. `transaction(block:)` documents no rollback, and after a failed save inside it the pending reassignment and delete stayed and the next save committed them; `DataWriter` therefore uses no `transaction(block:)`. Benefit: a failed write never leaks into a later save. Isolation: the failure path of `commit()` only. A failed fetch is logged and leaves the context as `rollback()` left it. Responsible lead: the #278 delivery lead. Approver: the independent reviewer of the #278 PR. Revisit: remove the fetch when `DataWriterSaveFailureTests` passes with a failure path that only calls `rollback()`. |

---

## 15. Engineering rules

These rules apply `DOCTRINE.md` P2–P8 to Feeder for every host. The sections above pin the concrete technology. Treat every rule as MUST unless marked otherwise.

### Mission

Build the product in `VISION.md` on this stack: idiomatic (platform standard library and first-party frameworks first; prefer newer platform features over older ones); responsive under failure and load; strictly typed and concurrency-safe in the strictest mode (§ 1), no new warnings, no data races; resource-conscious within the budgets (§ 4); privacy-respecting (collect only what's needed; no silent telemetry or third-party analytics); easy to evolve (no custom app frameworks, no architecture astronautics).

### Product guardrails

Before accepting any feature, run `VISION.md → Decision Filter`. If any answer is "no", reject it, record the rejection in the PR (or the issue if no PR yet), and propose the smallest alternative that passes. Read the filter dynamically; never silently violate `VISION.md`.

### Architecture

Keep the layered shape in § 0: **interface** (SwiftUI views, the outward surface), **domain** (pure transforms, state machines, business rules; no framework imports), **infrastructure** (network, storage, external systems, reached only through narrow interfaces). Domain code is pure and testable.

Right-size state ownership — no controller / service per trivial unit:

- local state → a primitive owned by that surface;
- shared stateful surface → one state owner;
- shared mutable non-UI state → a thread-safe primitive;
- app-wide dependency → explicit injection;
- durable data → the persistence layer (§ 5).

Name owners by responsibility, not mechanical suffix. Model phases as tagged unions, not parallel booleans.

### Concurrency

Strictest async-safety mode (§ 1), no new warnings. Isolate critical-path state explicitly. Shared mutable non-UI state lives behind a thread-safe primitive; services expose async methods or streams. Prefer structured concurrency; use detached work only when it must outlive its caller, with a why comment. **Cancellation is mandatory** — work stops when its surface goes away. Types crossing concurrency boundaries are thread-safe; never pass mutable reference graphs across them. The critical path never blocks on async work. Escape hatches are a last resort, each needing an inline justification naming the underlying-API constraint; § 7 lists the banned ones.

### Responsiveness & resource budget

On the critical execution path (§ 0): keep synchronous work within the budget; run anything slower off-path with a placeholder, last-known-good value, stream, or pagination; give every external call a timeout and graceful fallback; render large collections lazily with stable ids; load assets via async loader or thread-safe cache; do no expensive work in code that runs on every event — cache derived results; never make navigation or input wait on I/O. Prefer continuity over blankness. Back a hot-path change with the evidence in § 4. Pause background work when the surface is inactive.

### States handled

Every visible surface handles the states that `VISION.md` and § 0 declare. Previews and fixtures exercise each applicable state.

### Time

Treat time like any other external input: work in one absolute reference (UTC) everywhere internally — logic, domain values, persistence, caches, and logs — and convert to or from a zoned/local representation only at the boundary (normalise inbound values on parse; convert outbound values when rendering a user-facing value). Nothing between the edges holds local time. Never hand-roll timezone-offset arithmetic. Instants crossing a persistence or wire boundary are serialised in UTC. § 10 pins the concrete types and calls.

### Side effects

- **External systems / networking** — through the clients in § 2; request building, decoding, retries, backoff live in the service layer, never inline in the interface. Wrap every side-effecting system behind a service with explicit degraded phases; start work when needed, stop when not; request the narrowest permission scope.
- **Persistence** — only the shape in § 5; never persist data the product doesn't require; handle decode/migration failures gracefully.
- **Caching** — framework-native where available; long-lived caches behind a thread-safe primitive; never cache PII or tokens beyond their lifetime.
- **Background work** — only what § 9 allows.

### Privacy & security

Maintain the platform's privacy declaration accurately. Never log PII or sensitive derived values — use the redaction in § 8; release builds must not leak. No silent telemetry or third-party analytics. Encrypted transport only. Secrets stay out of the repo (Keychain / ignored files).

### Testing

Use the framework in § 2; tests run clean in the strictest mode. Test pure domain code first (transforms, transitions, edge cases). Test the state owner that drives a surface, not the surface, using a fake/in-memory service boundary and asserting the timeline. Prefer interface-backed services with live/preview/fake implementations over heavyweight mocking. § 3 → Testing strategy is the concrete rule.

### Code conventions

Value types and immutable bindings by default; reference types/mutation only when identity or shared mutation is needed. Composition over inheritance; small purpose-driven types; files named for their primary type. No unsafe unwraps/coercions outside tests; no broad type erasure without a measured benefit; no global mutable state or singletons unless an API requires one. Delete dead code; comment per **Comments** below. No debug output in shipped code — use the logger in § 8. Run `$FORMAT_CMD` before committing. § 13 pins the Swift specifics.

### Comments

A comment earns its place by stating a **constraint a reader would otherwise break** — units, ownership, failure behaviour, an actor or thread requirement, what a caller must not do. It does not describe the code. Default to none: code that needs explaining is a naming or structure defect, so fix the code first. Doc-comment an exported symbol only when the name and the signature leave a contract unstated.

The list below is the rule. The budget is a smell that points at it: a comment runs to at most 5 lines. Past that the content is usually rationale, not a constraint — move it to the issue, the PR, or this file, and leave a pointer. A comment carrying two distinct constraints splits into two comments; it is not cut to fit. A comment over 5 lines that holds only constraints stays, and the reviewer says so. Never cut a contract to reach a number.

Never write:

- **History.** What the code used to be, what a fix changed, what a design replaced, what a measurement was. The commit, the PR, and the issue hold that record. A comment describes the present only.
- **Rationale and rejected alternatives.** Why an option lost, notes from a design session, measured numbers. These go to the issue, the PR, or § 14.
- **A reference that does not resolve inside the repository.** Delete every issue number, PR number, and commit reference from the comment: it must still read correctly. A bare `#170` or "the previous shape" is not a reference; a named `STACK.md` section is.
- **The same explanation twice** — in a type doc and again at the call site, or in the source and again in a `STACK.md` section. Name the section instead of restating it.
- **Anything answering the current task or its author.** Tell the user instead.
- **A line number, a file offset, or a count of things elsewhere** — a later edit invalidates it silently.

Write for a reader who has this file and nothing else: no issue, no chat, no external schema. Read each comment back cold, as a standalone sentence — an unclear referent is a defect even when the content is right. Do this while writing: a later pruning pass tests redundancy, not clarity. A note about an implementation choice sits at the line that makes it, not in the doc comment.

Keep an existing comment unless the change makes it wrong. A comment that breaks this policy is already wrong: prune it when you touch that code.

### Dependencies

Default to no — especially for what the platform already solves. A genuinely needed one uses the package manager in § 1, compiles clean in the strictest mode, and is added to § 6 with rationale, approver, and date.

### Reject changes that…

violate a decision-filter question or add a `VISION.md → Non-Goals` feature; add a competing framework or boilerplate where a smaller owner suffices; put heavy work on the critical path or in per-event code; couple the interface layer to network/storage/sensor internals; store or compute in local time (or hand-roll timezone-offset math) instead of UTC-internally with conversion only at the boundary; hide failure behind infinite spinners or use parallel booleans for a state machine; suppress warnings with escape hatches; spawn fire-and-forget async with no ownership or cancellation; add a dependency for what the platform solves or lower the minimum version in § 1; introduce debug output, stubs, or commented-out code, or log PII; narrate history, rationale, or an unresolvable issue/PR reference in a comment instead of the issue or the PR (Comments above); add singletons/DI containers without approval in this file; or break any § 7 rule.

### Definition of done

Responsive under slow network / denied permissions / degraded data / load; every applicable state handled; no heavy work on the critical path; every async path cancellation-safe; no new persisted/transmitted data violating `VISION.md` or this file, no PII in logs; tests cover new domain logic and run clean in the strictest mode; accessibility considered for user-facing surfaces; the full verification run green (§ 3 → Gates); privacy declarations and docs updated when relevant.

---

## 16. Release, recovery, and evidence

- **Release:** the owner builds and installs the app locally with `make install` after the owner merges the PR. `make install` writes the build output to `artifacts/local/logs/install-build.log` and prints the step lines and the log path. A failed build also prints the `error:` lines and the end of the log, and stops before the installed app changes. Feeder has no App Store, TestFlight, or notarised distribution. No merge triggers a deployment.
- **Signing:** `make install` signs the app with the team's Apple Development identity through automatic signing, as `make build` does. The designated requirement of the app names the bundle identifier and the signing certificate, not the build content, so it stays the same for each build. The access list of a Keychain item trusts this requirement. In a build with a new requirement, the first read of each stored item shows the Keychain access dialog once. The stored items are the Feedbin account and each saved API key. After "Always Allow", a later build with the same certificate keeps the access. A new certificate with another name changes the requirement, so the dialog shows again once for each item. Without the identity, `make install` stops before the build and does not replace the installed app.
- **Observe:** the owner uses the installed build daily. A slow or failing action follows § 4 → Owner trace.
- **Recover:** the owner checks out the previous merge commit on `main` and runs `make install` again. A schema change cannot roll back a migrated store (§ 5); a migration test in `FeederMigrationPlan` is the pre-merge evidence. A store that does not open stays in place, so the owner can quit and install another build. After Start Over, the old store files stay in the backup folder next to the store. To restore them, quit Feeder and replace the new store files with the three files from the backup folder.
- **Data:** `VISION.md → Persistence and Privacy Posture` declares the kinds of stored data. § 5 owns the stored fields, the migrations, and their limits.
- **Evidence matrix:** § 3 → Gates lists each check, its phase, and its runner. Pre-merge evidence is the `Pull Request Gate` run on the PR head (or its local fallback, `$VERIFY_CMD`), the triggered gates, and the independent review when `DOCTRINE.md → P9` requires one. Post-release evidence is the owner's use of the installed build; agents report it as pending.
- **Known gaps:** no automated check measures the § 4 budgets; no secret or dependency scanner runs, because Feeder has no third-party packages (§ 6) and keeps secrets in the Keychain (§ 8). GitHub does not enforce the Xcode Cloud gate: the repository has no required check, so the lead checks the gate before the hand-off. The cloud build uses the project build settings with ad-hoc signing, and the local `make` targets turn off the App Sandbox and the hardened runtime, so a test that depends on these settings can pass in one place and fail in the other.
