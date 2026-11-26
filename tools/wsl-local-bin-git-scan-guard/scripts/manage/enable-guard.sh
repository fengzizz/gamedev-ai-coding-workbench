#!/usr/bin/env bash
set -euo pipefail

[[ $# -eq 0 ]] || { printf '%s\n' 'usage: enable-guard.sh' >&2; exit 2; }
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/common.sh"
guard_common_init
guard_require_user
guard_acquire_lock
"$script_dir/guard-status.sh" --strict >/dev/null
manifest_uid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["managedUser"]["uid"])' "$system_manifest")"
[[ "$manifest_uid" == "$managed_uid" ]] || guard_usage_error "managed UID does not match the manifest"
marker="$(mktemp)"
printf '%s\n' 'enabled' > "$marker"
guard_install_file "$marker" "$enabled_path" 0644
rm -f -- "$marker"
if ! "$system_entry" --version >/dev/null 2>&1; then
  guard_remove_file "$enabled_path"
  printf '%s\n' 'error=Linux passthrough smoke failed' >&2
  exit 1
fi
set +e
GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" -C / status >/dev/null 2>&1
smoke_rc=$?
set -e
if [[ "$smoke_rc" -ne 128 ]]; then
  guard_remove_file "$enabled_path"
  printf '%s\n' 'error=protected-root deny smoke failed' >&2
  exit 1
fi
[[ -f "$enabled_path" ]] || { printf '%s\n' 'error=enabled marker was not published' >&2; exit 1; }
printf '%s\n' 'enabled=yes' 'enable_result=enabled'
