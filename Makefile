# Feeder — Build, Test & Lint
# Usage: make <target>
#   make lint       — check code style and the canonical project file
#   make lint-fix   — auto-fix code style and the project file
#   make build      — build for testing: the Mac app and the iPhone app
#   make test       — unit tests on the Mac and on the iOS Simulator (builds first)
#   make test-ui    — UI smoke tests (builds first)
#   make light      — fast check: lint + build, no tests
#   make test-all   — gate: lint + build + unit tests, then the verify: line
#   make clean      — remove derived data and artifacts

# /usr/bin/make is GNU Make 3.81, which ignores .SHELLFLAGS: start each recipe
# line that has a pipeline or a command substitution with `set -euo pipefail;`.
SHELL          := /bin/bash
.SHELLFLAGS    := -euo pipefail -c

PROJECT        ?= Feeder.xcodeproj
SCHEME         ?= Feeder
CONFIGURATION  ?= Debug
# A full clone builds in /tmp/FeederDerivedData, so a second full clone shares
# that folder. A linked worktree, or a copy without .git, builds in its own
# .build/DerivedData (STACK.md § 3 → Build folders). A linked worktree is also
# its own top level, so only its git dir tells it apart from a full clone.
ifeq ($(shell git rev-parse --show-toplevel 2>/dev/null),$(CURDIR))
ifneq ($(filter %/.git,$(shell git rev-parse --absolute-git-dir 2>/dev/null)),)
DERIVED_DATA   ?= /tmp/FeederDerivedData
endif
endif
DERIVED_DATA   ?= $(CURDIR)/.build/DerivedData
DESTINATION    ?= platform=macOS
UNIT_RESULT    ?= artifacts/local/xcresult/unit-tests.xcresult
IOS_UNIT_RESULT ?= artifacts/local/xcresult/unit-tests-ios.xcresult
UI_RESULT      ?= artifacts/local/xcresult/ui-smoke.xcresult
# Test selectors, separated by spaces. Select a Swift Testing suite as a whole
# (FeederTests/<Suite>, the type name): a single-test selector can match no test.
# The bundle name routes each selector: FeederTests runs on the Mac, and
# FeederiOSTests runs on the iOS Simulator.
UNIT_TEST      ?= FeederTests FeederiOSTests
UI_TEST        ?= FeederUITests
MAC_UNIT_TEST   = $(filter FeederTests FeederTests/%,$(UNIT_TEST))
IOS_UNIT_TEST   = $(filter FeederiOSTests FeederiOSTests/%,$(UNIT_TEST))
REPORT_DIR     ?= artifacts/local/test-reports

XCODEBUILD_FLAGS = \
	-project $(PROJECT) \
	-scheme $(SCHEME) \
	-configuration $(CONFIGURATION) \
	-derivedDataPath $(DERIVED_DATA) \
	-destination '$(DESTINATION)' \
	-allowProvisioningUpdates \
	ENABLE_APP_SANDBOX=NO \
	ENABLE_HARDENED_RUNTIME=NO

# The iPhone app builds for the iOS Simulator, which needs no provisioning
# profile, so these flags take no -allowProvisioningUpdates. The Mac sandbox and
# hardened-runtime settings do not apply to it. The build has no device; each
# test run clones its own device (STACK.md § 3 → Local services).
IOS_SCHEME      ?= FeederiOS
IOS_BUILD_DESTINATION ?= generic/platform=iOS Simulator
IOS_DEVICE_TYPE ?= com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro
IOS_RUNTIME     ?= com.apple.CoreSimulator.SimRuntime.iOS-27-2
IOS_RUNTIME_VERSION ?= 27.2
# A device keeps several CPU cores busy for minutes after its boot completes and
# delays utility-priority tasks, so classification timeline tests time out. A
# run waits until the processes of the device stay below IOS_QUIET_CPU_PERCENT
# for IOS_QUIET_SAMPLES samples, 5 s apart. A clone of a template that finished
# its first boot gets quiet sooner than a new device. All checkouts share the
# template; no run boots or removes it (STACK.md § 3 → Local services).
IOS_TEMPLATE_NAME := feeder-unit-tests-template-$(IOS_RUNTIME_VERSION)
IOS_QUIET_CPU_PERCENT ?= 100
IOS_QUIET_SAMPLES ?= 2
IOS_QUIET_TIMEOUT_SECONDS ?= 600
# One name for each checkout, so a run removes a device that an interrupted run
# of the same checkout left, and never a device of another checkout.
IOS_DEVICE_NAME := feeder-unit-tests-$(shell printf '%s' '$(CURDIR)' | shasum | cut -c1-12)
# ARCHS=arm64: a generic simulator destination also builds x86_64, which no
# supported Mac runs (STACK.md § 1).
XCODEBUILD_IOS_FLAGS = \
	-project $(PROJECT) \
	-scheme $(IOS_SCHEME) \
	-configuration $(CONFIGURATION) \
	-derivedDataPath $(DERIVED_DATA) \
	ARCHS=arm64

# $(require_ios_runtime) stops the recipe with the cause and the install
# command when the iOS Simulator runtime is missing.
require_ios_runtime = set -euo pipefail; \
	runtimes=$$(xcrun simctl list runtimes available) || \
		{ echo "error: CoreSimulator does not answer; run make outside a sandbox that blocks it" >&2; exit 1; }; \
	printf '%s\n' "$$runtimes" | awk -v id='$(IOS_RUNTIME)' '$$NF == id { found = 1 } END { exit !found }' || \
		{ echo "error: the iOS Simulator runtime $(IOS_RUNTIME) is not installed. Install it: xcodebuild -downloadPlatform iOS -buildVersion $(IOS_RUNTIME_VERSION)" >&2; exit 1; }

# $(define_wait_until_quiet) defines the shell function `wait_until_quiet
# <udid>`. It boots the device, waits for the boot, and then samples the summed
# CPU of the processes under the launchd_sim of the device until the device is
# quiet. A device with no process found counts as busy. It fails with the cause
# after IOS_QUIET_TIMEOUT_SECONDS.
define_wait_until_quiet = \
	device_cpu() { ps -A -o pid=,ppid=,%cpu=,command= | awk -v udid="$$1" ' \
		{ pid[NR] = $$1; ppid[NR] = $$2; cpu[NR] = $$3; root[NR] = ($$0 ~ /launchd_sim/ && index($$0, udid) > 0) } \
		END { for (i = 1; i <= NR; i++) if (root[i]) tree[pid[i]] = 1; \
			grown = 1; while (grown) { grown = 0; for (i = 1; i <= NR; i++) if (!(pid[i] in tree) && (ppid[i] in tree)) { tree[pid[i]] = 1; grown = 1 } }; \
			total = 0; count = 0; for (i = 1; i <= NR; i++) if (pid[i] in tree) { total += cpu[i]; count++ }; \
			printf "%d\n", (count > 0 ? total : 999999) }'; }; \
	wait_until_quiet() { \
		xcrun simctl bootstatus "$$1" -b >/dev/null; \
		start=$$(date +%s); quiet=0; \
		while [ "$$quiet" -lt $(IOS_QUIET_SAMPLES) ]; do \
			sleep 5; cpu=$$(device_cpu "$$1"); \
			if [ "$$cpu" -lt $(IOS_QUIET_CPU_PERCENT) ]; then quiet=$$((quiet + 1)); else quiet=0; fi; \
			if [ $$(( $$(date +%s) - start )) -ge $(IOS_QUIET_TIMEOUT_SECONDS) ]; then \
				echo "error: simulator device $$1 still uses $$cpu % CPU after $(IOS_QUIET_TIMEOUT_SECONDS) s; run again on an idle Mac" >&2; return 1; \
			fi; \
		done; \
		echo "==> simulator device $$1 quiet after $$(( $$(date +%s) - start )) s"; }

# NOTE: We deliberately let xcodebuild sign with the project's automatic
# `CODE_SIGN_STYLE = Automatic` + `DEVELOPMENT_TEAM` setting instead of passing
# `CODE_SIGNING_ALLOWED=NO`. macOS 26 tightened Gatekeeper so the XCTRunner
# bundle that `make test-ui` launches is killed by `syspolicyd` when it has no
# valid signature ("Gatekeeper policy blocked execution"). Leaving signing on
# lets the user's Apple Development identity validate the runner.

APP_NAME        ?= Feeder
INSTALL_DIR     ?= /Applications

.PHONY: lint lint-fix build install light test test-stress-tsan test-ui test-focus test-all clean artifacts help

help: ## Show this help
	@set -euo pipefail; grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-12s %s\n", $$1, $$2}'

# ---------------------------------------------------------------------------
# Lint
# ---------------------------------------------------------------------------

lint: ## Check code style (swift-format --strict) and the canonical project file
	@echo "==> swift-format lint"
	@xcrun swift-format lint --strict --recursive --parallel .
	@echo "==> xcprojformatter check"
	@set -euo pipefail; xcrun xcprojformatter --input $(PROJECT) | diff -u $(PROJECT)/project.xcproj - \
		|| { echo "error: $(PROJECT)/project.xcproj is not canonical: run make lint-fix" >&2; exit 1; }

lint-fix: ## Auto-fix code style (swift-format) and the project file (xcprojformatter)
	@echo "==> swift-format fix"
	@xcrun swift-format format --in-place --recursive --parallel .
	@echo "==> xcprojformatter fix"
	@xcrun xcprojformatter --update $(PROJECT)

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

build: ## Build for testing: the Mac app, the iPhone app, and their unit tests
	@echo "==> build-for-testing (macOS)"
	@mkdir -p $(DERIVED_DATA)
	xcodebuild build-for-testing $(XCODEBUILD_FLAGS)
	@echo "==> build-for-testing (iOS Simulator)"
	@$(require_ios_runtime)
	xcodebuild build-for-testing $(XCODEBUILD_IOS_FLAGS) -destination '$(IOS_BUILD_DESTINATION)'

# A Keychain access list trusts the designated requirement of the app. Automatic
# signing with the team's Apple Development identity keeps that requirement the
# same for each build. Without the identity, xcodebuild stops before it builds.
install: ## Build Release and install to /Applications
	@echo "==> build Release"
	xcodebuild build \
		-project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration Release \
		-derivedDataPath $(DERIVED_DATA) \
		-destination '$(DESTINATION)' \
		-allowProvisioningUpdates \
		ENABLE_APP_SANDBOX=NO \
		ENABLE_HARDENED_RUNTIME=NO
	@echo "==> install $(APP_NAME).app → $(INSTALL_DIR)"
	@rm -rf "$(INSTALL_DIR)/$(APP_NAME).app"
	@cp -R "$(DERIVED_DATA)/Build/Products/Release/$(APP_NAME).app" "$(INSTALL_DIR)/$(APP_NAME).app"
	@echo "==> done: $(INSTALL_DIR)/$(APP_NAME).app"

# The fast check of development (STACK.md § 3). It is not gate evidence.
light: lint build ## Fast check: lint + build, no tests

# ---------------------------------------------------------------------------
# Test
# ---------------------------------------------------------------------------

# $(call xcresult_field,<result bundle>,<key>) prints one top-level field of the
# bundle's test summary.
xcresult_field = xcrun xcresulttool get test-results summary --path '$(1)' --compact | plutil -extract $(2) raw -o - -

# $(call only_testing,<selectors>) gives each selector its own -only-testing
# argument. An empty list stops make: without an -only-testing argument,
# xcodebuild runs every test target of the scheme, UI tests included.
only_testing = $(addprefix -only-testing:,$(or $(strip $(1)),$(error The test selector list is empty; name at least one suite or method)))

# $(call require_passed_tests,<result bundle>,<selectors>) fails the run when
# fewer tests passed than there are selectors. The guard counts passed tests, so
# it proves that a selector matched a test only when the run has one selector,
# or when each selector names one test method.
require_passed_tests = set -euo pipefail; \
	passed=$$($(call xcresult_field,$(1),passedTests)); \
	[ "$$passed" -ge $(words $(2)) ] || \
	{ echo "error: $$passed tests passed, fewer than the number of selectors ($(words $(2))): $(strip $(2))" >&2; exit 1; }

# Check the selectors before the build starts. A selector without a known
# bundle name would run on no platform.
ifneq ($(filter test test-all,$(MAKECMDGOALS)),)
ifeq ($(strip $(UNIT_TEST)),)
$(error The test selector list is empty; name at least one suite or method)
endif
ifneq ($(strip $(filter-out FeederTests FeederTests/% FeederiOSTests FeederiOSTests/%,$(UNIT_TEST))),)
$(error Each UNIT_TEST selector starts with FeederTests (Mac) or FeederiOSTests (iOS Simulator): $(filter-out FeederTests FeederTests/% FeederiOSTests FeederiOSTests/%,$(UNIT_TEST)))
endif
endif

test: build ## Run unit tests; UNIT_TEST=FeederTests/<Suite> or FeederiOSTests/<Suite> runs one suite
	@mkdir -p $(dir $(UNIT_RESULT)) $(dir $(IOS_UNIT_RESULT))
	@rm -rf $(UNIT_RESULT) $(IOS_UNIT_RESULT)
	@# Keep the run serial: many SwiftData coordinators alive at once can abort
	@# the test host, and `@Suite(.serialized)` orders tests only inside one suite
	@# (STACK.md § 14).
	@# Keep the `TEST_RUNNER_` prefix: xcodebuild passes only prefixed variables
	@# to the test host. xcodebuild strips the prefix: the host reads
	@# `FEEDER_HEADLESS`. The headless host uses an in-memory store, reads no
	@# Keychain item, and starts no sync, so no consent prompt stops the run.
ifneq ($(strip $(MAC_UNIT_TEST)),)
	@echo "==> unit tests (macOS)"
	TEST_RUNNER_FEEDER_HEADLESS=1 xcodebuild test-without-building \
		$(XCODEBUILD_FLAGS) \
		-parallel-testing-enabled NO \
		-resultBundlePath $(UNIT_RESULT) \
		$(call only_testing,$(MAC_UNIT_TEST))
	@$(call require_passed_tests,$(UNIT_RESULT),$(MAC_UNIT_TEST))
endif
ifneq ($(strip $(IOS_UNIT_TEST)),)
	@echo "==> unit tests (iOS Simulator)"
	@# The run clones its own simulator device and deletes it at the end, also
	@# after a failure, so no other checkout and no later run shares its state.
	@# A device that an interrupted run of this checkout left goes first. The
	@# first run on a Mac makes the template; an interrupted make deletes it.
	@$(require_ios_runtime); \
	$(define_wait_until_quiet); \
	udids_named() { xcrun simctl list devices | sed -n "s/^ *$$1 (\([0-9A-F-]*\)) .*/\1/p"; }; \
	for stale in $$(udids_named '$(IOS_DEVICE_NAME)'); do \
		xcrun simctl shutdown "$$stale" >/dev/null 2>&1 || true; \
		xcrun simctl delete "$$stale"; \
	done; \
	template=$$(udids_named '$(IOS_TEMPLATE_NAME)' | head -n 1); \
	if [ -z "$$template" ]; then \
		echo "==> make the simulator template $(IOS_TEMPLATE_NAME), once for this Mac"; \
		draft=$$(xcrun simctl create '$(IOS_TEMPLATE_NAME)-draft' '$(IOS_DEVICE_TYPE)' '$(IOS_RUNTIME)'); \
		trap 'xcrun simctl shutdown "$$draft" >/dev/null 2>&1 || true; xcrun simctl delete "$$draft" || true' EXIT; \
		trap 'exit 130' INT TERM; \
		wait_until_quiet "$$draft"; \
		xcrun simctl shutdown "$$draft"; \
		xcrun simctl rename "$$draft" '$(IOS_TEMPLATE_NAME)'; \
		trap - EXIT INT TERM; \
		template=$$draft; \
	fi; \
	udid=$$(xcrun simctl clone "$$template" '$(IOS_DEVICE_NAME)'); \
	trap 'xcrun simctl shutdown "$$udid" >/dev/null 2>&1 || true; xcrun simctl delete "$$udid" || true' EXIT; \
	trap 'exit 130' INT TERM; \
	echo "==> boot simulator device $(IOS_DEVICE_NAME) ($$udid) and wait until it is quiet"; \
	wait_until_quiet "$$udid"; \
	TEST_RUNNER_FEEDER_HEADLESS=1 xcodebuild test-without-building \
		$(XCODEBUILD_IOS_FLAGS) \
		-destination "id=$$udid" \
		-parallel-testing-enabled NO \
		-resultBundlePath $(IOS_UNIT_RESULT) \
		$(call only_testing,$(IOS_UNIT_TEST))
	@$(call require_passed_tests,$(IOS_UNIT_RESULT),$(IOS_UNIT_TEST))
endif

# Thread Sanitizer run of the DataReader concurrency suite, the evidence for the
# shared-container topology (STACK.md § 14). The suite's stress test runs only
# here; the unit run skips it.
test-stress-tsan: ## Isolated Thread-Sanitizer run of the DataReader concurrency suite
	@mkdir -p $(DERIVED_DATA)
	@# Keep `xcodebuild test`: Thread Sanitizer is compiled in, so this target
	@# builds its own instrumented product and must not reuse `build`.
	@# Keep the `TEST_RUNNER_` prefix: only prefixed variables reach the test
	@# host. The headless host stays out of the Keychain and the app's store.
	@# Keep the suite selector: a single-test selector can match no test. As the
	@# only suite in the process, the `.serialized` suite runs one test at a time.
	TEST_RUNNER_FEEDER_HEADLESS=1 TEST_RUNNER_FEEDER_RUN_STRESS=1 xcodebuild test \
		$(XCODEBUILD_FLAGS) \
		-parallel-testing-enabled NO \
		-enableThreadSanitizer YES \
		-only-testing:FeederTests/DataReaderConcurrencyTests

test-ui: build ## Run UI tests; UI_TEST selects one or more suites or methods
	@echo "==> UI smoke tests"
	@mkdir -p $(dir $(UI_RESULT))
	@rm -rf $(UI_RESULT)
	FEEDER_UI_PRODUCTS_DIR="$(DERIVED_DATA)/Build/Products/$(CONFIGURATION)" \
		./Tools/UITestRunner/run_ui_tests.sh test-without-building \
		$(XCODEBUILD_FLAGS) \
		-resultBundlePath $(UI_RESULT) \
		$(call only_testing,$(UI_TEST))
	@$(call require_passed_tests,$(UI_RESULT),$(UI_TEST))

# The owner-run focus check (STACK.md § 3 → Gates).
test-focus: UI_TEST = FeederUITests/FeederUITests/testFocusFlows
test-focus: UI_RESULT = artifacts/local/xcresult/ui-focus.xcresult
test-focus: test-ui ## Owner-run focus check: the focus flows and the detail-pane VoiceOver label in one launch

# test-all is gate evidence (STACK.md § 3 → Gates), so it runs every unit test.
# RUN_START must stay `:=`, so make records HEAD and the tree state at parse
# time, before any recipe runs. Only this recipe prints the stamp; a sub-make
# would record its own start.
ifneq ($(filter test-all,$(MAKECMDGOALS)),)
ifneq ($(strip $(UNIT_TEST)),FeederTests FeederiOSTests)
$(error make test-all runs every unit test and refuses UNIT_TEST="$(UNIT_TEST)"; use make test for a selection)
endif
RUN_START      := $(shell git rev-parse --verify -q HEAD 2>/dev/null)$(if $(shell git --no-optional-locks status --porcelain --untracked-files=normal 2>/dev/null || echo error),+dirty)
endif

test-all: lint build test ## Gate: lint + build + unit tests on both platforms, then the verify: line
	@set -euo pipefail; \
	start='$(RUN_START)'; \
	head=$$(git rev-parse --verify -q HEAD 2>/dev/null || true); \
	changes=$$(git --no-optional-locks status --porcelain --untracked-files=normal 2>/dev/null || echo error); \
	if [ -z "$${start%+dirty}" ] || [ -z "$$head" ]; then \
		echo "error: the verify stamp needs a git HEAD" >&2; exit 1; \
	fi; \
	tree=dirty; \
	if [ "$$start" = "$$head" ] && [ -z "$$changes" ]; then tree=clean; fi; \
	result=$$($(call xcresult_field,$(UNIT_RESULT),result)); \
	tests=$$($(call xcresult_field,$(UNIT_RESULT),passedTests)); \
	ios_result=$$($(call xcresult_field,$(IOS_UNIT_RESULT),result)); \
	ios_tests=$$($(call xcresult_field,$(IOS_UNIT_RESULT),passedTests)); \
	echo "verify: head=$$head tree=$$tree result=$$result tests=$$tests ios_result=$$ios_result ios_tests=$$ios_tests"

# ---------------------------------------------------------------------------
# Artifacts
# ---------------------------------------------------------------------------

artifacts: ## Extract test results summary from xcresult bundles
	@mkdir -p $(REPORT_DIR)
	@echo "==> extracting test results summary"
	xcrun xcresulttool get test-results summary \
		--path $(UI_RESULT) \
		--compact > $(REPORT_DIR)/ui-smoke-summary.json
	@echo "==> done: $(REPORT_DIR)/ui-smoke-summary.json"

# ---------------------------------------------------------------------------
# Clean
# ---------------------------------------------------------------------------

clean: ## Remove derived data and test artifacts
	@echo "==> clean"
	rm -rf $(DERIVED_DATA)
	rm -rf artifacts/local
	@echo "==> done"
