#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dry_run=0
windows_git_arg=""
test_root_arg=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --windows-git)
      [[ $# -ge 2 ]] || { printf '%s\n' 'usage: install-guard.sh [--dry-run] [--windows-git <absolute-wsl-path>] [--test-root <path>]' >&2; exit 2; }
      windows_git_arg="$2"; shift 2 ;;
    --test-root)
      [[ $# -ge 2 ]] || { printf '%s\n' 'usage: install-guard.sh [--dry-run] [--windows-git <absolute-wsl-path>] [--test-root <path>]' >&2; exit 2; }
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

dependencies=(bash python3 sha256sum stat flock realpath timeout install file grep sed sort)
if [[ "$test_mode" != "1" ]]; then dependencies+=(sudo wslpath); fi
for dependency in "${dependencies[@]}"; do
  command -v "$dependency" >/dev/null 2>&1 || { printf 'error=missing dependency: %s\n' "$dependency" >&2; exit 1; }
done
grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null || { printf '%s\n' 'error=WSL environment was not detected' >&2; exit 1; }

if [[ "$test_mode" == "1" ]]; then
  if [[ -e "$test_root" ]]; then
    [[ -d "$test_root" && ! -L "$test_root" && "$(stat -c '%u' -- "$test_root")" == "$managed_uid" ]] || guard_usage_error "test root is not a safe owned directory"
  fi
  linux_git="${WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT:?test Linux Git is required}"
  wslpath_bin="${WSL_GIT_SCAN_GUARD_TEST_WSLPATH:?test wslpath is required}"
else
  linux_git="/usr/bin/git"
  wslpath_bin="/usr/bin/wslpath"
fi

secure_backend() {
  local path="$1" expected_owner="$2" mode
  [[ "$path" == /* && -f "$path" && ! -L "$path" && -x "$path" ]] || return 1
  [[ "$(stat -c '%u' -- "$path")" == "$expected_owner" ]] || return 1
  mode="$(stat -c '%a' -- "$path")"
  (( (8#$mode & 8#022) == 0 ))
}

secure_backend "$linux_git" "$([[ "$test_mode" == "1" ]] && printf '%s' "$managed_uid" || printf 0)" || { printf '%s\n' 'error=invalid Linux Git backend' >&2; exit 1; }
if [[ "$test_mode" != "1" ]]; then
  [[ "$linux_git" == "/usr/bin/git" ]] || { printf '%s\n' 'error=Linux backend must be /usr/bin/git' >&2; exit 1; }
  file -- "$linux_git" | grep -q 'ELF' || { printf '%s\n' 'error=Linux backend is not an ELF executable' >&2; exit 1; }
fi
linux_version="$(timeout 5 "$linux_git" --version | head -n 1)" || { printf '%s\n' 'error=Linux backend version probe failed' >&2; exit 1; }

wslpath_resolved="$(realpath -e -- "$wslpath_bin" 2>/dev/null)" || { printf '%s\n' 'error=invalid wslpath backend' >&2; exit 1; }
[[ -f "$wslpath_resolved" && -x "$wslpath_resolved" ]] || { printf '%s\n' 'error=invalid wslpath backend' >&2; exit 1; }
wslpath_owner="$(stat -c '%u' -- "$wslpath_resolved")"
wslpath_mode="$(stat -c '%a' -- "$wslpath_resolved")"
if [[ "$test_mode" == "1" ]]; then
  [[ "$wslpath_owner" == "0" || "$wslpath_owner" == "$managed_uid" ]] || { printf '%s\n' 'error=invalid wslpath owner' >&2; exit 1; }
  if [[ "$wslpath_owner" == "0" ]]; then [[ ! -w "$wslpath_resolved" ]] || { printf '%s\n' 'error=wslpath target is writable by the managed user' >&2; exit 1; }
  else (( (8#$wslpath_mode & 8#022) == 0 )) || { printf '%s\n' 'error=wslpath is group/other writable' >&2; exit 1; }
  fi
else
  [[ "$wslpath_bin" == "/usr/bin/wslpath" && "$wslpath_owner" == "0" ]] || { printf '%s\n' 'error=untrusted production wslpath' >&2; exit 1; }
  if [[ "$wslpath_resolved" == "/init" ]]; then [[ ! -w "$wslpath_resolved" ]] || { printf '%s\n' 'error=wslpath target is writable by the managed user' >&2; exit 1; }
  else (( (8#$wslpath_mode & 8#022) == 0 )) || { printf '%s\n' 'error=wslpath is group/other writable' >&2; exit 1; }
  fi
fi
if [[ -n "$windows_git_arg" ]]; then
  windows_git="$(realpath -e -- "$windows_git_arg" 2>/dev/null)" || { printf '%s\n' 'error=invalid explicit Windows Git path' >&2; exit 1; }
elif [[ "$test_mode" == "1" ]]; then
  guard_usage_error "--windows-git is required in test mode"
else
  cmd_path="$(command -v cmd.exe 2>/dev/null || true)"
  shopt -s nocasematch
  [[ "$cmd_path" =~ ^/mnt/[a-z]/windows/system32/cmd[.]exe$ ]] || { printf '%s\n' 'error=trusted cmd.exe was not found; pass --windows-git' >&2; exit 1; }
  mapfile -t windows_candidates < <(timeout 5 "$cmd_path" /d /s /c "where git.exe" 2>/dev/null | tr -d '\r')
  shopt -u nocasematch
  windows_git=""
  for candidate in "${windows_candidates[@]}"; do
    converted="$("$wslpath_bin" -u "$candidate" 2>/dev/null || true)"
    if [[ -f "$converted" && ! -L "$converted" && -x "$converted" ]]; then windows_git="$(realpath -e -- "$converted")"; break; fi
  done
  [[ -n "$windows_git" ]] || { printf '%s\n' 'error=Git for Windows was not found; pass --windows-git' >&2; exit 1; }
fi
if [[ "$test_mode" != "1" ]]; then
  shopt -s nocasematch
  [[ "$windows_git" =~ ^/mnt/[a-z]/.+/git[.]exe$ ]] || { printf '%s\n' 'error=Windows Git must be on a Windows drive mount' >&2; exit 1; }
  shopt -u nocasematch
fi
windows_version="$(timeout 5 "$windows_git" --version | tr -d '\r' | head -n 1)" || { printf '%s\n' 'error=Windows backend version probe failed' >&2; exit 1; }
[[ "$windows_version" =~ ^git\ version\ .*[.]windows[.] ]] || { printf '%s\n' 'error=backend is not Git for Windows' >&2; exit 1; }
windows_path="$("$wslpath_bin" -w "$windows_git" 2>/dev/null)" || { printf '%s\n' 'error=Windows Git path conversion failed' >&2; exit 1; }

release_id="$(python3 "$helper" release-id --package-root "$package_root")" || exit 1
backup_stamp="$(date -u +%Y%m%dT%H%M%S%NZ)"
planned_backup="$user_root/backups/$(basename -- "$managed_profile").$backup_stamp.bak"
profile_plan="$(python3 "$helper" profile-plan --profile "$managed_profile" --block "$package_root/templates/profile-block.txt" --backup "$planned_backup")" || exit 1

pair_valid=0
existing_pair=""
if [[ -f "$system_manifest" && -f "$user_manifest" ]]; then
  if existing_pair="$(python3 "$helper" validate-pair --system "$system_manifest" --user "$user_manifest" 2>/dev/null)"; then pair_valid=1; fi
fi
managed_targets=("$system_entry" "$runtime_root/git-scan-guard.sh" "$runtime_root/git-diff-policy.sh" "$config_root/guard.conf" "$user_root/activate.sh" "$user_root/bin/git")
if [[ "$pair_valid" == "0" ]]; then
  for target in "${managed_targets[@]}"; do
    [[ ! -e "$target" && ! -L "$target" ]] || { printf 'error=unmanaged target conflict: %s\n' "$target" >&2; exit 1; }
  done
  if [[ -f "$managed_profile" ]] && grep -Fq '# >>> wsl-git-scan-guard >>>' "$managed_profile"; then
    printf '%s\n' 'error=unmanaged profile block conflict' >&2
    exit 1
  fi
fi

printf 'release_id=%s\n' "$release_id"
printf 'managed_home=%s\n' "$managed_home"
printf 'managed_profile=%s\n' "$managed_profile"
printf 'system_entry=%s\n' "$system_entry"
printf 'runtime_root=%s\n' "$runtime_root"
printf 'windows_git=%s\n' "$windows_git"
printf 'enabled=no\n'
if [[ "$dry_run" == "1" ]]; then
  printf '%s\n' 'sudo_required='"$([[ "$test_mode" == "1" ]] && printf no || printf yes)"
  printf '%s\n' 'write_count=0'
  printf '%s\n' 'install_result=dry-run'
  exit 0
fi

guard_acquire_lock
stage="$(mktemp -d)"
snapshot="$stage/snapshot"
mkdir -p "$snapshot"
rollback_needed=1
snapshot_records="$stage/snapshot.records"
profile_existed=0
if [[ -e "$managed_profile" ]]; then profile_existed=1; cp -a -- "$managed_profile" "$snapshot/profile"; fi

snapshot_target() {
  local target="$1" key
  key="$(printf '%s' "$target" | sha256sum | cut -d' ' -f1)"
  if [[ -f "$target" && ! -L "$target" ]]; then
    cp -a -- "$target" "$snapshot/$key"
    printf 'present\t%s\t%s\n' "$key" "$target" >> "$snapshot_records"
  else
    printf 'absent\t%s\t%s\n' "$key" "$target" >> "$snapshot_records"
  fi
}
for target in "${managed_targets[@]}" "$runtime_root/builtin-commands.txt" "$runtime_root/runtime-readme.txt" "$system_manifest" "$user_root/managed-profile.path" "$user_manifest" "$enabled_path"; do snapshot_target "$target"; done

rollback() {
  local state key target mode
  [[ "$rollback_needed" == "1" ]] || return 0
  if [[ -f "$snapshot_records" ]]; then
    while IFS=$'\t' read -r state key target; do
      if [[ "$state" == "present" ]]; then
        mode="$(stat -c '%a' -- "$snapshot/$key")"
        if [[ "$target" == "$managed_home/"* ]]; then install -D -m "$mode" -- "$snapshot/$key" "$target"
        else guard_install_file "$snapshot/$key" "$target" "$mode"
        fi
      else
        if [[ "$target" == "$managed_home/"* ]]; then rm -f -- "$target"; else guard_remove_file "$target"; fi
      fi
    done < "$snapshot_records"
  fi
  if [[ "$profile_existed" == "1" ]]; then cp -a -- "$snapshot/profile" "$managed_profile"; else rm -f -- "$managed_profile"; fi
}
trap 'rollback' ERR INT TERM

mkdir -p "$stage/system" "$stage/user"
cp -- "$package_root/scripts/runtime/git-scan-guard.sh" "$stage/system/git-scan-guard.sh"
cp -- "$package_root/scripts/runtime/git-diff-policy.sh" "$stage/system/git-diff-policy.sh"
cp -- "$package_root/templates/runtime-readme.txt" "$stage/system/runtime-readme.txt"
cp -- "$package_root/scripts/runtime/git-entry.sh" "$stage/system/git-entry.sh"
cp -- "$package_root/scripts/runtime/activate-user-hook.sh" "$stage/user/activate.sh"
cp -- "$package_root/scripts/runtime/user-git-entry.sh" "$stage/user/git"
printf '%s\n' "$managed_profile" > "$stage/user/managed-profile.path"
"$linux_git" --list-cmds=builtins | LC_ALL=C sort -u > "$stage/system/builtin-commands.txt"
[[ -s "$stage/system/builtin-commands.txt" ]] || { printf '%s\n' 'error=empty builtin command snapshot' >&2; false; }
grep -Eq '^[a-z0-9][a-z0-9-]*$' "$stage/system/builtin-commands.txt" || { printf '%s\n' 'error=invalid builtin command snapshot' >&2; false; }
for required_builtin in status ls-files diff diff-files diff-index; do
  grep -Fxq "$required_builtin" "$stage/system/builtin-commands.txt" || { printf 'error=required builtin command is missing: %s\n' "$required_builtin" >&2; false; }
done
bash -n "$stage/system/git-diff-policy.sh"
builtin_target="$runtime_root/builtin-commands.txt"
{
  printf '%s\n' 'SCHEMA_VERSION=1'
  printf 'LINUX_GIT=%s\n' "$linux_git"
  printf 'WINDOWS_GIT=%s\n' "$windows_git"
  printf 'WSLPATH=%s\n' "$wslpath_bin"
  printf 'BUILTIN_COMMANDS=%s\n' "$builtin_target"
  printf '%s\n' 'AUDIT_MAX_BYTES=1048576' 'AUDIT_GENERATIONS=3' 'AUDIT_SUPPRESS_SECONDS=30'
} > "$stage/system/guard.conf"
if [[ "${WSL_GIT_SCAN_GUARD_FAIL_AFTER:-}" == "system_stage" ]]; then false; fi

system_specs=(
  "$system_entry|$stage/system/git-entry.sh|0755"
  "$runtime_root/git-scan-guard.sh|$stage/system/git-scan-guard.sh|0755"
  "$runtime_root/git-diff-policy.sh|$stage/system/git-diff-policy.sh|0644"
  "$runtime_root/builtin-commands.txt|$stage/system/builtin-commands.txt|0644"
  "$runtime_root/runtime-readme.txt|$stage/system/runtime-readme.txt|0644"
  "$config_root/guard.conf|$stage/system/guard.conf|0644"
)
user_specs=(
  "$user_root/activate.sh|$stage/user/activate.sh|0755"
  "$user_root/bin/git|$stage/user/git|0755"
  "$user_root/managed-profile.path|$stage/user/managed-profile.path|0600"
)
records_file="$stage/records.json"
python3 - "$records_file" "$system_uid" "$system_gid" "$managed_uid" "$managed_gid" "${system_specs[@]}" -- "${user_specs[@]}" <<'PY'
import hashlib, json, sys
from pathlib import Path
output, system_uid, system_gid, user_uid, user_gid, *specs = sys.argv[1:]
scope = "system"
records = []
for spec in specs:
    if spec == "--":
        scope = "user"
        continue
    target, source, mode = spec.split("|", 2)
    records.append({
        "scope": scope,
        "target": target,
        "sha256": hashlib.sha256(Path(source).read_bytes()).hexdigest(),
        "mode": mode,
        "uid": int(system_uid if scope == "system" else user_uid),
        "gid": int(system_gid if scope == "system" else user_gid),
    })
Path(output).write_text(json.dumps(records, sort_keys=True) + "\n", encoding="utf-8")
PY
installation_id="$(python3 "$helper" installation-id < "$records_file")"
if [[ "$pair_valid" == "1" ]]; then
  existing_installation_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["system"]["installationId"])' <<<"$existing_pair")"
  existing_release_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["system"]["releaseId"])' <<<"$existing_pair")"
  if [[ "$existing_installation_id" == "$installation_id" && "$existing_release_id" == "$release_id" ]]; then
    guard_remove_file "$enabled_path"
    rollback_needed=0
    trap - ERR INT TERM
    rm -rf -- "$stage"
    printf '%s\n' 'install_result=unchanged' 'profile_result=unchanged' 'enabled=no'
    exit 0
  fi
fi

installed_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
profile_backup="$(guard_json_field backup <<<"$profile_plan")"
profile_original_sha="$(guard_json_field originalSha256 <<<"$profile_plan")"
profile_installed_sha="$(guard_json_field installedSha256 <<<"$profile_plan")"
profile_block_sha="$(guard_json_field blockSha256 <<<"$profile_plan")"
profile_eol="$(guard_json_field eol <<<"$profile_plan")"
profile_mode="$(guard_json_field mode <<<"$profile_plan")"
if [[ "$pair_valid" == "1" && -z "$profile_backup" ]]; then
  profile_backup="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["profileBackup"])' <<<"$existing_pair")"
  profile_original_sha="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["profileOriginalSha256"])' <<<"$existing_pair")"
fi
profile_backup_sha=""
if [[ -n "$profile_backup" && -f "$profile_backup" ]]; then profile_backup_sha="$(guard_sha256 "$profile_backup")"; fi

python3 - \
  "$records_file" \
  "$stage/system/runtime-manifest.json" \
  "$stage/user/user-manifest.json" \
  "$release_id" \
  "$installation_id" \
  "$installed_at" \
  "$managed_uid" \
  "$managed_home" \
  "$managed_profile" \
  "$linux_git" \
  "$linux_version" \
  "$(guard_sha256 "$linux_git")" \
  "$windows_git" \
  "$windows_path" \
  "$windows_version" \
  "$(guard_sha256 "$windows_git")" \
  "$profile_backup" \
  "$profile_backup_sha" \
  "$profile_block_sha" \
  "$profile_original_sha" \
  "$profile_installed_sha" \
  "$profile_eol" \
  "$profile_mode" <<'PY'
import json, sys
from pathlib import Path
(
    records_path,
    system_manifest_path,
    user_manifest_path,
    release_id,
    installation_id,
    installed_at,
    managed_uid,
    managed_home,
    managed_profile,
    linux_git,
    linux_version,
    linux_sha,
    windows_git,
    windows_path,
    windows_version,
    windows_sha,
    profile_backup,
    profile_backup_sha,
    profile_block_sha,
    profile_original_sha,
    profile_installed_sha,
    profile_eol,
    profile_mode,
) = sys.argv[1:]
records = json.loads(Path(records_path).read_text(encoding="utf-8"))
system_files = [item for item in records if item["scope"] == "system"]
user_files = [item for item in records if item["scope"] == "user"]
common = {
  "schemaVersion": 1,
  "packageName": "wsl-git-scan-guard",
  "releaseId": release_id,
  "installationId": installation_id,
  "installedAtUtc": installed_at,
}
system = dict(common)
system.update({
  "managedUser": {"uid": int(managed_uid), "home": managed_home, "profile": managed_profile},
  "linuxBackend": {"path": linux_git, "version": linux_version, "sha256": linux_sha},
  "windowsBackend": {"wslPath": windows_git, "windowsPath": windows_path, "version": windows_version, "sha256": windows_sha},
  "files": system_files,
})
user = dict(common)
user.update({
  "uid": int(managed_uid),
  "home": managed_home,
  "managedProfile": managed_profile,
  "profileBackup": profile_backup,
  "profileBackupSha256": profile_backup_sha,
  "profileBlockSha256": profile_block_sha,
  "profileOriginalSha256": profile_original_sha,
  "profileInstalledSha256": profile_installed_sha,
  "profileEol": profile_eol,
  "profileMode": profile_mode,
  "files": user_files,
})
Path(system_manifest_path).write_text(json.dumps(system, indent=2, sort_keys=True) + "\n", encoding="utf-8")
Path(user_manifest_path).write_text(json.dumps(user, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

guard_make_system_dir "$runtime_root" 0755
guard_make_system_dir "$config_root" 0755
guard_remove_file "$enabled_path"
for spec in "${system_specs[@]:1}"; do IFS='|' read -r target source mode <<<"$spec"; guard_install_file "$source" "$target" "$mode"; done
guard_install_file "$stage/system/runtime-manifest.json" "$system_manifest" 0644
IFS='|' read -r target source mode <<<"${system_specs[0]}"; guard_install_file "$source" "$target" "$mode"
if [[ "${WSL_GIT_SCAN_GUARD_FAIL_AFTER:-}" == "system_publish" ]]; then false; fi

install -d -m 0700 -- "$user_root" "$user_root/backups"
install -d -m 0755 -- "$user_root/bin"
for spec in "${user_specs[@]}"; do IFS='|' read -r target source mode <<<"$spec"; install -D -m "$mode" -- "$source" "$target"; done
install -m 0600 -- "$stage/user/user-manifest.json" "$user_manifest"
if [[ "${WSL_GIT_SCAN_GUARD_FAIL_AFTER:-}" == "user_publish" ]]; then false; fi

profile_result_json="$(python3 "$helper" profile-install --profile "$managed_profile" --block "$package_root/templates/profile-block.txt" --backup "$planned_backup")"
if [[ "${WSL_GIT_SCAN_GUARD_FAIL_AFTER:-}" == "profile_write" ]]; then false; fi
if [[ -n "$profile_backup" && -z "$profile_backup_sha" && -f "$profile_backup" ]]; then
  profile_backup_sha="$(guard_sha256 "$profile_backup")"
  python3 - "$user_manifest" "$profile_backup_sha" <<'PY'
import json, os, sys, tempfile
from pathlib import Path
path = Path(sys.argv[1])
value = json.loads(path.read_text(encoding="utf-8"))
value["profileBackupSha256"] = sys.argv[2]
descriptor, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
with os.fdopen(descriptor, "w", encoding="utf-8") as output:
    json.dump(value, output, indent=2, sort_keys=True)
    output.write("\n")
os.chmod(temp_name, 0o600)
os.replace(temp_name, path)
PY
fi
if [[ "${WSL_GIT_SCAN_GUARD_FAIL_AFTER:-}" == "manifest_publish" ]]; then false; fi

python3 "$helper" validate-pair --system "$system_manifest" --user "$user_manifest" >/dev/null
rollback_needed=0
trap - ERR INT TERM
rm -rf -- "$stage"
profile_result="$(guard_json_field result <<<"$profile_result_json")"
printf 'installation_id=%s\n' "$installation_id"
printf 'install_result=%s\n' "$([[ "$pair_valid" == "1" ]] && printf replaced || printf installed)"
printf 'profile_result=%s\n' "$profile_result"
printf '%s\n' 'enabled=no'
