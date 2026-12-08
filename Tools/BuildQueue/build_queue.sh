#!/bin/bash
# The machine-wide queue of heavy `make` runs (STACK.md § 3 → Build queue).
# Only the Makefile calls it, at parse time, from the checkout folder.
# Commands: acquire <make pid>; acquire starts hold <make pid> <checkout>.
set -euo pipefail

# One queue for each user of the Mac. TMPDIR can differ for each session, so
# the path does not use it.
queue="/tmp/feeder-build-queue-$(id -u)"
lock="$queue.lock"
holder="$queue.holder"
report_seconds=30

fail() {
  echo "error: $*" >&2
  exit 1
}

# "<make pid> <checkout>" of the run that holds the lock. Empty when no run
# wrote it yet.
read_holder() {
  cat "$holder" 2>/dev/null || true
}

# Runs in the background. lockf locks the open file of descriptor 9, so this
# process holds the lock until it ends, and the kernel releases it also after
# SIGKILL. Once it holds the lock, only the end of the make process ends the
# hold, so a signal to the process group does not release the lock while make
# still runs. `sleep` gets no descriptor 9, so it never keeps the lock.
hold() {
  local make_pid=$1 record="$1 $2" locker
  exec 9>> "$lock"
  # `wait` lets the waiter end this process, and its lockf, before the lock.
  lockf -s 9 &
  locker=$!
  trap 'kill "$locker" 2>/dev/null; exit 143' TERM
  wait "$locker"
  trap '' INT TERM HUP
  printf '%s\n' "$record" > "$holder.$$"
  mv -f "$holder.$$" "$holder"
  while kill -0 "$make_pid" 2>/dev/null; do sleep 1 9>&-; done
  if [ "$(read_holder)" = "$record" ]; then rm -f "$holder"; fi
}

# Print the make pid of the run that holds the lock when this run holds it.
# A nested make of that run goes on at once. The wait has no time limit: it
# reports the holder every report_seconds, and it ends with the make process.
acquire() {
  local make_pid=$1 record current shown="" next_report=$((SECONDS + report_seconds))
  if [ -n "${FEEDER_BUILD_QUEUE_HOLDER:-}" ] && kill -0 "$FEEDER_BUILD_QUEUE_HOLDER" 2>/dev/null; then
    case "$(read_holder)" in
      "$FEEDER_BUILD_QUEUE_HOLDER "*)
        echo "$FEEDER_BUILD_QUEUE_HOLDER"
        return 0
        ;;
    esac
  fi
  touch "$lock" 2>/dev/null \
    || fail "cannot create the build queue lock $lock; run make outside a sandbox that blocks /tmp"
  record="$make_pid $PWD"
  # The hold process must not keep the stdout of $(shell) open, or make waits.
  "$0" hold "$make_pid" "$PWD" < /dev/null > /dev/null 2>&1 &
  hold_pid=$!
  # A run that ends before it holds the lock leaves the queue.
  trap '[ -z "$hold_pid" ] || kill "$hold_pid" 2>/dev/null || true' EXIT
  trap 'exit 130' INT TERM
  while current=$(read_holder) && [ "$current" != "$record" ]; do
    kill -0 "$make_pid" 2>/dev/null || fail "the make process $make_pid ended while it waited for the build queue"
    if ! kill -0 "$hold_pid" 2>/dev/null; then
      local status=0
      wait "$hold_pid" || status=$?
      fail "the hold process ended with status $status before this run held the build queue lock $lock"
    fi
    # A record whose make process ended is a leftover of a killed holder.
    if [ -z "$current" ] || ! kill -0 "${current%% *}" 2>/dev/null; then
      :
    elif [ "$current" != "$shown" ]; then
      echo "==> build queue: wait for make ${current%% *} in ${current#* }" >&2
      shown=$current
    elif [ "$SECONDS" -ge "$next_report" ]; then
      echo "==> build queue: still waiting after $SECONDS s for make ${current%% *} in ${current#* }" >&2
      next_report=$((SECONDS + report_seconds))
    fi
    sleep 0.5
  done
  hold_pid=""
  if [ -n "$shown" ]; then echo "==> build queue: this run holds the lock after $SECONDS s" >&2; fi
  echo "$make_pid"
}

hold_pid=""
case "${1:-}" in
  acquire) acquire "$2" ;;
  hold) hold "$2" "$3" ;;
  *) fail "usage: build_queue.sh acquire <make pid> | hold <make pid> <checkout>" ;;
esac
