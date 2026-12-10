@DOCTRINE.md
@VISION.md

# CLAUDE.md — operating contract for Claude Code

## Project authority

This project adopts `DOCTRINE.md`. The imports above load `DOCTRINE.md` and
`VISION.md`. Read `STACK.md` by section, not in full: §0, §3, §7, §8, and §13
before delivery work, and each other section that the task touches. For
review and release, also read §14 and §15. Read an ADR in `docs/adr/` only
when it affects the task. The issue or user request supplies the scope.

`VISION.md` owns product intent. `DOCTRINE.md` owns quality and authority.
`STACK.md` owns technology, commands, and evidence. This contract owns
Claude Code coordination and Git practice. Surface a contradiction; do not
silently choose the weaker rule.

## Delivery

Use `/project-manager` for end-to-end delivery. A question or an analysis
request does not start delivery. The agent that the owner's request started
is the lead. The lead implements the change with `/implement`. The lead may
give a slice to a contributor. Available roles are `lead-dev`, `consultant`,
and `qa-enforcer`. Use the Agent tool for a subagent. Do not start another
Claude CLI process to simulate a teammate.

## Cross-provider routing

The `project-manager` skill holds the routing block, which states the model
of each role. Implementation and consulting run on the build model. Code
review runs on the review model in a separate context. In T3 Code, the lead
starts a role of the other provider with `delegate_task`. Without T3 Code, a
stage that needs the other provider stays pending, and the lead gives the
owner a handoff. Never substitute a model unless the owner grants an
exception for the task. A delegated child loads the contract of its own
host, so the project keeps both `CLAUDE.md` and `AGENTS.md` and both host
trees.

## Verification and release

Use `$FORMAT_CMD`, `$LINT_CMD`, `$BUILD_CMD`, `$TEST_CMD`, and `$VERIFY_CMD`
from `STACK.md → Build & verify commands`. Never invent a successful
command. `DOCTRINE.md` Checks states who runs the full check. A review PASS
covers the reviewed version only. Before merge, confirm that the PR head,
the required checks, and any required review still match. Do not change
repository settings. Follow the release and recovery procedures in
`STACK.md`.

## Git

- Never commit or push to `main`.
- Use `feat|fix|chore|docs/<topic>` branches, lowercase and at most 50
  characters.
- Use an isolated worktree when requested or needed to protect concurrent
  work. Do not reset, stash, or overwrite another contributor's changes.
- Use Conventional Commits and explain why.
- End agent-authored commits with
  `Co-Authored-By: <agent display name> <noreply@anthropic.com>`.
- A feature-branch history rewrite uses `--force-with-lease`, never bare
  force.
- Merge with a merge commit, never squash. Delete the task branch after
  merge.
- Link a resolved issue with `Closes #<N>`. Partial delivery does not close
  the issue.

## Language and safeguards

Write repository and GitHub artifacts in English. Chat with the owner in
Finnish unless the owner says otherwise.

Prefix resource-heavy local commands with `nice -n 19`: builds, compilation,
test suites, and other CPU-, memory-, or I/O-intensive work. Child processes
inherit the priority. Do not use `taskpolicy -b` on macOS; it confines work
to efficiency cores. Never raise the priority of agent work.

Use the host's sandbox and approval controls. Never read secret files,
expose credentials, or recursively delete broad project paths. The reference
`.claude/settings.json` is optional. Merge it with existing settings; never
install it over them.

## Project-specific rules

### Owner reservations

These reservations narrow the doctrine defaults for every task:

- **Governance files:** edits to `VISION.md`, `DOCTRINE.md`, this file, or
  `AGENTS.md` need an explicit owner request.
- **Repository settings:** `gh api` calls that change repository settings need
  an explicit owner request.
- **Owner-run checks:** agents do not run the owner-run checks in
  `STACK.md § 3 → Gates` (the owner trace, and the local UI commands
  `make test-focus` and `make test-ui`) unless the owner asks in that task.
  Xcode Cloud runs the UI checks.

### Xcode Cloud gate

During development, run the fast check and the tests of the changed parts
(`STACK.md § 3`). The Xcode Cloud workflow `Pull Request Gate` is the full
check of each version to be merged (`DOCTRINE.md` → Checks,
`STACK.md § 3 → Xcode Cloud`). The lead, and the reviewer for a hard-line
change, confirm its success on the PR head and report the head SHA. When
Xcode Cloud is not available, the full `$VERIFY_CMD` runs locally, as
`STACK.md § 3 → Xcode Cloud` states. The party that runs it reports the head
SHA, the integration base, and the `verify:` stamp line.

Feeder has one remote CI, Xcode Cloud. Its gate is a contract rule that the
lead checks before the merge, not a required check in GitHub. List each
triggered check with its result, or as pending. Do not create another CI
pipeline. A release is a local `make install` for the Mac app and an install
of the iPhone app from Xcode with development signing (`STACK.md § 15`).

### Agent Teams

Agent Teams are enabled in `.claude/settings.json` for work that benefits from
teammate coordination. When Teams are used, use their native messages and
tasks. Assign owned files and expected evidence.

### Priority and sandbox

Prefix the `make` command with `nice -n 19`, for example
`nice -n 19 make test-all`. A host sandbox can refuse the priority change.
Then `nice` prints `setpriority: Operation not permitted` and runs the command
at normal priority. Run the command outside the sandbox through the host's
approval controls instead.

`.claude/settings.json` blocks pushes to `main`, force pushes, recursive
deletion, hard resets, `.env` reads, and direct `claude` CLI calls. These
rules stay mandatory when that configuration does not enforce them. Never put
secrets, credentials, or tokens in the repository or logs.
