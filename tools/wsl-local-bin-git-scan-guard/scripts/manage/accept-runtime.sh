#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'usage: accept-runtime.sh --repo <absolute-path> [--repo <absolute-path> ...] [--samples <1-100>] [--p95-ms <1-60000>]'
}

repos=()
samples=10
p95_limit_ms=2000
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      repos+=("$2")
      shift 2
      ;;
    --samples)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      samples="$2"
      shift 2
      ;;
    --p95-ms)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      p95_limit_ms="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'error=unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ "${#repos[@]}" -gt 0 ]] || { printf '%s\n' 'error=at least one --repo is required' >&2; exit 2; }
[[ "$samples" =~ ^[0-9]+$ ]] && (( samples >= 1 && samples <= 100 )) || {
  printf '%s\n' 'error=--samples must be between 1 and 100' >&2
  exit 2
}
[[ "$p95_limit_ms" =~ ^[0-9]+$ ]] && (( p95_limit_ms >= 1 && p95_limit_ms <= 60000 )) || {
  printf '%s\n' 'error=--p95-ms must be between 1 and 60000' >&2
  exit 2
}

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
package_root="$(cd -- "$script_dir/../.." && pwd)"
helper="$script_dir/manifest-helper.py"
source "$script_dir/common.sh"
guard_common_init
accept_config_root="$config_root"
set +e
status_output="$("$script_dir/guard-status.sh" --strict 2>&1)"
status_rc=$?
set -e
if [[ "$status_rc" -ne 0 ]]; then
  printf '%s\n' "$status_output" >&2
  printf 'error=strict status preflight failed: rc=%s\n' "$status_rc" >&2
  exit 1
fi
installed_release="$(sed -n 's/^release_id=//p' <<<"$status_output")"
enabled="$(sed -n 's/^enabled=//p' <<<"$status_output")"
source_release="$(python3 "$helper" release-id --package-root "$package_root")"
[[ "$installed_release" == "$source_release" ]] || {
  printf 'error=source release does not match installed release: source=%s installed=%s\n' "$source_release" "$installed_release" >&2
  exit 1
}
[[ "$enabled" == "no" ]] || {
  printf '%s\n' 'error=production guard must remain disabled during acceptance' >&2
  exit 1
}
# shellcheck source=../runtime/git-diff-policy.sh
. "$package_root/scripts/runtime/git-diff-policy.sh"

config_path="$accept_config_root/guard.conf"
direct_windows_git="$(sed -n 's/^WINDOWS_GIT=//p' "$config_path")"
[[ "$direct_windows_git" == /* && -f "$direct_windows_git" && ! -L "$direct_windows_git" && -x "$direct_windows_git" ]] || {
  printf '%s\n' 'error=installed Windows Git backend is unavailable' >&2
  exit 1
}

normalized_repos=()
repo_workspaces=()
repo_gitdirs=()
repo_common_gitdirs=()
for requested_repo in "${repos[@]}"; do
  [[ "$requested_repo" == /* ]] || { printf 'error=repository path must be absolute: %s\n' "$requested_repo" >&2; exit 2; }
  repo="$(realpath -e -- "$requested_repo" 2>/dev/null)" || {
    printf 'error=repository path is unavailable: %s\n' "$requested_repo" >&2
    exit 1
  }
  [[ "$repo" =~ ^/mnt/[A-Za-z]/.+ ]] || {
    printf 'error=repository must be on a Windows drive mount: %s\n' "$repo" >&2
    exit 1
  }
  wsg_diff_reset
  if ! wsg_diff_resolve_worktree "$repo"; then
    printf 'error=repository must be a supported main or linked worktree: repo=%s reason=%s\n' "$repo" "$wsg_diff_deny_reason" >&2
    exit 1
  fi
  [[ "$wsg_diff_worktree" == "$repo" ]] || {
    printf 'error=repository path must be the worktree root: requested=%s resolved=%s\n' "$repo" "$wsg_diff_worktree" >&2
    exit 1
  }
  normalized_repos+=("$repo")
  repo_workspaces+=("$wsg_diff_workspace")
  repo_gitdirs+=("$wsg_diff_gitdir")
  repo_common_gitdirs+=("$wsg_diff_common_gitdir")
done

test_root=""
test_home=""
helper_root=""
cleanup() {
  local path
  for path in "$test_root" "$test_home" "$helper_root"; do
    [[ -z "$path" ]] || rm -rf -- "$path"
  done
}
handle_signal() {
  local signal_name="$1" exit_code="$2"
  trap - INT TERM
  cleanup
  trap - EXIT
  printf 'error=acceptance interrupted: signal=%s pid=%s cleanup=completed\n' "$signal_name" "$$" >&2
  exit "$exit_code"
}
trap cleanup EXIT
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
test_root="$(mktemp -d "/tmp/wsl-git-scan-guard-test.accept.$$.XXXXXX")"
test_home="$(mktemp -d "/tmp/wsl-git-scan-guard-accept-home.$$.XXXXXX")"
helper_root="$(mktemp -d "/tmp/wsl-git-scan-guard-accept-helper.$$.XXXXXX")"

path_fingerprint() {
  local path="$1"
  if [[ -L "$path" ]]; then
    printf 'symlink:%s' "$(readlink -- "$path")"
  elif [[ -f "$path" ]]; then
    printf 'regular:sha256:%s' "$(sha256sum -- "$path" | cut -d' ' -f1)"
  elif [[ -e "$path" ]]; then
    printf 'other:%s' "$(stat -c '%F' -- "$path")"
  else
    printf '%s' missing
  fi
}

enabled_path="$accept_config_root/enabled"
selected_enabled_before_state="$(path_fingerprint "$enabled_path")"
selected_guard_conf_before_state="$(path_fingerprint "$config_path")"
repo_common_config_before_states=()
repo_worktree_index_before_states=()
for ((state_index=0; state_index<${#normalized_repos[@]}; state_index++)); do
  repo_common_config_before_states+=("$(path_fingerprint "${repo_common_gitdirs[state_index]}/config")")
  repo_worktree_index_before_states+=("$(path_fingerprint "${repo_gitdirs[state_index]}/index")")
done

printf '%s\n' 'export ACCEPTANCE_PROFILE=1' > "$test_home/.profile"
sentinel_log="$helper_root/linux-sentinel.log"
sentinel="$helper_root/linux-git-sentinel"
windows_backend_log="$helper_root/windows-backend.log"
windows_backend="$helper_root/git.exe"
cat > "$sentinel" <<'SENTINEL'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --version)
    printf '%s\n' 'git version acceptance-sentinel'
    ;;
  --list-cmds=builtins)
    printf '%s\n' status ls-files diff diff-files diff-index rev-parse version
    ;;
  *)
    printf 'spawn argv_count=%s\n' "$#" >> "${WSL_GIT_SCAN_GUARD_SENTINEL_LOG:?}"
    exit 97
    ;;
esac
SENTINEL
chmod 0700 "$sentinel"
cat > "$windows_backend" <<'WINDOWS_BACKEND'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "--version" ]]; then
  printf 'spawn argv_count=%s\n' "$#" >> "${WSL_GIT_SCAN_GUARD_ACCEPT_WINDOWS_LOG:?}"
fi
exec "${WSL_GIT_SCAN_GUARD_ACCEPT_WINDOWS_GIT:?}" "$@"
WINDOWS_BACKEND
chmod 0700 "$windows_backend"

test_env=(
  HOME="$test_home"
  WSL_GIT_SCAN_GUARD_TEST_MODE=1
  WSL_GIT_SCAN_GUARD_TEST_ROOT="$test_root"
  WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT="$sentinel"
  WSL_GIT_SCAN_GUARD_TEST_WSLPATH=/usr/bin/wslpath
  WSL_GIT_SCAN_GUARD_SENTINEL_LOG="$sentinel_log"
  WSL_GIT_SCAN_GUARD_ACCEPT_WINDOWS_LOG="$windows_backend_log"
  WSL_GIT_SCAN_GUARD_ACCEPT_WINDOWS_GIT="$direct_windows_git"
)
env "${test_env[@]}" bash "$script_dir/install-guard.sh" \
  --test-root "$test_root" --windows-git "$windows_backend" >/dev/null
env "${test_env[@]}" bash "$script_dir/enable-guard.sh" >/dev/null

system_entry="$test_root/usr/local/bin/git"
user_entry="$test_home/.git-hook/bin/git"
status_tracked=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --renames --porcelain=v1 -z --untracked-files=no)
status_full=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --no-renames --porcelain=v1 -z --untracked-files=normal)
untracked_files=(-c core.hooksPath=/dev/null -c core.fsmonitor= ls-files --others --exclude-standard -z)
diff_worktree=(diff --name-status)
diff_files=(diff-files --name-status)
diff_index=(diff-index --cached HEAD)
modified_files=(ls-files -m -z)

captured_rc=0
captured_ms=0
capture_direct() {
  local repo="$1" mode_name="$2" prefix="$3" windows_repo windows_gitdir windows_cwd command_name arg index
  local -n mode_ref="$mode_name"
  local direct_args=() converted_pathspecs=()
  if [[ "$mode_name" == diff_worktree || "$mode_name" == diff_files || "$mode_name" == diff_index || "$mode_name" == modified_files ]]; then
    command_name="${mode_ref[0]}"
    wsg_diff_reset
    wsg_diff_classify "$command_name" 0 "$mode_name"
    wsg_diff_parse "$command_name" 0 "$mode_name" || { printf 'error=acceptance diff parse failed: %s\n' "$wsg_diff_deny_reason" >&2; exit 1; }
    wsg_diff_resolve_worktree "$repo" || { printf 'error=acceptance worktree resolution failed: %s\n' "$wsg_diff_deny_reason" >&2; exit 1; }
    wsg_diff_validate_pathspecs || { printf 'error=acceptance pathspec validation failed: %s\n' "$wsg_diff_deny_reason" >&2; exit 1; }
    windows_repo="$(/usr/bin/wslpath -m "$wsg_diff_worktree")"
    windows_gitdir="$(/usr/bin/wslpath -m "$wsg_diff_gitdir")"
    windows_cwd="$(/usr/bin/wslpath -m "$repo")"
    for ((index=0; index<${#wsg_diff_pathspecs[@]}; index++)); do
      if [[ "${wsg_diff_pathspec_is_absolute[index]}" == "1" ]]; then converted_pathspecs+=("$(/usr/bin/wslpath -m "${wsg_diff_pathspecs[index]}")")
      else converted_pathspecs+=("${wsg_diff_pathspecs[index]}")
      fi
    done
    wsg_diff_build_windows_args direct_args "$windows_repo" "$windows_gitdir" "$windows_cwd" converted_pathspecs
  else
    windows_repo="$(/usr/bin/wslpath -m "$repo")"
    direct_args=(--no-optional-locks "--git-dir=$windows_repo/.git" "--work-tree=$windows_repo" -C "$windows_repo" -c core.bare=false)
    for arg in "${mode_ref[@]}"; do
      if [[ "$arg" == "core.hooksPath=/dev/null" ]]; then direct_args+=(core.hooksPath=NUL)
      else direct_args+=("$arg")
      fi
    done
  fi
  set +e
  GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$direct_windows_git" "${direct_args[@]}" \
    > "$prefix.stdout" 2> "$prefix.stderr"
  captured_rc=$?
  set -e
}

capture_guard() {
  local repo="$1" entry="$2" mode_name="$3" prefix="$4" started finished
  local -n mode_ref="$mode_name"
  started="$(date +%s%N)"
  set +e
  (
    cd -- "$repo"
    env "${test_env[@]}" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 \
      "$entry" "${mode_ref[@]}"
  ) > "$prefix.stdout" 2> "$prefix.stderr"
  captured_rc=$?
  set -e
  finished="$(date +%s%N)"
  captured_ms=$(( (finished - started) / 1000000 ))
}

compare_capture() {
  local repo="$1" mode_name="$2" sample="$3" entry_name="$4" direct_rc="$5" guard_rc="$6" direct_prefix="$7" guard_prefix="$8"
  [[ "$guard_rc" == "$direct_rc" ]] || {
    printf 'error=exit code mismatch repo=%s mode=%s sample=%s entry=%s direct=%s guard=%s\n' \
      "$repo" "$mode_name" "$sample" "$entry_name" "$direct_rc" "$guard_rc" >&2
    exit 1
  }
  cmp "$direct_prefix.stdout" "$guard_prefix.stdout" || {
    printf 'error=stdout mismatch repo=%s mode=%s sample=%s entry=%s\n' \
      "$repo" "$mode_name" "$sample" "$entry_name" >&2
    exit 1
  }
  cmp "$direct_prefix.stderr" "$guard_prefix.stderr" || {
    printf 'error=stderr mismatch repo=%s mode=%s sample=%s entry=%s\n' \
      "$repo" "$mode_name" "$sample" "$entry_name" >&2
    exit 1
  }
}

main_mode_names=(status_tracked status_full untracked_files diff_worktree diff_files diff_index modified_files)
linked_mode_names=(diff_worktree diff_files diff_index modified_files)
dual_entry_pair_count=0
expected_dual_entry_pair_count=0
system_entry_capture_count=0
user_entry_capture_count=0
main_repository_count=0
linked_repository_count=0
repo_index=0
for repo in "${normalized_repos[@]}"; do
  ((repo_index+=1))
  workspace="${repo_workspaces[repo_index-1]}"
  case "$workspace" in
    main_worktree)
      selected_mode_names=("${main_mode_names[@]}")
      ((main_repository_count+=1))
      ;;
    linked_worktree)
      selected_mode_names=("${linked_mode_names[@]}")
      ((linked_repository_count+=1))
      ;;
    *)
      printf 'error=unsupported resolved workspace during acceptance: repo=%s workspace=%s\n' "$repo" "$workspace" >&2
      exit 1
      ;;
  esac
  ((expected_dual_entry_pair_count+=${#selected_mode_names[@]}))
  printf 'repo_%s_workspace=%s\n' "$repo_index" "$workspace"
  printf 'repo_%s_selected_mode_count=%s\n' "$repo_index" "${#selected_mode_names[@]}"
  for mode_name in "${selected_mode_names[@]}"; do
    timings=()
    for ((sample=1; sample<=samples; sample++)); do
      prefix="$helper_root/repo-${repo_index}-${mode_name}-${sample}"
      capture_direct "$repo" "$mode_name" "$prefix.direct"
      direct_rc="$captured_rc"
      if (( sample == 1 )); then
        capture_guard "$repo" "$system_entry" "$mode_name" "$prefix.system"
        system_rc="$captured_rc"
        system_ms="$captured_ms"
        ((system_entry_capture_count+=1))
        compare_capture "$repo" "$mode_name" "$sample" system "$direct_rc" "$system_rc" "$prefix.direct" "$prefix.system"

        capture_guard "$repo" "$user_entry" "$mode_name" "$prefix.user"
        user_rc="$captured_rc"
        ((user_entry_capture_count+=1))
        compare_capture "$repo" "$mode_name" "$sample" user "$direct_rc" "$user_rc" "$prefix.direct" "$prefix.user"

        ((dual_entry_pair_count+=1))
        timings+=("$system_ms")
      else
        if (( sample % 2 == 1 )); then entry="$system_entry"; entry_name=system
        else entry="$user_entry"; entry_name=user
        fi
        capture_guard "$repo" "$entry" "$mode_name" "$prefix.guard"
        guard_rc="$captured_rc"
        timings+=("$captured_ms")
        if [[ "$entry_name" == system ]]; then ((system_entry_capture_count+=1))
        else ((user_entry_capture_count+=1))
        fi
        compare_capture "$repo" "$mode_name" "$sample" "$entry_name" "$direct_rc" "$guard_rc" "$prefix.direct" "$prefix.guard"
      fi
    done
    rank=$(( (95 * samples + 99) / 100 ))
    p95_ms="$(printf '%s\n' "${timings[@]}" | LC_ALL=C sort -n | sed -n "${rank}p")"
    (( p95_ms < p95_limit_ms )) || {
      printf 'error=p95 limit exceeded repo=%s mode=%s p95_ms=%s limit_ms=%s\n' \
        "$repo" "$mode_name" "$p95_ms" "$p95_limit_ms" >&2
      exit 1
    }
    printf 'repo_%s_%s=passed\n' "$repo_index" "$mode_name"
    printf 'repo_%s_%s_p95_ms=%s\n' "$repo_index" "$mode_name" "$p95_ms"
  done
done

[[ "$dual_entry_pair_count" == "$expected_dual_entry_pair_count" ]] || {
  printf 'error=dual entry pair count mismatch actual=%s expected=%s\n' \
    "$dual_entry_pair_count" "$expected_dual_entry_pair_count" >&2
  exit 1
}

log_line_count() {
  local path="$1"
  if [[ -f "$path" ]]; then wc -l < "$path" | tr -d ' '
  else printf '%s' 0
  fi
}

load_diff_deny_case() {
  local case_name="$1"
  deny_args=()
  case "$case_name" in
    unknown_option)
      deny_reason=unknown_diff_option
      deny_mode=windows-diff
      deny_hint='remove the unknown option and retry with an allowlisted diff shape'
      deny_args=(diff --wsg-acceptance-unknown)
      ;;
    no_index)
      deny_reason=unsupported_no_index_diff
      deny_mode=windows-diff
      deny_hint='--no-index is not supported by this guard'
      deny_args=(diff --no-index left right)
      ;;
    output)
      deny_reason=unsupported_diff_output
      deny_mode=windows-diff
      deny_hint='write output through the caller instead of a Git output option'
      deny_args=(diff --output=wsg-acceptance.patch)
      ;;
    ambiguous_operands)
      deny_reason=ambiguous_diff_operand
      deny_mode=windows-diff
      deny_hint='use at most two revisions and place every pathspec after --'
      deny_args=(diff one two three)
      ;;
    outside_worktree)
      deny_reason=outside_worktree_path
      deny_mode=diff
      deny_hint='limit every pathspec to the current worktree'
      deny_args=(diff -- ../wsg-acceptance-outside.txt)
      ;;
    *)
      printf 'error=unknown acceptance deny case: %s\n' "$case_name" >&2
      exit 1
      ;;
  esac
}

capture_diff_deny() {
  local repo="$1" entry="$2" prefix="$3"
  set +e
  (
    cd -- "$repo"
    env "${test_env[@]}" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 \
      "$entry" "${deny_args[@]}"
  ) > "$prefix.stdout" 2> "$prefix.stderr"
  captured_rc=$?
  set -e
}

diff_deny_cases=(unknown_option no_index output ambiguous_operands outside_worktree)
diff_deny_case_count=0
diff_deny_entry_check_count=0
diff_deny_pair_count=0
diff_deny_windows_before="$(log_line_count "$windows_backend_log")"
diff_deny_linux_before="$(log_line_count "$sentinel_log")"
repo_index=0
for repo in "${normalized_repos[@]}"; do
  ((repo_index+=1))
  for deny_case in "${diff_deny_cases[@]}"; do
    load_diff_deny_case "$deny_case"
    deny_prefix="$helper_root/deny-${repo_index}-${deny_case}"
    printf '[wsl-git-scan-guard] action=deny reason=%s mode=%s cwd=%s rc=128 hint="%s"\n' \
      "$deny_reason" "$deny_mode" "$repo" "$deny_hint" > "$deny_prefix.expected"
    case_windows_before="$(log_line_count "$windows_backend_log")"
    case_linux_before="$(log_line_count "$sentinel_log")"

    capture_diff_deny "$repo" "$system_entry" "$deny_prefix.system"
    system_deny_rc="$captured_rc"
    [[ "$system_deny_rc" == "128" && ! -s "$deny_prefix.system.stdout" && \
      "$(wc -l < "$deny_prefix.system.stderr" | tr -d ' ')" == "1" ]] || {
      printf 'error=diff deny contract failed repo=%s case=%s entry=system\n' "$repo" "$deny_case" >&2
      exit 1
    }
    cmp "$deny_prefix.expected" "$deny_prefix.system.stderr" || {
      printf 'error=diff deny reason or hint mismatch repo=%s case=%s entry=system\n' "$repo" "$deny_case" >&2
      exit 1
    }
    ((diff_deny_entry_check_count+=1))

    capture_diff_deny "$repo" "$user_entry" "$deny_prefix.user"
    user_deny_rc="$captured_rc"
    [[ "$user_deny_rc" == "128" && ! -s "$deny_prefix.user.stdout" && \
      "$(wc -l < "$deny_prefix.user.stderr" | tr -d ' ')" == "1" ]] || {
      printf 'error=diff deny contract failed repo=%s case=%s entry=user\n' "$repo" "$deny_case" >&2
      exit 1
    }
    cmp "$deny_prefix.expected" "$deny_prefix.user.stderr" || {
      printf 'error=diff deny reason or hint mismatch repo=%s case=%s entry=user\n' "$repo" "$deny_case" >&2
      exit 1
    }
    cmp "$deny_prefix.system.stdout" "$deny_prefix.user.stdout"
    cmp "$deny_prefix.system.stderr" "$deny_prefix.user.stderr" || {
      printf 'error=diff deny entry mismatch repo=%s case=%s\n' "$repo" "$deny_case" >&2
      exit 1
    }
    [[ "$user_deny_rc" == "$system_deny_rc" ]] || {
      printf 'error=diff deny exit code mismatch repo=%s case=%s system=%s user=%s\n' \
        "$repo" "$deny_case" "$system_deny_rc" "$user_deny_rc" >&2
      exit 1
    }
    ((diff_deny_entry_check_count+=1))
    ((diff_deny_pair_count+=1))
    ((diff_deny_case_count+=1))

    [[ "$(log_line_count "$windows_backend_log")" == "$case_windows_before" ]] || {
      printf 'error=diff deny invoked Windows backend repo=%s case=%s\n' "$repo" "$deny_case" >&2
      exit 1
    }
    [[ "$(log_line_count "$sentinel_log")" == "$case_linux_before" ]] || {
      printf 'error=diff deny invoked Linux backend repo=%s case=%s\n' "$repo" "$deny_case" >&2
      exit 1
    }
  done
done

expected_diff_deny_case_count=$(( ${#normalized_repos[@]} * ${#diff_deny_cases[@]} ))
expected_diff_deny_entry_check_count=$(( expected_diff_deny_case_count * 2 ))
diff_deny_windows_after="$(log_line_count "$windows_backend_log")"
diff_deny_linux_after="$(log_line_count "$sentinel_log")"
diff_deny_windows_delta=$(( diff_deny_windows_after - diff_deny_windows_before ))
diff_deny_linux_delta=$(( diff_deny_linux_after - diff_deny_linux_before ))
[[ "$diff_deny_case_count" == "$expected_diff_deny_case_count" && \
  "$diff_deny_pair_count" == "$expected_diff_deny_case_count" && \
  "$diff_deny_entry_check_count" == "$expected_diff_deny_entry_check_count" && \
  "$diff_deny_windows_delta" == "0" && "$diff_deny_linux_delta" == "0" ]] || {
  printf 'error=diff deny acceptance count mismatch cases=%s/%s pairs=%s/%s entries=%s/%s windows_delta=%s linux_delta=%s\n' \
    "$diff_deny_case_count" "$expected_diff_deny_case_count" \
    "$diff_deny_pair_count" "$expected_diff_deny_case_count" \
    "$diff_deny_entry_check_count" "$expected_diff_deny_entry_check_count" \
    "$diff_deny_windows_delta" "$diff_deny_linux_delta" >&2
  exit 1
}

deny_stdout="$helper_root/deny.stdout"
deny_stderr="$helper_root/deny.stderr"
set +e
env "${test_env[@]}" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 \
  "$system_entry" -C / status > "$deny_stdout" 2> "$deny_stderr"
deny_rc=$?
set -e
[[ "$deny_rc" == "128" && ! -s "$deny_stdout" && "$(wc -l < "$deny_stderr" | tr -d ' ')" == "1" ]] || {
  printf '%s\n' 'error=protected-root deny acceptance failed' >&2
  exit 1
}
grep -q 'reason=filesystem_root_scan' "$deny_stderr" || {
  printf '%s\n' 'error=protected-root deny reason mismatch' >&2
  exit 1
}

sentinel_count=0
[[ ! -f "$sentinel_log" ]] || sentinel_count="$(wc -l < "$sentinel_log" | tr -d ' ')"
[[ "$sentinel_count" == "0" ]] || {
  printf 'error=Linux sentinel was invoked: count=%s\n' "$sentinel_count" >&2
  exit 1
}

selected_enabled_after_state="$(path_fingerprint "$enabled_path")"
selected_guard_conf_after_state="$(path_fingerprint "$config_path")"
[[ "$selected_enabled_after_state" == "$selected_enabled_before_state" ]] || {
  printf 'error=selected installation enabled state changed during acceptance: before=%s after=%s\n' \
    "$selected_enabled_before_state" "$selected_enabled_after_state" >&2
  exit 1
}
[[ "$selected_guard_conf_after_state" == "$selected_guard_conf_before_state" ]] || {
  printf 'error=selected installation guard.conf changed during acceptance: before=%s after=%s\n' \
    "$selected_guard_conf_before_state" "$selected_guard_conf_after_state" >&2
  exit 1
}
for ((state_index=0; state_index<${#normalized_repos[@]}; state_index++)); do
  common_config_after_state="$(path_fingerprint "${repo_common_gitdirs[state_index]}/config")"
  worktree_index_after_state="$(path_fingerprint "${repo_gitdirs[state_index]}/index")"
  [[ "$common_config_after_state" == "${repo_common_config_before_states[state_index]}" ]] || {
    printf 'error=repository common config changed during acceptance: repo=%s before=%s after=%s\n' \
      "${normalized_repos[state_index]}" "${repo_common_config_before_states[state_index]}" "$common_config_after_state" >&2
    exit 1
  }
  [[ "$worktree_index_after_state" == "${repo_worktree_index_before_states[state_index]}" ]] || {
    printf 'error=repository worktree index changed during acceptance: repo=%s before=%s after=%s\n' \
      "${normalized_repos[state_index]}" "${repo_worktree_index_before_states[state_index]}" "$worktree_index_after_state" >&2
    exit 1
  }
  printf 'repo_%s_common_config_before=%s\n' "$((state_index+1))" "${repo_common_config_before_states[state_index]}"
  printf 'repo_%s_common_config_after=%s\n' "$((state_index+1))" "$common_config_after_state"
  printf 'repo_%s_common_config_unchanged=yes\n' "$((state_index+1))"
  printf 'repo_%s_worktree_index_before=%s\n' "$((state_index+1))" "${repo_worktree_index_before_states[state_index]}"
  printf 'repo_%s_worktree_index_after=%s\n' "$((state_index+1))" "$worktree_index_after_state"
  printf 'repo_%s_worktree_index_unchanged=yes\n' "$((state_index+1))"
done

printf 'release_id_match=yes\n'
printf 'repository_count=%s\n' "${#normalized_repos[@]}"
printf 'main_repository_count=%s\n' "$main_repository_count"
printf 'linked_repository_count=%s\n' "$linked_repository_count"
printf 'samples_per_mode=%s\n' "$samples"
printf 'p95_limit_ms=%s\n' "$p95_limit_ms"
printf 'dual_entry_pair_count=%s\n' "$dual_entry_pair_count"
printf 'dual_entry_expected_pair_count=%s\n' "$expected_dual_entry_pair_count"
printf 'system_entry_capture_count=%s\n' "$system_entry_capture_count"
printf 'user_entry_capture_count=%s\n' "$user_entry_capture_count"
printf 'dual_entry_decision_parity=passed\n'
printf 'diff_deny_case_count=%s\n' "$diff_deny_case_count"
printf 'diff_deny_expected_case_count=%s\n' "$expected_diff_deny_case_count"
printf 'diff_deny_entry_check_count=%s\n' "$diff_deny_entry_check_count"
printf 'diff_deny_expected_entry_check_count=%s\n' "$expected_diff_deny_entry_check_count"
printf 'diff_deny_pair_count=%s\n' "$diff_deny_pair_count"
printf 'diff_deny_windows_backend_spawn_delta=%s\n' "$diff_deny_windows_delta"
printf 'diff_deny_linux_backend_spawn_delta=%s\n' "$diff_deny_linux_delta"
printf 'diff_deny_contract=passed\n'
printf 'diff_deny_dual_entry_parity=passed\n'
printf 'diff_deny_backend_sentinels=passed\n'
printf 'real_direct_windows_safe_guard_comparison=passed\n'
printf 'common_diff_acceptance=passed\n'
printf 'real_linux_sentinel_count=0\n'
printf 'selected_installation_enabled_before=%s\n' "$enabled"
printf 'selected_installation_enabled_after=%s\n' "$enabled"
printf 'selected_installation_enabled_fingerprint=%s\n' "$selected_enabled_after_state"
printf 'selected_installation_enabled_unchanged=yes\n'
printf 'selected_installation_guard_conf_before=%s\n' "$selected_guard_conf_before_state"
printf 'selected_installation_guard_conf_after=%s\n' "$selected_guard_conf_after_state"
printf 'selected_installation_guard_conf_unchanged=yes\n'
printf 'repository_state_check_count=%s\n' "${#normalized_repos[@]}"
printf 'acceptance_state_unchanged=passed\n'
if [[ "${WSL_GIT_SCAN_GUARD_TEST_MODE:-0}" != "1" ]]; then
  printf 'production_enabled=%s\n' "$enabled"
  printf 'production_enabled_unchanged=yes\n'
fi
cleanup
trap - EXIT INT TERM
printf 'acceptance_cleanup=passed\n'
printf 'runtime_acceptance=passed\n'
