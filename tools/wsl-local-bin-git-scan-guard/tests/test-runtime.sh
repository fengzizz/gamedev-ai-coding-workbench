#!/usr/bin/env bash
set -euo pipefail

package_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
test_root="$(mktemp -d /tmp/wsl-git-scan-guard-test.runtime.XXXXXX)"
windows_repo="$(mktemp -d /mnt/e/wsl-git-scan-guard-runtime.XXXXXX)"
native_repo="$(mktemp -d /tmp/wsl-git-scan-guard-native.XXXXXX)"
test_home="$(mktemp -d)"
trap 'rm -rf -- "$test_root" "$windows_repo" "$native_repo" "$test_home"' EXIT
mkdir -p "$test_root/usr/local/bin" "$test_root/usr/local/libexec/wsl-git-scan-guard" "$test_root/etc/wsl-git-scan-guard" "$test_root/backends" "$test_home/.git-hook/bin"
mkdir -p "$windows_repo/.git" "$native_repo/.git"
spawn_log="$test_root/spawn.log"
args_log="$test_root/args.log"
: > "$spawn_log"
: > "$args_log"

cp "$package_root/scripts/runtime/git-entry.sh" "$test_root/usr/local/bin/git"
cp "$package_root/scripts/runtime/git-scan-guard.sh" "$test_root/usr/local/libexec/wsl-git-scan-guard/git-scan-guard.sh"
cp "$package_root/scripts/runtime/git-diff-policy.sh" "$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh"
cp "$package_root/scripts/runtime/user-git-entry.sh" "$test_home/.git-hook/bin/git"

cat > "$test_root/backends/linux-git" <<'SH'
#!/usr/bin/env bash
printf '%s\n' linux >> "$SPAWN_LOG"
printf 'linux:' >> "$ARGS_LOG"; printf ' <%s>' "$@" >> "$ARGS_LOG"; printf '\n' >> "$ARGS_LOG"
case "${1:-}" in
  --ft04-probe)
    printf 'argc=%s\0' "$#"
    printf '%s\0' "$@"
    printf 'backend\0stderr\n' >&2
    exit 73
    ;;
  --version) printf '%s\n' 'git version linux-test' ;;
  --exec-path) printf '%s\n' '/fake/git-core' ;;
  *) printf 'linux\0payload' ;;
esac
SH
cat > "$test_root/backends/windows-git.exe" <<'SH'
#!/usr/bin/env bash
printf '%s\n' windows >> "$SPAWN_LOG"
printf 'windows:' >> "$ARGS_LOG"; printf ' <%s>' "$@" >> "$ARGS_LOG"; printf '\n' >> "$ARGS_LOG"
if [[ -n "${WSG_TEST_WINDOWS_RECEIPT:-}" ]]; then
  {
    printf 'argc=%s\0' "$#"
    printf '%s\0' "$@"
  } > "$WSG_TEST_WINDOWS_RECEIPT"
fi
if [[ "${WSG_TEST_WINDOWS_STREAM:-0}" == "1" ]]; then
  printf 'ft06-stdout\0payload\n测试'
  printf 'ft06-stderr\0payload\n错误' >&2
  exit 79
elif [[ "${1:-}" == "--version" ]]; then
  printf '%s\n' 'git version 2.45.0.windows.1'
else
  printf 'windows\0payload'
fi
SH
cat > "$test_root/backends/wslpath" <<'SH'
#!/usr/bin/env bash
[[ "${WSG_TEST_WSLPATH_FAIL:-0}" != "1" ]] || exit 77
case "$1" in
  -m)
    value="$2"
    drive="${value:5:1}"
    printf '%s:/%s\n' "${drive^^}" "${value:7}"
    ;;
  *) exit 1 ;;
esac
SH
chmod 0755 "$test_root/backends/"*
chmod 0755 "$test_root/usr/local/bin/git" "$test_root/usr/local/libexec/wsl-git-scan-guard/git-scan-guard.sh" "$test_home/.git-hook/bin/git"
chmod 0644 "$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh"
printf '%s\n' status ls-files diff diff-files diff-index rev-parse version > "$test_root/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt"
cat > "$test_root/etc/wsl-git-scan-guard/guard.conf" <<EOF
SCHEMA_VERSION=1
LINUX_GIT=$test_root/backends/linux-git
WINDOWS_GIT=$test_root/backends/windows-git.exe
WSLPATH=$test_root/backends/wslpath
BUILTIN_COMMANDS=$test_root/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt
AUDIT_MAX_BYTES=4096
AUDIT_GENERATIONS=2
AUDIT_SUPPRESS_SECONDS=30
EOF
chmod 0644 "$test_root/etc/wsl-git-scan-guard/guard.conf" "$test_root/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt"

export WSL_GIT_SCAN_GUARD_TEST_MODE=1
export WSL_GIT_SCAN_GUARD_TEST_ROOT="$test_root"
export HOME="$test_home"
export SPAWN_LOG="$spawn_log"
export ARGS_LOG="$args_log"
system_entry="$test_root/usr/local/bin/git"
user_entry="$test_home/.git-hook/bin/git"

assert_rc() {
  local expected="$1"; shift
  set +e
  "$@" > "$test_root/stdout" 2> "$test_root/stderr"
  actual=$?
  set -e
  [[ "$actual" == "$expected" ]] || { printf 'expected rc %s, got %s: %s\n' "$expected" "$actual" "$*" >&2; exit 1; }
}
spawn_count() { wc -l < "$spawn_log" | tr -d ' '; }
backend_count() { grep -Fxc -- "$1" "$spawn_log" || true; }
expected_hint_for_reason() {
  case "$1" in
    unsupported_windows_diff_shape) printf '%s' 'use a documented common diff shape and place pathspecs after --' ;;
    unsupported_diff_option) printf '%s' 'remove the unsupported option or use a documented allowlisted option' ;;
    unknown_diff_option) printf '%s' 'remove the unknown option and retry with an allowlisted diff shape' ;;
    ambiguous_diff_operand) printf '%s' 'use at most two revisions and place every pathspec after --' ;;
    non_project_diff_scan) printf '%s' 'run the command inside a Git worktree' ;;
    unsupported_no_index_diff) printf '%s' '--no-index is not supported by this guard' ;;
    outside_worktree_path) printf '%s' 'limit every pathspec to the current worktree' ;;
    unsupported_diff_output) printf '%s' 'write output through the caller instead of a Git output option' ;;
    external_diff_disabled) printf '%s' 'remove external diff or textconv settings and retry' ;;
    unsafe_git_environment) printf '%s' 'unset Git semantic override variables and retry' ;;
    unsafe_git_config) printf '%s' 'remove Git config overrides and retry' ;;
    invalid_gitfile) printf '%s' 'repair the linked-worktree gitfile before retrying' ;;
    unsupported_windows_worktree) printf '%s' 'run from a supported main or linked Windows worktree' ;;
    unsupported_windows_path) printf '%s' 'use a path under the current Windows-mounted worktree' ;;
    unsupported_interactive_diff) printf '%s' 'use a non-interactive diff output mode' ;;
    bridge_dependency_unavailable) printf '%s' 'keep the guard disabled until the Windows bridge is repaired' ;;
    filesystem_root_scan|mount_container_scan|drive_root_scan|non_project_status_scan|non_project_untracked_scan|ambiguous_argv|alias_or_unknown_command|unresolved_effective_cwd|unsupported_windows_status_scan|runtime_integrity_error)
      printf '%s' 'use an approved read-only shape or run from a repository'
      ;;
    *) printf 'missing test hint for reason: %s\n' "$1" >&2; return 1 ;;
  esac
}
assert_deny_no_spawn() {
  local reason="$1"; shift
  local before_linux before_windows hint
  before_linux="$(backend_count linux)"
  before_windows="$(backend_count windows)"
  hint="$(expected_hint_for_reason "$reason")"
  assert_rc 128 "$@"
  [[ ! -s "$test_root/stdout" ]]
  python3 - "$test_root/stderr" "$reason" "$hint" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
assert data.count(b"\n") == 1 and data.endswith(b"\n"), data
text = data.decode("utf-8")
assert text.startswith("[wsl-git-scan-guard] action=deny "), text
assert f"reason={sys.argv[2]} " in text, text
assert text.endswith(f' rc=128 hint="{sys.argv[3]}"\n'), text
PY
  [[ "$(backend_count linux)" == "$before_linux" ]]
  [[ "$(backend_count windows)" == "$before_windows" ]]
}
assert_deny_contract() {
  local reason="$1" expected_mode="$2" expected_cwd="$3" secret="$4"
  shift 4
  [[ "${1:-}" == "--" ]] || { printf '%s\n' 'assert_deny_contract requires --' >&2; exit 1; }
  shift
  assert_deny_no_spawn "$reason" "$@"
  python3 - "$test_root/stdout" "$test_root/stderr" "$reason" "$expected_mode" "$expected_cwd" "$(expected_hint_for_reason "$reason")" "$secret" <<'PY'
import sys
stdout = open(sys.argv[1], "rb").read()
stderr = open(sys.argv[2], "rb").read()
expected = (
    f'[wsl-git-scan-guard] action=deny reason={sys.argv[3]} mode={sys.argv[4]} '
    f'cwd={sys.argv[5]} rc=128 hint="{sys.argv[6]}"\n'
).encode()
assert stdout == b"", stdout
assert stderr == expected, (stderr, expected)
secret = sys.argv[7].encode()
if secret:
    assert secret not in stdout + stderr, (secret, stdout, stderr)
PY
}
assert_windows_only() {
  local before_linux before_windows
  before_linux="$(backend_count linux)"
  before_windows="$(backend_count windows)"
  assert_rc 0 "$@"
  [[ "$(backend_count linux)" == "$before_linux" ]]
  [[ "$(backend_count windows)" == "$((before_windows + 1))" ]]
}
ft06_receipt_index=0
last_windows_receipt=""
assert_argv_receipt() {
  local receipt="$1" expected_name="$2"
  local -n expected_ref="$expected_name"
  python3 - "$receipt" "${expected_ref[@]}" <<'PY'
import os
import sys

data = open(sys.argv[1], "rb").read()
expected_args = [os.fsencode(value) for value in sys.argv[2:]]
expected = f"argc={len(expected_args)}".encode() + b"\0" + b"".join(
    value + b"\0" for value in expected_args
)
assert data == expected, (data, expected)
PY
}
assert_windows_argv() {
  local expected_name="$1" receipt before_linux before_windows
  shift
  ((ft06_receipt_index+=1))
  receipt="$test_root/ft06-argv-$ft06_receipt_index.bin"
  before_linux="$(backend_count linux)"
  before_windows="$(backend_count windows)"
  WSG_TEST_WINDOWS_RECEIPT="$receipt" assert_rc 0 "$@"
  [[ "$(backend_count linux)" == "$before_linux" ]]
  [[ "$(backend_count windows)" == "$((before_windows + 1))" ]]
  assert_argv_receipt "$receipt" "$expected_name"
  last_windows_receipt="$receipt"
}
assert_linux_only() {
  local before_linux before_windows
  before_linux="$(backend_count linux)"
  before_windows="$(backend_count windows)"
  assert_rc 0 "$@"
  [[ "$(backend_count linux)" == "$((before_linux + 1))" ]]
  [[ "$(backend_count windows)" == "$before_windows" ]]
}
assert_integrity_no_spawn() {
  local before
  before="$(spawn_count)"
  assert_rc 126 "$@"
  [[ ! -s "$test_root/stdout" ]]
  python3 - "$test_root/stderr" <<'PY'
import sys
assert open(sys.argv[1], "rb").read() == b"[wsl-git-scan-guard] runtime integrity error\n"
PY
  [[ "$(spawn_count)" == "$before" ]]
}
assert_entry_failure_no_spawn() {
  local expected="$1" before
  shift
  before="$(spawn_count)"
  assert_rc 126 "$@"
  [[ ! -s "$test_root/stdout" ]]
  python3 - "$test_root/stderr" "$expected" <<'PY'
import sys
assert open(sys.argv[1], "rb").read() == (sys.argv[2] + "\n").encode()
PY
  [[ "$(spawn_count)" == "$before" ]]
}
assert_fake_owner_integrity() {
  local target="$1" before
  before="$(spawn_count)"
  assert_rc 126 fakeroot -- bash -c 'chown 12345 -- "$1"; exec "$2" --version' _ "$target" "$system_entry"
  [[ ! -s "$test_root/stdout" ]]
  python3 - "$test_root/stderr" <<'PY'
import sys
assert open(sys.argv[1], "rb").read() == b"[wsl-git-scan-guard] runtime integrity error\n"
PY
  [[ "$(spawn_count)" == "$before" ]]
}

assert_rc 0 "$system_entry" --version
grep -q '^git version linux-test$' "$test_root/stdout"
[[ "$(spawn_count)" == "1" ]]

# Disabled is a strict absolute passthrough boundary. Optional enabled-only
# dependencies may be absent, and both entrypoints must preserve argv/output/rc.
mkdir -p "$test_root/path-spoof"
cat > "$test_root/path-spoof/git" <<'SH'
#!/usr/bin/env bash
printf '%s\n' path-spoof >> "$SPAWN_LOG"
exit 99
SH
chmod 0755 "$test_root/path-spoof/git"
mv "$test_root/backends/windows-git.exe" "$test_root/backends/windows-git.saved"
mv "$test_root/backends/wslpath" "$test_root/backends/wslpath.saved"
mv "$test_root/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt" "$test_root/builtin-commands.saved"
mv "$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh" "$test_root/git-diff-policy.disabled-saved"
probe_args=(--ft04-probe 'space value' '测试' '' --looks=option)
before="$(spawn_count)"
assert_rc 73 env PATH="$test_root/path-spoof:$PATH" "$system_entry" "${probe_args[@]}"
cp "$test_root/stdout" "$test_root/system-probe.stdout"
cp "$test_root/stderr" "$test_root/system-probe.stderr"
assert_rc 73 env PATH="$test_root/path-spoof:$PATH" "$user_entry" "${probe_args[@]}"
cmp "$test_root/system-probe.stdout" "$test_root/stdout"
cmp "$test_root/system-probe.stderr" "$test_root/stderr"
python3 - "$test_root/stdout" "$test_root/stderr" "${probe_args[@]}" <<'PY'
import sys
args = [value.encode() for value in sys.argv[3:]]
expected = f"argc={len(args)}".encode() + b"\0" + b"".join(value + b"\0" for value in args)
assert open(sys.argv[1], "rb").read() == expected
assert open(sys.argv[2], "rb").read() == b"backend\0stderr\n"
PY
[[ "$(spawn_count)" == "$((before + 2))" ]]
! grep -q '^path-spoof$' "$spawn_log"

mv "$system_entry" "$test_root/system-entry.saved"
assert_entry_failure_no_spawn '[wsl-git-scan-guard] system entry is unavailable' "$user_entry" --version
ln "$user_entry" "$system_entry"
assert_entry_failure_no_spawn '[wsl-git-scan-guard] recursive user entry rejected' "$user_entry" --version
rm "$system_entry"
mv "$test_root/system-entry.saved" "$system_entry"

guard_path="$test_root/usr/local/libexec/wsl-git-scan-guard/git-scan-guard.sh"
mv "$guard_path" "$test_root/git-scan-guard.saved"
ln "$system_entry" "$guard_path"
assert_entry_failure_no_spawn '[wsl-git-scan-guard] system entry is unavailable' "$system_entry" --version
rm "$guard_path"
mv "$test_root/git-scan-guard.saved" "$guard_path"

linux_backend="$test_root/backends/linux-git"
chmod 0644 "$linux_backend"
assert_integrity_no_spawn "$system_entry" --version
chmod 0755 "$linux_backend"
mv "$linux_backend" "$test_root/backends/linux-git.saved"
assert_integrity_no_spawn "$system_entry" --version
mv "$test_root/backends/linux-git.saved" "$linux_backend"

mv "$test_root/backends/windows-git.saved" "$test_root/backends/windows-git.exe"
mv "$test_root/backends/wslpath.saved" "$test_root/backends/wslpath"
mv "$test_root/builtin-commands.saved" "$test_root/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt"
mv "$test_root/git-diff-policy.disabled-saved" "$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh"
touch "$test_root/etc/wsl-git-scan-guard/enabled"
chmod 0644 "$test_root/etc/wsl-git-scan-guard/enabled"

assert_rc 0 "$system_entry" --exec-path
grep -q '^/fake/git-core$' "$test_root/stdout"
assert_linux_only env -C "$native_repo" "$system_entry" rev-parse --show-toplevel
assert_linux_only env -C "$native_repo" "$system_entry" diff --name-only

assert_deny_no_spawn filesystem_root_scan "$system_entry" -C / status
assert_deny_no_spawn mount_container_scan "$system_entry" -C /mnt status
assert_deny_no_spawn drive_root_scan "$system_entry" -C /mnt/e status
assert_rc 0 "$system_entry" -C / rev-parse --show-toplevel
[[ "$(tail -n 1 "$spawn_log")" == "linux" ]]

tracked=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --renames --porcelain=v1 -z --untracked-files=no)
full=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --no-renames --porcelain=v1 -z --untracked-files=normal)
untracked=(-c core.hooksPath=/dev/null -c core.fsmonitor= ls-files --others --exclude-standard -z)
for mode_name in tracked full untracked; do
  declare -n mode_args="$mode_name"
  assert_windows_only env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" "${mode_args[@]}"
  python3 - "$test_root/stdout" <<'PY'
import sys
assert open(sys.argv[1], "rb").read() == b"windows\0payload"
PY
done
grep -q 'core.hooksPath=NUL' "$args_log"
grep -q -- '--git-dir=E:/' "$args_log"

common_diff_cases=(
  'diff'
  'diff --name-only'
  'diff HEAD'
  'diff HEAD~1 HEAD'
  'diff A..B'
  'diff --cached HEAD -- staged.txt'
  'diff-files --name-status -- Source'
  'diff-index --cached HEAD -- Source'
  'ls-files -mdz -- Source'
)
for serialized in "${common_diff_cases[@]}"; do
  read -r -a diff_args <<<"$serialized"
  assert_windows_only env -C "$windows_repo" "$system_entry" "${diff_args[@]}"
done
absolute_pathspec="$windows_repo/file with space.txt"
assert_rc 0 env -C "$windows_repo" "$system_entry" diff -- "$absolute_pathspec"
grep -Fq "<$absolute_pathspec>" "$args_log" && { printf '%s\n' 'absolute WSL path leaked to Windows argv' >&2; exit 1; }
grep -Fq '<E:/' "$args_log"
grep -Fq '<core.hooksPath=NUL>' "$args_log"
grep -Fq '<core.fsmonitor=>' "$args_log"
grep -Fq '<core.autocrlf=false>' "$args_log"

assert_rc 0 env -C "$windows_repo" "$system_entry" --git-dir="$windows_repo/.git" --work-tree="$windows_repo" diff --name-only
[[ "$(tail -n 1 "$spawn_log")" == "windows" ]]
assert_deny_no_spawn unsafe_git_config env -C "$windows_repo" "$system_entry" --git-dir="$windows_repo/.git" diff
assert_deny_no_spawn unknown_diff_option env -C "$windows_repo" "$system_entry" diff --definitely-unknown
grep -q 'hint="remove the unknown option and retry with an allowlisted diff shape"' "$test_root/stderr"
assert_deny_no_spawn unsupported_no_index_diff env -C "$windows_repo" "$system_entry" diff --no-index a b
assert_deny_no_spawn ambiguous_diff_operand env -C "$windows_repo" "$system_entry" diff one two three
assert_deny_no_spawn outside_worktree_path env -C "$windows_repo" "$system_entry" diff -- ../outside.txt
assert_deny_no_spawn unsupported_diff_option env -C "$windows_repo" "$system_entry" ls-files -mx

# FT-06 exact typed argv rebuild. The fake backend writes a NUL-delimited
# receipt so assertions do not depend on shell-escaped log rendering.
windows_repo_mixed="E:/${windows_repo:7}"
absolute_pathspec_plain="$windows_repo/Source/File.cpp"
absolute_pathspec_unicode="$windows_repo/目录/file with space.txt"
absolute_pathspec_plain_mixed="E:/${absolute_pathspec_plain:7}"
absolute_pathspec_unicode_mixed="E:/${absolute_pathspec_unicode:7}"
relative_pathspec='relative dir/测试*.cpp'
ft06_prefix=(
  --no-pager
  --no-optional-locks
  "--git-dir=$windows_repo_mixed/.git"
  "--work-tree=$windows_repo_mixed"
  -C "$windows_repo_mixed"
  -c core.bare=false
  -c core.hooksPath=NUL
  -c core.fsmonitor=
  -c core.autocrlf=false
)

expected_diff=(
  "${ft06_prefix[@]}"
  diff --no-ext-diff --no-textconv --ignore-submodules=all
  --name-status HEAD~1 HEAD --
  "$absolute_pathspec_plain_mixed" "$absolute_pathspec_unicode_mixed" "$relative_pathspec"
)
assert_windows_argv expected_diff env -C "$windows_repo" "$system_entry" \
  --no-pager --git-dir "$windows_repo/.git" --work-tree="$windows_repo" --no-optional-locks \
  diff --no-ext-diff --name-status --no-textconv --ignore-submodules=all HEAD~1 HEAD -- \
  "$absolute_pathspec_plain" "$absolute_pathspec_unicode" "$relative_pathspec"
python3 - "$last_windows_receipt" "$windows_repo" "$absolute_pathspec_plain" "$absolute_pathspec_unicode" <<'PY'
import os
import sys

data = open(sys.argv[1], "rb").read()
for value in sys.argv[2:]:
    assert os.fsencode(value) not in data, (value, data)
PY

expected_diff_files=(
  "${ft06_prefix[@]}"
  diff-files --no-ext-diff --no-textconv --ignore-submodules=all
  --name-status -- 'Source/File.cpp'
)
assert_windows_argv expected_diff_files env -C "$windows_repo" "$system_entry" \
  --git-dir=.git --work-tree=. diff-files --name-status -- 'Source/File.cpp'

expected_diff_index=(
  "${ft06_prefix[@]}"
  diff-index --no-ext-diff --no-textconv --ignore-submodules=all
  --cached --name-only HEAD -- "$relative_pathspec"
)
assert_windows_argv expected_diff_index env -C "$windows_repo" "$system_entry" \
  diff-index --cached --name-only HEAD -- "$relative_pathspec"

expected_ls_files=(
  "${ft06_prefix[@]}"
  ls-files -mdz -- "$relative_pathspec"
)
assert_windows_argv expected_ls_files env -C "$windows_repo" "$system_entry" \
  ls-files -mdz -- "$relative_pathspec"

assert_deny_no_spawn unsafe_git_config env -C "$windows_repo" "$system_entry" \
  --work-tree="$windows_repo" diff --name-only
assert_deny_no_spawn unsafe_git_config env -C "$windows_repo" "$system_entry" \
  --git-dir="$windows_repo/not-the-gitdir" --work-tree="$windows_repo" diff --name-only
assert_deny_no_spawn unsafe_git_config env -C "$windows_repo" "$system_entry" \
  --git-dir="$windows_repo/.git" --work-tree="$windows_repo/not-the-worktree" diff --name-only

# The same nonzero backend response must preserve exact argv, stdout, stderr,
# embedded NUL bytes and rc through both public entrypoints.
stream_request=(diff --quiet -- "$relative_pathspec")
stream_expected=(
  "${ft06_prefix[@]}"
  diff --no-ext-diff --no-textconv --ignore-submodules=all
  --quiet -- "$relative_pathspec"
)
stream_system_receipt="$test_root/ft06-stream-system.bin"
stream_user_receipt="$test_root/ft06-stream-user.bin"
before_linux="$(backend_count linux)"
before_windows="$(backend_count windows)"
assert_rc 79 env -C "$windows_repo" WSG_TEST_WINDOWS_RECEIPT="$stream_system_receipt" \
  WSG_TEST_WINDOWS_STREAM=1 "$system_entry" "${stream_request[@]}"
cp "$test_root/stdout" "$test_root/ft06-stream-system.stdout"
cp "$test_root/stderr" "$test_root/ft06-stream-system.stderr"
assert_rc 79 env -C "$windows_repo" WSG_TEST_WINDOWS_RECEIPT="$stream_user_receipt" \
  WSG_TEST_WINDOWS_STREAM=1 "$user_entry" "${stream_request[@]}"
[[ "$(backend_count linux)" == "$before_linux" ]]
[[ "$(backend_count windows)" == "$((before_windows + 2))" ]]
assert_argv_receipt "$stream_system_receipt" stream_expected
assert_argv_receipt "$stream_user_receipt" stream_expected
cmp "$stream_system_receipt" "$stream_user_receipt"
cmp "$test_root/ft06-stream-system.stdout" "$test_root/stdout"
cmp "$test_root/ft06-stream-system.stderr" "$test_root/stderr"
python3 - "$test_root/stdout" "$test_root/stderr" <<'PY'
import sys

assert open(sys.argv[1], "rb").read() == "ft06-stdout\0payload\n测试".encode()
assert open(sys.argv[2], "rb").read() == "ft06-stderr\0payload\n错误".encode()
PY

assert_deny_no_spawn unsupported_windows_status_scan env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" status --porcelain
assert_deny_no_spawn unsupported_windows_status_scan env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" "${tracked[@]:0:${#tracked[@]}-1}"
assert_deny_no_spawn unsupported_windows_status_scan env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" "${tracked[@]}" --ignored
tracked_reordered=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --porcelain=v1 --renames -z --untracked-files=no)
assert_deny_no_spawn unsupported_windows_status_scan env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" "${tracked_reordered[@]}"
tracked_value_changed=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor=false status --renames --porcelain=v1 -z --untracked-files=no)
assert_deny_no_spawn unsupported_windows_status_scan env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" "${tracked_value_changed[@]}"
non_project="$(mktemp -d /mnt/e/wsl-git-scan-guard-non-project.XXXXXX)"
trap 'rm -rf -- "$test_root" "$windows_repo" "$native_repo" "$non_project" "${special_repo:-}" "${linked_main:-}" "${linked_repo:-}" "${unsupported_mount:-}" "${unsupported_special:-}" "$test_home"' EXIT
assert_deny_no_spawn non_project_status_scan env -C "$non_project" "$system_entry" status
assert_deny_no_spawn non_project_diff_scan env -C "$non_project" "$system_entry" diff
assert_deny_no_spawn ambiguous_argv "$system_entry" --definitely-unknown status
assert_deny_no_spawn ambiguous_argv "$system_entry" -C
assert_deny_no_spawn ambiguous_argv "$system_entry" -C /path/that/does/not/exist status
assert_deny_no_spawn alias_or_unknown_command env -C "$native_repo" "$system_entry" -c alias.scan=status scan
semantic_vars=(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM GIT_ATTR_SOURCE GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_NAMESPACE GIT_REPLACE_REF_BASE GIT_SHALLOW_FILE GIT_GRAFT_FILE GIT_EXTERNAL_DIFF GIT_DIFF_OPTS GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS)
for semantic_var in "${semantic_vars[@]}"; do
  semantic_secret="ft05-semantic-${semantic_var}-value"
  assert_deny_contract unsafe_git_environment windows-diff "$windows_repo" "$semantic_secret" -- env -C "$windows_repo" "$semantic_var=$semantic_secret" "$system_entry" diff --name-only
done

assert_rc 0 env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$user_entry" "${tracked[@]}"
cp "$test_root/stdout" "$test_root/user-output"
assert_rc 0 env -C "$windows_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" "${tracked[@]}"
cmp "$test_root/user-output" "$test_root/stdout"

special_repo="$(mktemp -d /mnt/e/wsl-git-scan-guard-special.XXXXXX)"
printf '%s\n' 'gitdir: elsewhere' > "$special_repo/.git"
assert_deny_contract unsupported_windows_worktree status-tracked "$special_repo" '' -- env -C "$special_repo" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$system_entry" "${tracked[@]}"
assert_linux_only env -C "$special_repo" "$system_entry" rev-parse --show-toplevel

linked_main="$(mktemp -d /mnt/e/wsl-git-scan-guard-linked-main.XXXXXX)"
linked_repo="$(mktemp -d /mnt/e/wsl-git-scan-guard-linked-worktree.XXXXXX)"
linked_admin="$linked_main/.git/worktrees/test-linked"
mkdir -p "$linked_admin" "$linked_repo/subdir"
printf 'gitdir: %s\n' "$linked_admin" > "$linked_repo/.git"
printf '%s\n' '../..' > "$linked_admin/commondir"
printf '%s\n' "$linked_repo/.git" > "$linked_admin/gitdir"
assert_windows_only env -C "$linked_repo/subdir" "$system_entry" diff --name-only
grep -Fq -- "--git-dir=E:/${linked_admin:7}" "$args_log"
assert_deny_no_spawn invalid_gitfile env -C "$special_repo" "$system_entry" diff

# FT-05 fail-closed matrix. This intentionally verifies routing and diagnostic
# contracts only; exact rebuilt Windows argv belongs to FT-06.
unsupported_mount="$(mktemp -d /mnt/wsl/wsl-git-scan-guard-unsupported.XXXXXX)"
mkdir -p "$unsupported_mount/.git"
unsupported_special="$(mktemp -d /mnt/e/wsl-git-scan-guard-unsupported-worktree.XXXXXX)"
unsupported_admin="$unsupported_special/admin"
mkdir -p "$unsupported_admin"
printf 'gitdir: %s\n' "$unsupported_admin" > "$unsupported_special/.git"

assert_deny_contract filesystem_root_scan none / '' -- "$system_entry" -C / diff --name-only
assert_deny_contract mount_container_scan none /mnt '' -- "$system_entry" -C /mnt diff --name-only
assert_deny_contract drive_root_scan none /mnt/e '' -- "$system_entry" -C /mnt/e diff --name-only
assert_deny_contract non_project_diff_scan diff "$non_project" '' -- env -C "$non_project" "$system_entry" diff --name-only
assert_deny_contract unsupported_windows_path none "$unsupported_mount" '' -- env -C "$unsupported_mount" "$system_entry" diff --name-only
assert_deny_contract invalid_gitfile diff "$special_repo" 'ft05-invalid-gitfile-secret' -- env -C "$special_repo" "$system_entry" diff -- 'ft05-invalid-gitfile-secret'
assert_deny_contract unsupported_windows_worktree diff "$unsupported_special" '' -- env -C "$unsupported_special" "$system_entry" diff --name-only

secret='ft05-unsupported-shape-secret'
assert_deny_contract unsupported_windows_diff_shape windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff --name-only --name-only -- "$secret"
secret='ft05-unsupported-option-secret'
assert_deny_contract unsupported_diff_option windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff "--stat=$secret"
secret='ft05-unknown-option-secret'
assert_deny_contract unknown_diff_option windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff "--$secret"
secret='ft05-ambiguous-operand-secret'
assert_deny_contract ambiguous_diff_operand windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff one two "$secret"
secret='ft05-no-index-secret'
assert_deny_contract unsupported_no_index_diff windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff --no-index "$secret" other
secret='ft05-outside-worktree-secret'
assert_deny_contract outside_worktree_path diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff -- "../$secret"
secret='ft05-output-secret'
assert_deny_contract unsupported_diff_output windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff "--output=$secret"
assert_deny_contract external_diff_disabled windows-diff "$windows_repo" '' -- env -C "$windows_repo" "$system_entry" diff --ext-diff
secret='ft05-config-secret'
assert_deny_contract unsafe_git_config windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" -c "user.ft05=$secret" diff --name-only
secret='ft05-windows-path-secret'
assert_deny_contract unsupported_windows_path diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff -- "C:\\$secret"
secret='ft05-interactive-secret'
assert_deny_contract unsupported_interactive_diff windows-diff "$windows_repo" "$secret" -- env -C "$windows_repo" "$system_entry" diff "--word-diff=$secret"
assert_deny_contract bridge_dependency_unavailable diff "$windows_repo" '' -- env -C "$windows_repo" WSG_TEST_WSLPATH_FAIL=1 "$system_entry" diff --name-only

audit_state_home="$test_root/ft05-audit-state"
mkdir -p "$audit_state_home"
assert_deny_contract unknown_diff_option windows-diff "$windows_repo" '' -- env -C "$windows_repo" XDG_STATE_HOME="$audit_state_home" "$system_entry" diff --ft05-audit-unknown
assert_deny_contract unknown_diff_option windows-diff "$windows_repo" '' -- env -C "$windows_repo" XDG_STATE_HOME="$audit_state_home" "$system_entry" diff --ft05-audit-unknown
[[ "$(wc -l < "$audit_state_home/wsl-git-scan-guard/audit.log")" == "1" ]]
assert_deny_contract unsupported_no_index_diff windows-diff "$windows_repo" '' -- env -C "$windows_repo" XDG_STATE_HOME="$audit_state_home" "$system_entry" diff --no-index left right
[[ "$(wc -l < "$audit_state_home/wsl-git-scan-guard/audit.log")" == "2" ]]
! grep -Fq -- 'ft05-audit-unknown' "$audit_state_home/wsl-git-scan-guard/audit.log"

audit_failure_home="$test_root/ft05-audit-failure"
mkdir -p "$audit_failure_home/wsl-git-scan-guard/audit.lock"
assert_deny_contract unknown_diff_option windows-diff "$windows_repo" '' -- env -C "$windows_repo" XDG_STATE_HOME="$audit_failure_home" "$system_entry" diff --ft05-audit-write-failure

assert_rc 128 env -C "$native_repo" "$system_entry" unknown-external-command
grep -q 'reason=alias_or_unknown_command' "$test_root/stderr"
config_file="$test_root/etc/wsl-git-scan-guard/guard.conf"
cp "$config_file" "$test_root/guard.conf.saved"
printf '%s\n' 'BROKEN=1' >> "$config_file"
assert_integrity_no_spawn "$system_entry" --version
cp "$test_root/guard.conf.saved" "$config_file"
mv "$config_file" "$test_root/guard.conf.actual"
assert_integrity_no_spawn "$system_entry" --version
mv "$test_root/guard.conf.actual" "$config_file"
mv "$config_file" "$test_root/guard.conf.actual"
ln -s "$test_root/guard.conf.actual" "$config_file"
assert_integrity_no_spawn "$system_entry" --version
rm "$config_file"
mv "$test_root/guard.conf.actual" "$config_file"
chmod 0664 "$config_file"
assert_integrity_no_spawn "$system_entry" --version
chmod 0644 "$config_file"
command -v fakeroot >/dev/null || { printf '%s\n' 'fakeroot is required for FT-04 owner checks' >&2; exit 1; }
assert_fake_owner_integrity "$config_file"

enabled_path="$test_root/etc/wsl-git-scan-guard/enabled"
chmod 0664 "$enabled_path"
assert_integrity_no_spawn "$system_entry" --version
chmod 0644 "$enabled_path"
assert_fake_owner_integrity "$enabled_path"
mv "$enabled_path" "$test_root/enabled.actual"
ln -s "$test_root/enabled.actual" "$enabled_path"
assert_integrity_no_spawn "$system_entry" --version
rm "$enabled_path"
ln -s "$test_root/does-not-exist" "$enabled_path"
assert_integrity_no_spawn "$system_entry" --version
rm "$enabled_path"
mv "$test_root/enabled.actual" "$enabled_path"

builtin_path="$test_root/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt"
cp "$builtin_path" "$test_root/builtin-commands.integrity-saved"
rm "$builtin_path"
assert_integrity_no_spawn "$system_entry" --version
ln -s "$test_root/builtin-commands.integrity-saved" "$builtin_path"
assert_integrity_no_spawn "$system_entry" --version
rm "$builtin_path"
cp "$test_root/builtin-commands.integrity-saved" "$builtin_path"
chmod 0664 "$builtin_path"
assert_integrity_no_spawn "$system_entry" --version
chmod 0644 "$builtin_path"
assert_fake_owner_integrity "$builtin_path"

policy_path="$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh"
cp "$policy_path" "$test_root/git-diff-policy.saved"
rm "$policy_path"
assert_integrity_no_spawn "$system_entry" --version
ln -s "$test_root/git-diff-policy.saved" "$policy_path"
assert_integrity_no_spawn "$system_entry" --version
rm "$policy_path"
cp "$test_root/git-diff-policy.saved" "$policy_path"
chmod 0744 "$policy_path"
assert_integrity_no_spawn "$system_entry" --version
chmod 0664 "$policy_path"
assert_integrity_no_spawn "$system_entry" --version
chmod 0000 "$policy_path"
assert_integrity_no_spawn "$system_entry" --version
rm "$policy_path"
cp "$test_root/git-diff-policy.saved" "$policy_path"
chmod 0644 "$policy_path"
assert_fake_owner_integrity "$policy_path"

cat > "$policy_path" <<'SH'
printf 'suppressed policy stdout\n'
printf 'suppressed policy stderr\n' >&2
return 37
SH
chmod 0644 "$policy_path"
assert_integrity_no_spawn "$system_entry" --version

cat > "$policy_path" <<'SH'
printf 'suppressed policy stdout\n'
printf 'suppressed policy stderr\n' >&2
wsg_diff_reset() { wsg_diff_protected=0; }
wsg_diff_classify() { :; }
wsg_diff_parse() { :; }
wsg_diff_resolve_worktree() { :; }
wsg_diff_build_windows_args() { :; }
wsg_diff_hint_for_reason() { :; }
SH
chmod 0644 "$policy_path"
before="$(spawn_count)"
assert_rc 0 "$system_entry" --version
grep -q '^git version linux-test$' "$test_root/stdout"
[[ ! -s "$test_root/stderr" && "$(spawn_count)" == "$((before + 1))" ]]

policy_functions=(wsg_diff_reset wsg_diff_classify wsg_diff_parse wsg_diff_resolve_worktree wsg_diff_build_windows_args wsg_diff_hint_for_reason)
for missing_function in "${policy_functions[@]}"; do
  : > "$policy_path"
  for policy_function in "${policy_functions[@]}"; do
    [[ "$policy_function" == "$missing_function" ]] || printf '%s() { :; }\n' "$policy_function" >> "$policy_path"
  done
  chmod 0644 "$policy_path"
  assert_integrity_no_spawn "$system_entry" --version
done
cp "$test_root/git-diff-policy.saved" "$policy_path"
chmod 0644 "$policy_path"

windows_backend="$test_root/backends/windows-git.exe"
mv "$windows_backend" "$test_root/backends/windows-git.integrity-saved"
assert_integrity_no_spawn "$system_entry" --version
ln -s "$test_root/backends/windows-git.integrity-saved" "$windows_backend"
assert_integrity_no_spawn "$system_entry" --version
rm "$windows_backend"
mv "$test_root/backends/windows-git.integrity-saved" "$windows_backend"
chmod 0644 "$windows_backend"
assert_integrity_no_spawn "$system_entry" --version
chmod 0755 "$windows_backend"

wslpath_backend="$test_root/backends/wslpath"
mv "$wslpath_backend" "$test_root/backends/wslpath.integrity-saved"
assert_integrity_no_spawn "$system_entry" --version
mv "$test_root/backends/wslpath.integrity-saved" "$wslpath_backend"
chmod 0644 "$wslpath_backend"
assert_integrity_no_spawn "$system_entry" --version
chmod 0775 "$wslpath_backend"
assert_integrity_no_spawn "$system_entry" --version
chmod 0755 "$wslpath_backend"
assert_fake_owner_integrity "$wslpath_backend"

chmod 0775 "$guard_path"
assert_entry_failure_no_spawn '[wsl-git-scan-guard] system entry is unavailable' "$system_entry" --version
chmod 0755 "$guard_path"

printf '%s\n' 'assertion_diff_policy_integrity=passed'
printf '%s\n' 'assertion_diff_runtime_deny_contract=passed'
printf '%s\n' 'assertion_diff_runtime_windows_argv=passed'
printf '%s\n' 'assertion_diff_no_linux_fallback=passed'
printf '%s\n' "runtime_tests=passed"
