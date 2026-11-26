#!/usr/bin/env bash
set -euo pipefail

strict=0
case "${1:-}" in
  "") ;;
  --strict) strict=1 ;;
  *) printf '%s\n' 'usage: guard-status.sh [--strict]' >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { printf '%s\n' 'usage: guard-status.sh [--strict]' >&2; exit 2; }

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/common.sh"
guard_common_init
guard_require_user
guard_select_profile

pair_status="mismatch"
system_manifest_status="missing"
user_manifest_status="missing"
release_id="missing"
installation_id="missing"
pair_json=""
if [[ -f "$system_manifest" ]]; then system_manifest_status="mismatch"; fi
if [[ -f "$user_manifest" ]]; then user_manifest_status="mismatch"; fi
if pair_json="$(python3 "$helper" validate-pair --system "$system_manifest" --user "$user_manifest" 2>/dev/null)"; then
  pair_status="ok"
  system_manifest_status="ok"
  user_manifest_status="ok"
  release_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["system"]["releaseId"])' <<<"$pair_json")"
  installation_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["system"]["installationId"])' <<<"$pair_json")"
fi

system_entry_status="missing"
[[ -e "$system_entry" ]] && system_entry_status="mismatch"
if [[ "$pair_status" == "ok" ]] && python3 - "$pair_json" "$system_entry" <<'PY'
import json, sys
value = json.loads(sys.argv[1])
target = sys.argv[2]
raise SystemExit(0 if any(item["target"] == target for item in value["system"]["files"]) else 1)
PY
then system_entry_status="installed"; fi

user_hook_status="missing"
[[ -e "$user_root/bin/git" ]] && user_hook_status="mismatch"
if [[ "$pair_status" == "ok" ]] && python3 - "$pair_json" "$user_root/bin/git" <<'PY'
import json, sys
value = json.loads(sys.argv[1])
target = sys.argv[2]
raise SystemExit(0 if any(item["target"] == target for item in value["user"]["files"]) else 1)
PY
then user_hook_status="installed"; fi

diff_policy_path="$runtime_root/git-diff-policy.sh"
diff_policy_status="missing"
[[ -e "$diff_policy_path" ]] && diff_policy_status="mismatch"
if [[ "$pair_status" == "ok" ]] && python3 - "$pair_json" "$diff_policy_path" <<'PY'
import json, sys
value = json.loads(sys.argv[1])
target = sys.argv[2]
matches = [item for item in value["system"]["files"] if item["target"] == target]
raise SystemExit(0 if len(matches) == 1 and matches[0]["mode"] == "0644" else 1)
PY
then
  policy_mode="$(stat -c '%a' -- "$diff_policy_path" 2>/dev/null || printf missing)"
  if [[ -f "$diff_policy_path" && ! -L "$diff_policy_path" && ! -x "$diff_policy_path" && "$policy_mode" == "644" ]]; then diff_policy_status="ok"; fi
fi

profile_block_count=0
profile_block_status="missing"
if [[ -f "$managed_profile" && ! -L "$managed_profile" ]]; then
  read -r profile_block_count profile_block_status < <(python3 - "$managed_profile" <<'PY'
import sys
from pathlib import Path

begin = b"# >>> wsl-git-scan-guard >>>"
end = b"# <<< wsl-git-scan-guard <<<"
open_block = False
begin_count = 0
end_count = 0
invalid = False
for line in Path(sys.argv[1]).read_bytes().splitlines():
    if line == begin:
        begin_count += 1
        if open_block:
            invalid = True
        open_block = True
    elif line == end:
        end_count += 1
        if not open_block:
            invalid = True
        open_block = False
if open_block:
    invalid = True
if begin_count == 0 and end_count == 0:
    status = "missing"
elif not invalid and begin_count == 1 and end_count == 1:
    status = "ok"
else:
    status = "invalid"
print(begin_count, status)
PY
  )
fi

config_status="error"
builtin_status="error"
linux_status="error"
windows_status="error"
linux_git=""
windows_git=""
builtin_file=""
wslpath_file=""
if [[ -f "$config_root/guard.conf" && ! -L "$config_root/guard.conf" ]]; then
  if python3 - "$config_root/guard.conf" <<'PY'
import sys
from pathlib import Path
required = {"SCHEMA_VERSION", "LINUX_GIT", "WINDOWS_GIT", "WSLPATH", "BUILTIN_COMMANDS", "AUDIT_MAX_BYTES", "AUDIT_GENERATIONS", "AUDIT_SUPPRESS_SECONDS"}
values = {}
for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    if not line or line.startswith("#") or "=" not in line:
        raise SystemExit(1)
    key, value = line.split("=", 1)
    if key not in required or key in values or not value:
        raise SystemExit(1)
    values[key] = value
raise SystemExit(0 if set(values) == required and values["SCHEMA_VERSION"] == "1" else 1)
PY
  then
    config_status="ok"
    linux_git="$(sed -n 's/^LINUX_GIT=//p' "$config_root/guard.conf")"
    windows_git="$(sed -n 's/^WINDOWS_GIT=//p' "$config_root/guard.conf")"
    wslpath_file="$(sed -n 's/^WSLPATH=//p' "$config_root/guard.conf")"
    builtin_file="$(sed -n 's/^BUILTIN_COMMANDS=//p' "$config_root/guard.conf")"
  fi
fi
if [[ -f "$builtin_file" && ! -L "$builtin_file" ]] \
  && grep -Fxq status "$builtin_file" \
  && grep -Fxq ls-files "$builtin_file" \
  && grep -Fxq diff "$builtin_file" \
  && grep -Fxq diff-files "$builtin_file" \
  && grep -Fxq diff-index "$builtin_file"; then builtin_status="ok"; fi
backend_owner="$([[ "$test_mode" == "1" ]] && printf '%s' "$managed_uid" || printf 0)"
if [[ -x "$linux_git" && ! -L "$linux_git" && "$(stat -c '%u' -- "$linux_git" 2>/dev/null)" == "$backend_owner" ]]; then
  backend_mode="$(stat -c '%a' -- "$linux_git" 2>/dev/null || printf 777)"
  if (( (8#$backend_mode & 8#022) == 0 )) && timeout 5 "$linux_git" --version >/dev/null 2>&1; then linux_status="ok"; fi
fi
if [[ -x "$windows_git" && ! -L "$windows_git" ]] && timeout 5 "$windows_git" --version 2>/dev/null | tr -d '\r' | grep -Eq '^git version .*[.]windows[.]'; then windows_status="ok"; fi
if [[ -n "$wslpath_file" ]]; then
  wslpath_resolved="$(realpath -e -- "$wslpath_file" 2>/dev/null || true)"
  wslpath_owner="$(stat -c '%u' -- "$wslpath_resolved" 2>/dev/null || printf -1)"
  wslpath_mode="$(stat -c '%a' -- "$wslpath_resolved" 2>/dev/null || printf 777)"
  wslpath_ok=0
  if [[ "$test_mode" == "1" && ( "$wslpath_owner" == "0" || "$wslpath_owner" == "$managed_uid" ) ]]; then
    if [[ "$wslpath_owner" == "0" && ! -w "$wslpath_resolved" ]]; then wslpath_ok=1
    elif [[ "$wslpath_owner" == "$managed_uid" ]] && (( (8#$wslpath_mode & 8#022) == 0 )); then wslpath_ok=1
    fi
  elif [[ "$test_mode" != "1" && "$wslpath_file" == "/usr/bin/wslpath" && "$wslpath_owner" == "0" ]]; then
    if [[ "$wslpath_resolved" == "/init" && ! -w "$wslpath_resolved" ]]; then wslpath_ok=1
    elif [[ "$wslpath_resolved" != "/init" ]] && (( (8#$wslpath_mode & 8#022) == 0 )); then wslpath_ok=1
    fi
  fi
  [[ "$wslpath_ok" == "1" ]] || config_status="error"
fi

profile_resolution="not-found"
if [[ -f "$managed_profile" ]]; then
  profile_resolution="$(env -i HOME="$managed_home" PATH="/usr/local/bin:/usr/bin:/bin" /bin/sh -c '. "$1" >/dev/null 2>&1; command -v git || true' sh "$managed_profile")"
  [[ -n "$profile_resolution" ]] || profile_resolution="not-found"
fi
profile_chain="no"
[[ "$profile_resolution" == "$user_root/bin/git" ]] && profile_chain="yes"
standard_resolution="$(PATH="$(dirname -- "$system_entry"):/usr/bin:/bin" command -v git 2>/dev/null || true)"
[[ -n "$standard_resolution" ]] || standard_resolution="not-found"
system_chain="no"
[[ "$standard_resolution" == "$system_entry" ]] && system_chain="yes"
enabled="no"
[[ -e "$enabled_path" ]] && enabled="yes"
if [[ "$enabled" == "yes" ]]; then
  marker_owner="$(stat -c '%u' -- "$enabled_path" 2>/dev/null || printf -1)"
  marker_mode="$(stat -c '%a' -- "$enabled_path" 2>/dev/null || printf 777)"
  if [[ ! -f "$enabled_path" || -L "$enabled_path" || "$marker_owner" != "$system_uid" ]] || (( (8#$marker_mode & 8#022) != 0 )); then
    config_status="error"
  fi
fi

runtime_status="ok"
for value in "$system_entry_status" "$system_manifest_status" "$user_hook_status" "$user_manifest_status" "$pair_status" "$profile_block_status" "$config_status" "$builtin_status" "$diff_policy_status" "$linux_status" "$windows_status"; do
  [[ "$value" == "installed" || "$value" == "ok" ]] || runtime_status="error"
done
[[ "$profile_chain" == "yes" && "$system_chain" == "yes" ]] || runtime_status="error"

printf 'package_status=%s\n' "$([[ "$runtime_status" == "ok" ]] && printf ok || printf error)"
printf 'release_id=%s\n' "$release_id"
printf 'installation_id=%s\n' "$installation_id"
printf 'system_entry_status=%s\n' "$system_entry_status"
printf 'system_manifest_status=%s\n' "$system_manifest_status"
printf 'user_hook_status=%s\n' "$user_hook_status"
printf 'user_manifest_status=%s\n' "$user_manifest_status"
printf 'manifest_pair_status=%s\n' "$pair_status"
printf 'managed_profile=%s\n' "$([[ -f "$managed_profile" ]] && printf '%s' "$managed_profile" || printf missing)"
printf 'profile_block_count=%s\n' "$profile_block_count"
printf 'profile_block_status=%s\n' "$profile_block_status"
printf 'config_status=%s\n' "$config_status"
printf 'builtin_commands_status=%s\n' "$builtin_status"
printf 'diff_policy_status=%s\n' "$diff_policy_status"
printf 'linux_backend_status=%s\n' "$linux_status"
printf 'windows_backend_status=%s\n' "$windows_status"
printf 'enabled=%s\n' "$enabled"
printf 'profile_path_resolution=%s\n' "$profile_resolution"
printf 'profile_chain_active=%s\n' "$profile_chain"
printf 'standard_path_resolution=%s\n' "$standard_resolution"
printf 'system_chain_active=%s\n' "$system_chain"
printf 'runtime_status=%s\n' "$runtime_status"

[[ "$runtime_status" == "ok" ]] || exit 1
if [[ "$strict" == "1" && "$enabled" == "yes" ]]; then
  [[ "$profile_chain" == "yes" && "$system_chain" == "yes" ]] || exit 1
fi
