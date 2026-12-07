#!/usr/bin/env bash
# Runs one command with its output in a log file, for `make install`.
#
# Usage: quiet_run.sh <log file> <command> [argument ...]
#
# The script prints the absolute log path before the command starts. When the
# command fails, the script prints the `error:` lines of the log and then the
# last lines of the log, so a cause without an `error:` prefix also shows. It
# then prints the log path again and exits with the status of the command.
set -euo pipefail
# With CDPATH set, `cd` prints the folder, and the log path gets a second line.
unset CDPATH

if [[ $# -lt 2 ]]; then
  echo "usage: quiet_run.sh <log file> <command> [argument ...]" >&2
  exit 2
fi

log_file="$1"
shift
log_dir="$(dirname -- "$log_file")"
mkdir -p -- "$log_dir"
log_path="$(cd -P -- "$log_dir" >/dev/null && pwd)/$(basename -- "$log_file")"
echo "    log: $log_path"

status=0
"$@" >"$log_path" 2>&1 || status=$?
if [[ "$status" -eq 0 ]]; then
  exit 0
fi

# `|| true`: a log without a match is not a failure of this script.
errors="$(grep -E '(^|[^[:alnum:]_])error:' "$log_path" | awk '!seen[$0]++' | head -n 40 || true)"
if [[ -n "$errors" ]]; then
  echo "--- error lines of the log ---" >&2
  printf '%s\n' "$errors" >&2
fi
echo "--- last lines of the log ---" >&2
tail -n 30 "$log_path" >&2 || true
echo "--- end ---" >&2
echo "error: $1 failed with exit status $status; full log: $log_path" >&2
exit "$status"
