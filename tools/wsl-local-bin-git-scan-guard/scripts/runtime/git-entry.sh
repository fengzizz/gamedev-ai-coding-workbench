#!/usr/bin/env bash
set -euo pipefail

guard_path="/usr/local/libexec/wsl-git-scan-guard/git-scan-guard.sh"
expected_uid=0
if [[ "${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}" == "1" ]]; then
  test_root="${WSL_GIT_SCAN_GUARD_TEST_ROOT:?test root is required in test mode}"
  guard_path="$test_root/usr/local/libexec/wsl-git-scan-guard/git-scan-guard.sh"
  expected_uid="$(id -u)"
fi

fail_entry() {
  printf '%s\n' '[wsl-git-scan-guard] system entry is unavailable' >&2
  exit 126
}

[[ -f "$guard_path" && ! -L "$guard_path" && -x "$guard_path" ]] || fail_entry
[[ "$(stat -c '%u' -- "$guard_path" 2>/dev/null)" == "$expected_uid" ]] || fail_entry
guard_mode="$(stat -c '%a' -- "$guard_path" 2>/dev/null)" || fail_entry
(( (8#$guard_mode & 8#022) == 0 )) || fail_entry
[[ ! "$guard_path" -ef "$0" ]] || fail_entry
exec "$guard_path" "$@"
