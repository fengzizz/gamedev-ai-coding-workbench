#!/usr/bin/env bash
set -euo pipefail

system_entry="/usr/local/bin/git"
if [[ "${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}" == "1" ]]; then
  test_root="${WSL_GIT_SCAN_GUARD_TEST_ROOT:?test root is required in test mode}"
  system_entry="$test_root/usr/local/bin/git"
fi

if [[ ! -f "$system_entry" || -L "$system_entry" || ! -x "$system_entry" ]]; then
  printf '%s\n' '[wsl-git-scan-guard] system entry is unavailable' >&2
  exit 126
fi
if [[ "$system_entry" -ef "$0" ]]; then
  printf '%s\n' '[wsl-git-scan-guard] recursive user entry rejected' >&2
  exit 126
fi
exec "$system_entry" "$@"
