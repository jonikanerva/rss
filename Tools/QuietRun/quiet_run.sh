#!/usr/bin/env bash
# Runs one command with its output in a log file, for `make install`.
#
# Usage: quiet_run.sh <log file> <command> [argument ...]
#
# The script prints the absolute log path before the command starts. When the
# command fails, the script prints the error lines of the log, or the last
# lines when the log has no error line, and the log path again. It then exits
# with the status of the command.
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: quiet_run.sh <log file> <command> [argument ...]" >&2
  exit 2
fi

log_file="$1"
shift
mkdir -p "$(dirname "$log_file")"
log_path="$(cd "$(dirname "$log_file")" && pwd)/$(basename "$log_file")"
echo "    log: $log_path"

status=0
"$@" >"$log_path" 2>&1 || status=$?
if [[ "$status" -eq 0 ]]; then
  exit 0
fi

# `|| true`: a log without a match is not a failure of this script.
errors="$(grep -E '(^|[^[:alnum:]_])error:|^\*\* [A-Z ]+ FAILED \*\*' "$log_path" | awk '!seen[$0]++' | head -n 40 || true)"
if [[ -n "$errors" ]]; then
  echo "--- error lines of the log ---" >&2
  printf '%s\n' "$errors" >&2
else
  echo "--- last lines of the log ---" >&2
  tail -n 30 "$log_path" >&2 || true
fi
echo "--- end ---" >&2
echo "error: $1 failed with exit status $status; full log: $log_path" >&2
exit "$status"
