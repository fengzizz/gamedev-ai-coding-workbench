#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dry_run=0
test_root_arg=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --test-root)
      [[ $# -ge 2 ]] || { printf '%s\n' 'usage: uninstall-guard.sh [--dry-run] [--test-root <path>]' >&2; exit 2; }
      test_root_arg="$2"; shift 2 ;;
    *) printf 'error=unknown argument: %s\n' "$1" >&2; exit 2 ;;
  esac
done
if [[ -n "$test_root_arg" ]]; then
  [[ "${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}" == "1" ]] || { printf '%s\n' 'error=--test-root requires test mode' >&2; exit 2; }
  export WSL_GIT_SCAN_GUARD_TEST_ROOT="$test_root_arg"
fi
source "$script_dir/common.sh"
guard_common_init
guard_require_user
guard_select_profile

[[ -f "$system_manifest" && -f "$user_manifest" ]] || { printf '%s\n' 'error=managed manifests are missing' >&2; exit 1; }
manifest_uid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["uid"])' "$user_manifest")"
[[ "$manifest_uid" == "$managed_uid" ]] || guard_usage_error "managed UID does not match the manifest"
if [[ "$dry_run" == "1" ]]; then
  python3 "$helper" validate-pair --system "$system_manifest" --user "$user_manifest" >/dev/null
  printf 'managed_profile=%s\n' "$managed_profile"
  printf '%s\n' 'write_count=0' 'uninstall_result=dry-run'
  exit 0
fi

guard_acquire_lock
guard_remove_file "$enabled_path"
pair_json="$(python3 "$helper" validate-pair --system "$system_manifest" --user "$user_manifest")" || exit 1
profile_backup="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["profileBackup"])' <<<"$pair_json")"
profile_installed_sha="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["profileInstalledSha256"])' <<<"$pair_json")"
profile_backup_sha="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["user"].get("profileBackupSha256",""))' <<<"$pair_json")"
[[ -n "$profile_backup" && -n "$profile_backup_sha" ]] || { printf '%s\n' 'error=profile backup metadata is missing' >&2; exit 1; }
python3 "$helper" profile-restore --profile "$managed_profile" --backup "$profile_backup" --expected-profile-sha "$profile_installed_sha" --expected-backup-sha "$profile_backup_sha"

mapfile -d '' user_targets < <(python3 - "$user_manifest" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
for item in value["files"]:
    sys.stdout.write(item["target"] + "\0")
PY
)
mapfile -d '' system_targets < <(python3 - "$system_manifest" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
for item in value["files"]:
    sys.stdout.write(item["target"] + "\0")
PY
)
for target in "${user_targets[@]}"; do rm -f -- "$target"; done
rm -f -- "$user_manifest"
for target in "${system_targets[@]}"; do guard_remove_file "$target"; done
guard_remove_file "$system_manifest"
rmdir -- "$user_root/bin" 2>/dev/null || true
rmdir -- "$runtime_root" "$config_root" 2>/dev/null || true
printf '%s\n' 'enabled=no' 'uninstall_result=uninstalled' "profile_backup_retained=$profile_backup"
