#!/usr/bin/env bash
set -euo pipefail

runtime_root="/usr/local/libexec/wsl-git-scan-guard"
config_root="/etc/wsl-git-scan-guard"
expected_uid=0
if [[ "${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}" == "1" ]]; then
  test_root="${WSL_GIT_SCAN_GUARD_TEST_ROOT:?test root is required in test mode}"
  runtime_root="$test_root/usr/local/libexec/wsl-git-scan-guard"
  config_root="$test_root/etc/wsl-git-scan-guard"
  expected_uid="$(id -u)"
fi
config_path="$config_root/guard.conf"
enabled_path="$config_root/enabled"
builtin_path_default="$runtime_root/builtin-commands.txt"
diff_policy_path="$runtime_root/git-diff-policy.sh"

internal_error() {
  printf '%s\n' '[wsl-git-scan-guard] runtime integrity error' >&2
  exit 126
}

secure_file() {
  local path="$1" require_exec="${2:-0}" owner mode
  [[ -f "$path" && ! -L "$path" ]] || return 1
  [[ "$require_exec" == "0" || -x "$path" ]] || return 1
  owner="$(stat -c '%u' -- "$path" 2>/dev/null)" || return 1
  mode="$(stat -c '%a' -- "$path" 2>/dev/null)" || return 1
  [[ "$owner" == "$expected_uid" ]] || return 1
  (( (8#$mode & 8#022) == 0 ))
}

secure_file "$0" 1 || internal_error
secure_file "$config_path" 0 || internal_error

declare -A config=()
required_keys=(SCHEMA_VERSION LINUX_GIT WINDOWS_GIT WSLPATH BUILTIN_COMMANDS AUDIT_MAX_BYTES AUDIT_GENERATIONS AUDIT_SUPPRESS_SECONDS)
while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
  [[ -n "$raw_line" && "$raw_line" != \#* && "$raw_line" == *=* ]] || internal_error
  key="${raw_line%%=*}"
  value="${raw_line#*=}"
  case "$key" in
    SCHEMA_VERSION|LINUX_GIT|WINDOWS_GIT|WSLPATH|BUILTIN_COMMANDS|AUDIT_MAX_BYTES|AUDIT_GENERATIONS|AUDIT_SUPPRESS_SECONDS) ;;
    *) internal_error ;;
  esac
  [[ -n "$value" && ! -v "config[$key]" ]] || internal_error
  [[ "$value" != *$'\r'* && "$value" != *$'\n'* ]] || internal_error
  config["$key"]="$value"
done < "$config_path"
for key in "${required_keys[@]}"; do
  [[ -v "config[$key]" ]] || internal_error
done
[[ "${config[SCHEMA_VERSION]}" == "1" ]] || internal_error
for key in LINUX_GIT WINDOWS_GIT WSLPATH BUILTIN_COMMANDS; do
  [[ "${config[$key]}" == /* ]] || internal_error
done
for key in AUDIT_MAX_BYTES AUDIT_GENERATIONS AUDIT_SUPPRESS_SECONDS; do
  [[ "${config[$key]}" =~ ^[0-9]+$ ]] || internal_error
done
(( config[AUDIT_MAX_BYTES] >= 4096 && config[AUDIT_MAX_BYTES] <= 16777216 )) || internal_error
(( config[AUDIT_GENERATIONS] >= 1 && config[AUDIT_GENERATIONS] <= 9 )) || internal_error
(( config[AUDIT_SUPPRESS_SECONDS] <= 3600 )) || internal_error

linux_git="${config[LINUX_GIT]}"
windows_git="${config[WINDOWS_GIT]}"
wslpath_bin="${config[WSLPATH]}"
builtin_path="${config[BUILTIN_COMMANDS]}"
if [[ "${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}" != "1" ]]; then
  [[ "$linux_git" == "/usr/bin/git" && "$builtin_path" == "$builtin_path_default" ]] || internal_error
fi
secure_file "$linux_git" 1 || internal_error
[[ ! "$linux_git" -ef "$0" ]] || internal_error

if [[ ! -e "$enabled_path" && ! -L "$enabled_path" ]]; then
  exec "$linux_git" "$@"
fi
secure_file "$enabled_path" 0 || internal_error
secure_file "$builtin_path" 0 || internal_error
[[ -f "$windows_git" && ! -L "$windows_git" && -x "$windows_git" ]] || internal_error
wslpath_resolved="$(realpath -e -- "$wslpath_bin" 2>/dev/null)" || internal_error
[[ -f "$wslpath_resolved" && -x "$wslpath_resolved" ]] || internal_error
wslpath_owner="$(stat -c '%u' -- "$wslpath_resolved" 2>/dev/null)" || internal_error
wslpath_mode="$(stat -c '%a' -- "$wslpath_resolved" 2>/dev/null)" || internal_error
if [[ "${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}" == "1" ]]; then
  [[ "$wslpath_owner" == "0" || "$wslpath_owner" == "$expected_uid" ]] || internal_error
  if [[ "$wslpath_owner" == "0" ]]; then [[ ! -w "$wslpath_resolved" ]] || internal_error
  else (( (8#$wslpath_mode & 8#022) == 0 )) || internal_error
  fi
else
  [[ "$wslpath_bin" == "/usr/bin/wslpath" && "$wslpath_owner" == "0" ]] || internal_error
  if [[ "$wslpath_resolved" == "/init" ]]; then [[ ! -w "$wslpath_resolved" ]] || internal_error
  else (( (8#$wslpath_mode & 8#022) == 0 )) || internal_error
  fi
fi

secure_file "$diff_policy_path" 0 || internal_error
diff_policy_mode="$(stat -c '%a' -- "$diff_policy_path" 2>/dev/null)" || internal_error
[[ "$diff_policy_mode" == "644" && ! -x "$diff_policy_path" ]] || internal_error
# shellcheck source=git-diff-policy.sh
if ! . "$diff_policy_path" >/dev/null 2>&1; then internal_error; fi
for policy_function in wsg_diff_reset wsg_diff_classify wsg_diff_parse wsg_diff_resolve_worktree wsg_diff_build_windows_args wsg_diff_hint_for_reason; do
  declare -F "$policy_function" >/dev/null || internal_error
done

original_args=("$@")
effective_cwd="$(pwd -P 2>/dev/null)" || effective_cwd=""
cwd_unresolved=0
[[ -n "$effective_cwd" ]] || {
  parse_error=1
  cwd_unresolved=1
  effective_cwd="<unresolved>"
}
parse_error="${parse_error:-0}"
unsafe_override=0
target_override=0
temporary_alias=0
command_name=""
command_index=-1

resolve_cwd() {
  local base="$1" requested="$2" target
  if [[ "$requested" == /* ]]; then target="$requested"; else target="$base/$requested"; fi
  (CDPATH= cd -P -- "$target" 2>/dev/null && pwd -P)
}

index=0
while (( index < ${#original_args[@]} )); do
  arg="${original_args[index]}"
  case "$arg" in
    -C)
      (( index + 1 < ${#original_args[@]} )) || { parse_error=1; break; }
      next_cwd="$(resolve_cwd "$effective_cwd" "${original_args[index+1]}")" || { parse_error=1; break; }
      effective_cwd="$next_cwd"
      ((index+=2))
      ;;
    -C?*)
      next_cwd="$(resolve_cwd "$effective_cwd" "${arg:2}")" || { parse_error=1; break; }
      effective_cwd="$next_cwd"
      ((index+=1))
      ;;
    -c)
      (( index + 1 < ${#original_args[@]} )) || { parse_error=1; break; }
      [[ "${original_args[index+1]}" == alias.*=* ]] && temporary_alias=1
      ((index+=2))
      ;;
    --exec-path)
      if (( ${#original_args[@]} == 1 )); then
        command_name="--exec-path"; command_index=$index; ((index+=1)); break
      fi
      unsafe_override=1
      (( index + 1 < ${#original_args[@]} )) || { parse_error=1; break; }
      ((index+=2))
      ;;
    --git-dir|--work-tree)
      target_override=1
      (( index + 1 < ${#original_args[@]} )) || { parse_error=1; break; }
      ((index+=2))
      ;;
    --namespace|--config-env|--super-prefix)
      unsafe_override=1
      (( index + 1 < ${#original_args[@]} )) || { parse_error=1; break; }
      ((index+=2))
      ;;
    --git-dir=*|--work-tree=*)
      target_override=1
      ((index+=1))
      ;;
    --namespace=*|--config-env=*|--exec-path=*|--super-prefix=*|--bare)
      unsafe_override=1
      ((index+=1))
      ;;
    --no-pager|--no-optional-locks|--literal-pathspecs|--no-replace-objects)
      ((index+=1))
      ;;
    --version)
      command_name="--version"; command_index=$index; ((index+=1)); break
      ;;
    --*)
      parse_error=1; break
      ;;
    -*)
      parse_error=1; break
      ;;
    *)
      command_name="$arg"; command_index=$index; break
      ;;
  esac
done
[[ -n "$command_name" ]] || parse_error=1
wsg_diff_reset
wsg_diff_classify "$command_name" "$command_index" original_args

mode="none"
array_matches() {
  local -n expected_ref=$1
  local i
  (( ${#original_args[@]} == ${#expected_ref[@]} )) || return 1
  for ((i=0; i<${#expected_ref[@]}; i++)); do
    [[ "${original_args[i]}" == "${expected_ref[i]}" ]] || return 1
  done
}
status_tracked=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --renames --porcelain=v1 -z --untracked-files=no)
status_full=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --no-renames --porcelain=v1 -z --untracked-files=normal)
untracked_files=(-c core.hooksPath=/dev/null -c core.fsmonitor= ls-files --others --exclude-standard -z)
if array_matches status_tracked; then mode="status-tracked";
elif array_matches status_full; then mode="status-full";
elif array_matches untracked_files; then mode="untracked-files";
fi

family="alias_or_unknown"
if [[ "$parse_error" == "1" ]]; then
  family="ambiguous"
elif [[ "$command_name" == "--version" || "$command_name" == "version" || "$command_name" == "--exec-path" ]] && (( ${#original_args[@]} == 1 )); then
  family="top_level_safe"
elif [[ "$command_name" == "status" ]]; then
  family="status"
elif [[ "$command_name" == "ls-files" ]]; then
  for arg in "${original_args[@]:command_index+1}"; do
    [[ "$arg" == "--others" || "$arg" == "-o" ]] && family="untracked"
  done
  [[ "$family" == "untracked" ]] || family="known"
elif [[ "$temporary_alias" == "0" ]] && grep -Fxq -- "$command_name" "$builtin_path"; then
  family="known"
fi

semantic_env_unsafe=0
semantic_vars=(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM GIT_ATTR_SOURCE GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_NAMESPACE GIT_REPLACE_REF_BASE GIT_SHALLOW_FILE GIT_GRAFT_FILE GIT_EXTERNAL_DIFF GIT_DIFF_OPTS GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS)
for variable_name in "${semantic_vars[@]}"; do
  [[ -z "${!variable_name-}" ]] || semantic_env_unsafe=1
done

filesystem="wsl_native"
workspace="non_project"
repository_root=""
if [[ "$effective_cwd" == "/" ]]; then workspace="protected_root"; protected_reason="filesystem_root_scan"
elif [[ "$effective_cwd" == "/mnt" ]]; then workspace="protected_root"; protected_reason="mount_container_scan"
elif [[ "$effective_cwd" =~ ^/mnt/[A-Za-z]$ ]]; then filesystem="windows_mount"; workspace="protected_root"; protected_reason="drive_root_scan"
else
  if [[ "$effective_cwd" =~ ^/mnt/[A-Za-z]/ ]]; then filesystem="windows_mount"
  elif [[ "$effective_cwd" == /mnt/* ]]; then filesystem="unsupported"
  fi
  cursor="$effective_cwd"
  while [[ "$cursor" != "/" && -n "$cursor" ]]; do
    marker="$cursor/.git"
    if [[ -L "$marker" || -f "$marker" ]]; then workspace="special_worktree"; repository_root="$cursor"; break
    elif [[ -d "$marker" ]]; then workspace="main_worktree"; repository_root="$cursor"; break
    fi
    parent="${cursor%/*}"; [[ -n "$parent" ]] || parent="/"
    [[ "$parent" != "$cursor" ]] || break
    cursor="$parent"
  done
fi

sanitize_field() {
  LC_ALL=C printf '%s' "$1" | tr '\000-\037\177' '?' | cut -c1-240
}
audit_deny() {
  local reason="$1" audit_root audit_file audit_state audit_lock now key_hash previous_hash previous_time size generation
  audit_root="${XDG_STATE_HOME:-$HOME/.local/state}/wsl-git-scan-guard"
  [[ ! -L "$audit_root" ]] || return 0
  mkdir -p -m 700 -- "$audit_root" 2>/dev/null || return 0
  audit_file="$audit_root/audit.log"; audit_state="$audit_root/audit.state"; audit_lock="$audit_root/audit.lock"
  [[ ! -L "$audit_file" && ! -L "$audit_state" && ! -L "$audit_lock" ]] || return 0
  if ! { exec 9>>"$audit_lock"; } 2>/dev/null; then return 0; fi
  flock -w 0.2 9 || return 0
  now="$(date +%s)"
  key_hash="$(printf '%s\0%s\0%s' "$reason" "$mode" "$effective_cwd" | sha256sum | cut -d' ' -f1)"
  previous_hash=""; previous_time=0
  if [[ -f "$audit_state" ]]; then read -r previous_hash previous_time < "$audit_state" || true; fi
  if [[ "$previous_hash" == "$key_hash" ]] && (( now - previous_time < config[AUDIT_SUPPRESS_SECONDS] )); then return 0; fi
  size=0; [[ -f "$audit_file" ]] && size="$(stat -c '%s' -- "$audit_file" 2>/dev/null || printf 0)"
  if (( size >= config[AUDIT_MAX_BYTES] )); then
    for ((generation=config[AUDIT_GENERATIONS]; generation>=1; generation--)); do
      if (( generation == config[AUDIT_GENERATIONS] )); then rm -f -- "$audit_file.$generation"
      elif [[ -f "$audit_file.$generation" ]]; then mv -f -- "$audit_file.$generation" "$audit_file.$((generation+1))"
      fi
    done
    [[ -f "$audit_file" ]] && mv -f -- "$audit_file" "$audit_file.1"
  fi
  printf '%s action=deny reason=%s mode=%s cwd=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$reason" "$mode" "$(sanitize_field "$effective_cwd")" >> "$audit_file" 2>/dev/null || true
  printf '%s %s\n' "$key_hash" "$now" > "$audit_state" 2>/dev/null || true
  chmod 600 "$audit_file" "$audit_state" "$audit_lock" 2>/dev/null || true
}
deny() {
  local reason="$1" safe_cwd hint
  safe_cwd="$(sanitize_field "$effective_cwd")"
  hint="$(wsg_diff_hint_for_reason "$reason")"
  audit_deny "$reason"
  printf '[wsl-git-scan-guard] action=deny reason=%s mode=%s cwd=%s rc=128 hint="%s"\n' "$reason" "$mode" "$safe_cwd" "$(sanitize_field "$hint")" >&2
  exit 128
}

if [[ "$family" == "top_level_safe" ]]; then exec "$linux_git" "$@"; fi
if [[ "$family" == "ambiguous" ]]; then
  [[ "$cwd_unresolved" == "0" ]] || deny "unresolved_effective_cwd"
  deny "ambiguous_argv"
fi
if [[ "$workspace" == "protected_root" ]]; then
  if [[ "$family" == "status" || "$family" == "untracked" || "$family" == "alias_or_unknown" || "$wsg_diff_protected" == "1" ]]; then deny "$protected_reason"; fi
  exec "$linux_git" "$@"
fi
if [[ "$wsg_diff_protected" == "1" && "$filesystem" == "windows_mount" ]]; then
  mode="windows-diff"
  [[ "$unsafe_override" == "0" && "$semantic_env_unsafe" == "0" ]] || deny "unsafe_git_environment"
  if ! wsg_diff_parse "$command_name" "$command_index" original_args; then deny "$wsg_diff_deny_reason"; fi
  mode="$wsg_diff_mode"
  if ! wsg_diff_resolve_worktree "$effective_cwd"; then deny "$wsg_diff_deny_reason"; fi
  if ! wsg_diff_validate_explicit_targets; then deny "$wsg_diff_deny_reason"; fi
  if ! wsg_diff_validate_pathspecs; then deny "$wsg_diff_deny_reason"; fi
  windows_worktree="$($wslpath_bin -m "$wsg_diff_worktree" 2>/dev/null)" || deny "bridge_dependency_unavailable"
  windows_gitdir="$($wslpath_bin -m "$wsg_diff_gitdir" 2>/dev/null)" || deny "bridge_dependency_unavailable"
  windows_cwd="$($wslpath_bin -m "$effective_cwd" 2>/dev/null)" || deny "bridge_dependency_unavailable"
  [[ "$windows_worktree" =~ ^[A-Za-z]:/ && "$windows_gitdir" =~ ^[A-Za-z]:/ && "$windows_cwd" =~ ^[A-Za-z]:/ ]] || deny "unsupported_windows_path"
  converted_pathspecs=()
  for ((index=0; index<${#wsg_diff_pathspecs[@]}; index++)); do
    if [[ "${wsg_diff_pathspec_is_absolute[index]}" == "1" ]]; then
      converted="$($wslpath_bin -m "${wsg_diff_pathspecs[index]}" 2>/dev/null)" || deny "bridge_dependency_unavailable"
      [[ "$converted" =~ ^[A-Za-z]:/ ]] || deny "unsupported_windows_path"
      converted_pathspecs+=("$converted")
    else
      converted_pathspecs+=("${wsg_diff_pathspecs[index]}")
    fi
  done
  wsg_diff_build_windows_args bridge_args "$windows_worktree" "$windows_gitdir" "$windows_cwd" converted_pathspecs
  exec "$windows_git" "${bridge_args[@]}"
fi
if [[ "$wsg_diff_protected" == "1" && "$filesystem" == "unsupported" ]]; then deny "unsupported_windows_path"; fi
(( target_override == 0 )) || unsafe_override=1
[[ "$unsafe_override" == "0" && "$semantic_env_unsafe" == "0" ]] || deny "unsafe_git_environment"
if [[ "$workspace" == "non_project" ]]; then
  [[ "$family" != "status" ]] || deny "non_project_status_scan"
  [[ "$family" != "untracked" ]] || deny "non_project_untracked_scan"
  [[ "$family" != "alias_or_unknown" ]] || deny "alias_or_unknown_command"
fi
if [[ "$workspace" == "special_worktree" && "$filesystem" == "windows_mount" && ( "$family" == "status" || "$family" == "untracked" ) ]]; then
  deny "unsupported_windows_worktree"
fi
[[ "$family" != "alias_or_unknown" ]] || deny "alias_or_unknown_command"
if [[ "$filesystem" == "windows_mount" && ( "$family" == "status" || "$family" == "untracked" ) ]]; then
  [[ "$workspace" == "main_worktree" ]] || deny "unsupported_windows_worktree"
  [[ "$mode" != "none" && "${GIT_OPTIONAL_LOCKS:-}" == "0" && "${GIT_TERMINAL_PROMPT:-}" == "0" && ! -t 1 ]] || deny "unsupported_windows_status_scan"
  windows_root="$($wslpath_bin -m "$repository_root" 2>/dev/null)" || deny "unsupported_windows_path"
  windows_cwd="$($wslpath_bin -m "$effective_cwd" 2>/dev/null)" || deny "unsupported_windows_path"
  [[ "$windows_root" =~ ^[A-Za-z]:/ && "$windows_cwd" =~ ^[A-Za-z]:/ ]] || deny "unsupported_windows_path"
  bridge_args=(--no-optional-locks "--git-dir=$windows_root/.git" "--work-tree=$windows_root" -C "$windows_cwd" -c core.bare=false)
  for arg in "${original_args[@]}"; do
    if [[ "$arg" == "core.hooksPath=/dev/null" ]]; then bridge_args+=(core.hooksPath=NUL); else bridge_args+=("$arg"); fi
  done
  exec "$windows_git" "${bridge_args[@]}"
fi
if [[ "$filesystem" == "unsupported" && ( "$family" == "status" || "$family" == "untracked" ) ]]; then deny "unsupported_windows_status_scan"; fi
exec "$linux_git" "$@"
