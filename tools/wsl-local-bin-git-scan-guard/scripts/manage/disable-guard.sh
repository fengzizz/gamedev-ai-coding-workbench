#!/usr/bin/env bash
set -euo pipefail

[[ $# -eq 0 ]] || { printf '%s\n' 'usage: disable-guard.sh' >&2; exit 2; }
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/common.sh"
guard_common_init
guard_require_user
if [[ -L "$config_root" || ! -d "$config_root" ]]; then
  printf '%s\n' 'error=config root is unavailable or unsafe' >&2
  exit 1
fi
if [[ "$test_mode" != "1" && "$(stat -c '%u' -- "$config_root")" != "0" ]]; then
  printf '%s\n' 'error=config root is not root-owned' >&2
  exit 1
fi
guard_remove_file "$enabled_path"
[[ ! -e "$enabled_path" ]] || { printf '%s\n' 'error=enabled marker still exists' >&2; exit 1; }
printf '%s\n' 'enabled=no' 'disable_result=disabled'
