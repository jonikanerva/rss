#!/bin/bash
# The iOS Simulator device of a `make test` run (STACK.md § 3 → Local
# services). Only the Makefile calls it and sets the IOS_* variables. Commands:
# check-runtime, reset <state>, start <state> <make pid>, wait <state>, stop <state>.
set -euo pipefail

: "${IOS_DEVICE_TYPE:?}" "${IOS_RUNTIME:?}" "${IOS_RUNTIME_VERSION:?}" "${IOS_TEMPLATE_NAME:?}" "${IOS_DEVICE_NAME:?}"
: "${IOS_BOOT_TIMEOUT_SECONDS:?}" "${IOS_QUIET_CPU_PERCENT:?}" "${IOS_QUIET_SAMPLES:?}" "${IOS_QUIET_TIMEOUT_SECONDS:?}"

# All checkouts of the Mac share the template, so they share this lock.
template_lock="${TMPDIR:-/tmp}/$IOS_TEMPLATE_NAME.lock"
draft_name="$IOS_TEMPLATE_NAME-draft"
owner=""

fail() {
  echo "error: $*" >&2
  exit 1
}

check_runtime() {
  local runtimes
  runtimes=$(xcrun simctl list runtimes available) \
    || fail "CoreSimulator does not answer; run make outside a sandbox that blocks it"
  printf '%s\n' "$runtimes" | awk -v id="$IOS_RUNTIME" '$NF == id { found = 1 } END { exit !found }' \
    || fail "the iOS Simulator runtime $IOS_RUNTIME is not installed. Install it: xcodebuild -downloadPlatform iOS -buildVersion $IOS_RUNTIME_VERSION"
}

# The ids of the devices with exactly this name.
udids_named() {
  xcrun simctl list devices | awk -v name="$1" '
    { line = $0; sub(/^ +/, "", line) }
    index(line, name " (") == 1 { rest = substr(line, length(name) + 3); print substr(rest, 1, index(rest, ")") - 1) }'
}

# The shutdown starts processes too, so the passes go on until it ends.
delete_device() {
  local shutdown
  xcrun simctl shutdown "$1" >/dev/null 2>&1 &
  shutdown=$!
  while kill -0 "$shutdown" 2>/dev/null; do
    (owner="" && lower_priority "$1") >/dev/null 2>&1 || true
    sleep 0.2
  done
  xcrun simctl delete "$1" >/dev/null 2>&1 || true
}

# "<pid> <nice> <cpu>" for each process under the launchd_sim of the device.
device_processes() {
  ps -A -o pid=,ppid=,nice=,%cpu=,command= | awk -v udid="$1" '
    { pid[NR] = $1; ppid[NR] = $2; nice[NR] = $3; cpu[NR] = $4; root[NR] = ($0 ~ /launchd_sim/ && index($0, udid) > 0) }
    END {
      for (i = 1; i <= NR; i++) if (root[i]) tree[pid[i]] = 1
      grown = 1
      while (grown) { grown = 0; for (i = 1; i <= NR; i++) if (!(pid[i] in tree) && (ppid[i] in tree)) { tree[pid[i]] = 1; grown = 1 } }
      for (i = 1; i <= NR; i++) if (pid[i] in tree) print pid[i], nice[i], cpu[i]
    }'
}

check_owner() {
  [ -z "$owner" ] || kill -0 "$owner" 2>/dev/null || fail "the make process $owner ended"
}

# Set nice 19 on each process of the device. A process that ended in between
# is no failure. Any other renice failure stops the run: the gate must not run
# the device at a higher priority without notice. The run also stops when the
# make process ends.
lower_priority() {
  local pids output pid nice cpu
  check_owner
  pids=$(device_processes "$1" | awk '$2 != 19 { print $1 }')
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086 # one renice call for all the process ids
  renice 19 -p $pids >/dev/null 2>&1 && return 0
  # A process that exits during the call can still show in `ps`, but its
  # renice reports "No such process".
  while read -r pid nice cpu; do
    if [ "$nice" != 19 ] && printf '%s\n' "$pids" | grep -qx "$pid" \
      && ! output=$(renice 19 -p "$pid" 2>&1) && ! printf '%s' "$output" | grep -q "No such process"; then
      fail "could not set nice 19 on simulator process $pid: $output"
    fi
  done < <(device_processes "$1")
}

# Boot the device and keep its processes at nice 19. The boot has a time limit.
boot_device() {
  local udid=$1 start boot
  start=$(date +%s)
  xcrun simctl boot "$udid" &
  boot=$!
  while kill -0 "$boot" 2>/dev/null; do
    [ $(( $(date +%s) - start )) -lt "$IOS_BOOT_TIMEOUT_SECONDS" ] || {
      kill "$boot" 2>/dev/null || true
      fail "simulator device $udid did not boot in $IOS_BOOT_TIMEOUT_SECONDS s"
    }
    lower_priority "$udid"
    sleep 0.2
  done
  wait "$boot" || fail "simulator device $udid did not boot"
  echo "==> simulator device $udid booted after $(( $(date +%s) - start )) s"
}

# Keep the processes of the device at nice 19 and wait until their summed CPU
# stays below the threshold. The wait has a time limit.
wait_until_quiet() {
  local udid=$1 start quiet=0 cpu=0 count=0
  start=$(date +%s)
  while [ "$quiet" -lt "$IOS_QUIET_SAMPLES" ]; do
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      lower_priority "$udid"
      sleep 0.5
    done
    read -r cpu count < <(device_processes "$udid" | awk '{ total += $3; count++ } END { printf "%d %d\n", total, count }')
    if [ "$count" -gt 0 ] && [ "$cpu" -lt "$IOS_QUIET_CPU_PERCENT" ]; then quiet=$((quiet + 1)); else quiet=0; fi
    [ $(( $(date +%s) - start )) -lt "$IOS_QUIET_TIMEOUT_SECONDS" ] \
      || fail "simulator device $udid still uses $cpu % CPU after $IOS_QUIET_TIMEOUT_SECONDS s; run again on an idle Mac"
  done
  echo "==> simulator device $udid quiet after $(( $(date +%s) - start )) s, $count processes at nice 19"
}

release_template_lock() {
  rm -f "$template_lock/pid"
  rmdir "$template_lock" 2>/dev/null || true
}

# Wait for the lock of the template. A lock whose holder no longer runs, or
# that has had no holder for a minute, is a leftover of an interrupted run.
# The holder is the supervisor, which outlives the preparation subshell.
acquire_template_lock() {
  local waited=0 holder limit=$(( 2 * (IOS_BOOT_TIMEOUT_SECONDS + IOS_QUIET_TIMEOUT_SECONDS) ))
  until mkdir "$template_lock" 2>/dev/null; do
    holder=$(cat "$template_lock/pid" 2>/dev/null || true)
    if { [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; } \
      || { [ -z "$holder" ] && [ -n "$(find "$template_lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; }; then
      release_template_lock
      continue
    fi
    check_owner
    [ "$waited" -lt "$limit" ] || fail "another run held $template_lock for $limit s"
    sleep 2
    waited=$((waited + 2))
  done
  echo $$ > "$template_lock/pid"
}

# Make the template once for this Mac, under the lock. A draft is a leftover
# of an interrupted run only when no run holds the lock, so it goes here.
ensure_template() {
  local state=$1 stale draft
  [ -z "$(udids_named "$IOS_TEMPLATE_NAME")" ] || return 0
  acquire_template_lock
  if [ -z "$(udids_named "$IOS_TEMPLATE_NAME")" ]; then
    for stale in $(udids_named "$draft_name"); do delete_device "$stale"; done
    echo "==> make the simulator template $IOS_TEMPLATE_NAME, once for this Mac"
    draft=$(xcrun simctl create "$draft_name" "$IOS_DEVICE_TYPE" "$IOS_RUNTIME")
    echo "$draft" > "$state/draft"
    boot_device "$draft"
    wait_until_quiet "$draft"
    xcrun simctl shutdown "$draft"
    xcrun simctl rename "$draft" "$IOS_TEMPLATE_NAME"
    rm -f "$state/draft"
  fi
  release_template_lock
}

# Runs in a subshell, so `fail` ends only the preparation.
prepare() {
  local state=$1 udid template
  check_runtime
  for stale in $(udids_named "$IOS_DEVICE_NAME"); do delete_device "$stale"; done
  ensure_template "$state"
  template=$(udids_named "$IOS_TEMPLATE_NAME" | head -n 1)
  udid=$(xcrun simctl clone "$template" "$IOS_DEVICE_NAME")
  echo "$udid" > "$state/udid"
  # The iOS suite starts when the boot ends, while the device is still busy
  # (STACK.md § 3 → Local services → Busy device).
  echo "==> boot simulator device $IOS_DEVICE_NAME ($udid) at nice 19"
  boot_device "$udid"
}

# Delete the clone and a draft of this run. Runs on exit, so it reads the
# global `supervised_state`.
cleanup() {
  local device
  for device in "$supervised_state/udid" "$supervised_state/draft"; do
    if [ -f "$device" ]; then delete_device "$(cat "$device")"; fi
  done
  rm -f "$supervised_state/supervisor.pid" "$supervised_state/udid" "$supervised_state/draft"
  if [ "$(cat "$template_lock/pid" 2>/dev/null || true)" = $$ ]; then release_template_lock; fi
}

start() {
  local state=$1 udid status=0
  owner=$2
  supervised_state=$state
  mkdir -p "$state"
  echo $$ > "$state/supervisor.pid"
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  set +e
  (prepare "$state") > "$state/log" 2>&1
  status=$?
  set -e
  if [ "$status" -ne 0 ]; then
    echo failed > "$state/status"
    exit 1
  fi
  udid=$(cat "$state/udid")
  echo ready > "$state/status"
  # The test host and other new processes of the device start later.
  while [ ! -e "$state/stop" ]; do
    if ! (lower_priority "$udid") >> "$state/log" 2>&1; then
      echo failed > "$state/status"
      exit 1
    fi
    sleep 1
  done
}

# Print the device id when the device is ready. Fail with the log otherwise.
wait_ready() {
  local state=$1 status pid
  while :; do
    status=$(cat "$state/status" 2>/dev/null || true)
    case "$status" in
      ready)
        cat "$state/log" >&2
        cat "$state/udid"
        return 0
        ;;
      failed)
        cat "$state/log" >&2
        fail "the simulator device is not ready"
        ;;
    esac
    pid=$(cat "$state/supervisor.pid" 2>/dev/null || true)
    if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
      cat "$state/log" >&2 2>/dev/null || true
      fail "the simulator device supervisor ended"
    fi
    sleep 1
  done
}

# Ask the supervisor to delete the device, and wait until it ends.
stop() {
  local state=$1 pid waited=0
  [ -d "$state" ] || return 0
  touch "$state/stop"
  pid=$(cat "$state/supervisor.pid" 2>/dev/null || true)
  while [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; do
    [ "$waited" -lt 120 ] || fail "the simulator device supervisor $pid did not end in 120 s"
    sleep 1
    waited=$((waited + 1))
  done
  if [ "$(cat "$state/status" 2>/dev/null || true)" = failed ]; then
    tail -n 5 "$state/log" >&2
    fail "the simulator device failed during the run"
  fi
}

# End the device of an earlier run of this checkout and clear its state.
reset() {
  local state=$1 file
  (stop "$state") 2>/dev/null || true
  mkdir -p "$state"
  for file in status stop udid draft log supervisor.pid; do rm -f "$state/$file"; done
}

case "${1:-}" in
  check-runtime) check_runtime ;;
  reset) reset "$2" ;;
  start) start "$2" "$3" ;;
  wait) wait_ready "$2" ;;
  stop) stop "$2" ;;
  *) fail "usage: simulator_device.sh check-runtime | reset <state> | start <state> <make pid> | wait <state> | stop <state>" ;;
esac
