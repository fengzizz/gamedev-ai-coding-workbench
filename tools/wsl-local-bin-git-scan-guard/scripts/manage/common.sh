#!/usr/bin/env bash
set -euo pipefail

guard_common_init() {
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[1]}")" && pwd)"
  package_root="$(cd -- "$script_dir/../.." && pwd)"
  helper="$script_dir/manifest-helper.py"
  managed_uid="$(id -u)"
  managed_gid="$(id -g)"
  managed_home="$(cd -P -- "${HOME:?HOME is required}" && pwd)"
  test_mode="${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}"
  test_root="${WSL_GIT_SCAN_GUARD_TEST_ROOT:-}"
  if [[ "$test_mode" == "1" ]]; then
    [[ -n "$test_root" ]] || guard_usage_error "test root is required"
    test_root="$(realpath -m -- "$test_root")"
    [[ "$test_root" =~ ^/tmp/wsl-git-scan-guard-test\.[^/]+$ ]] || guard_usage_error "unsafe test root"
    system_entry="$test_root/usr/local/bin/git"
    runtime_root="$test_root/usr/local/libexec/wsl-git-scan-guard"
    config_root="$test_root/etc/wsl-git-scan-guard"
    lock_path="$test_root/run/lock/wsl-git-scan-guard.lock"
    system_uid="$managed_uid"
    system_gid="$managed_gid"
  else
    [[ -z "$test_root" && -z "${WSL_GIT_SCAN_GUARD_FAIL_AFTER:-}" && -z "${WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT:-}" && -z "${WSL_GIT_SCAN_GUARD_TEST_WSLPATH:-}" ]] || guard_usage_error "test controls are not allowed in production mode"
    system_entry="/usr/local/bin/git"
    runtime_root="/usr/local/libexec/wsl-git-scan-guard"
    config_root="/etc/wsl-git-scan-guard"
    lock_path="/run/lock/wsl-git-scan-guard.lock"
    system_uid=0
    system_gid=0
  fi
  system_manifest="$runtime_root/runtime-manifest.json"
  user_root="$managed_home/.git-hook"
  user_manifest="$user_root/user-manifest.json"
  enabled_path="$config_root/enabled"
}

guard_usage_error() {
  printf 'error=%s\n' "$1" >&2
  exit 2
}

guard_require_user() {
  if [[ "$test_mode" != "1" && "$managed_uid" == "0" ]]; then
    guard_usage_error "run the management command as the managed ordinary user"
  fi
  [[ ! -L "$managed_home" && "$(stat -c '%u' -- "$managed_home")" == "$managed_uid" ]] || guard_usage_error "HOME ownership or path is unsafe"
}

guard_select_profile() {
  local candidate
  for candidate in "$managed_home/.bash_profile" "$managed_home/.bash_login" "$managed_home/.profile"; do
    if [[ -e "$candidate" ]]; then
      [[ -f "$candidate" && ! -L "$candidate" ]] || guard_usage_error "managed profile is not a regular file"
      managed_profile="$candidate"
      return
    fi
  done
  managed_profile="$managed_home/.profile"
}

guard_system() {
  if [[ "$test_mode" == "1" ]]; then
    "$@"
  else
    sudo -- "$@"
  fi
}

guard_sha256() {
  sha256sum -- "$1" | cut -d' ' -f1
}

guard_install_file() {
  local source="$1" target="$2" mode="$3"
  guard_system install -D -m "$mode" -- "$source" "$target"
  if [[ "$test_mode" != "1" ]]; then
    guard_system chown 0:0 -- "$target"
  fi
}

guard_remove_file() {
  local target="$1"
  guard_system rm -f -- "$target"
}

guard_make_system_dir() {
  local target="$1" mode="${2:-0755}"
  guard_system install -d -m "$mode" -- "$target"
  if [[ "$test_mode" != "1" ]]; then guard_system chown 0:0 -- "$target"; fi
}

guard_json_field() {
  python3 -c 'import json,sys; value=json.load(sys.stdin); print(value[sys.argv[1]])' "$1"
}

guard_acquire_lock() {
  guard_make_system_dir "$(dirname -- "$lock_path")" 0755
  if [[ "$test_mode" == "1" ]]; then
    exec 8>"$lock_path"
  else
    sudo install -o 0 -g 0 -m 0644 /dev/null "$lock_path"
    exec 8<"$lock_path"
  fi
  flock -w 10 8 || { printf '%s\n' 'error=installation lock timeout' >&2; exit 1; }
}
