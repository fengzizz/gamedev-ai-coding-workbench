#!/usr/bin/env bash
set -euo pipefail

package_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
helper="$package_root/scripts/manage/manifest-helper.py"
block="$package_root/templates/profile-block.txt"
common="$package_root/scripts/manage/common.sh"
activate="$package_root/scripts/runtime/activate-user-hook.sh"
user_entry_source="$package_root/scripts/runtime/user-git-entry.sh"
status_script="$package_root/scripts/manage/guard-status.sh"
install_script="$package_root/scripts/manage/install-guard.sh"
uninstall_script="$package_root/scripts/manage/uninstall-guard.sh"
test_root="$(mktemp -d)"
status_test_root=""

cleanup() {
  rm -rf -- "$test_root"
  if [[ -n "$status_test_root" ]]; then
    rm -rf -- "$status_test_root"
  fi
}
trap cleanup EXIT

fail() {
  printf 'error=%s\n' "$1" >&2
  exit 1
}

json_field() {
  python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"
}

marker_count() {
  local marker="$1" path="$2"
  tr -d '\r' < "$path" | grep -Fxc "$marker" || true
}

exercise_profile() {
  local name="$1" expected_eol="$2" expected_clean_content="$3" expected_prefix_content="$4"
  local profile="$test_root/$name" backup="$test_root/backups/$name.bak"
  local second_backup="$test_root/backups/$name.second.bak"
  local original="$test_root/$name.original" expected_clean="$test_root/$name.clean"
  local expected_prefix="$test_root/$name.prefix" plan installed second
  local original_mode original_hash installed_hash backup_hash

  cp -- "$profile" "$original"
  printf '%b' "$expected_clean_content" > "$expected_clean"
  printf '%b' "$expected_prefix_content" > "$expected_prefix"
  original_mode="$(stat -c '%a' -- "$profile")"
  original_hash="$(sha256sum "$profile" | cut -d' ' -f1)"

  plan="$(python3 "$helper" profile-plan --profile "$profile" --block "$block" --backup "$backup")"
  [[ "$(json_field eol <<<"$plan")" == "$expected_eol" ]] || fail "$name profile-plan EOL mismatch"
  [[ "$(json_field blockCount <<<"$plan")" == "1" ]] || fail "$name planned block count mismatch"

  installed="$(python3 "$helper" profile-install --profile "$profile" --block "$block" --backup "$backup")"
  [[ "$(json_field result <<<"$installed")" == "installed" ]] || fail "$name first install result mismatch"
  [[ "$(marker_count '# >>> wsl-git-scan-guard >>>' "$profile")" == "1" ]] || fail "$name first begin count mismatch"
  [[ "$(marker_count '# <<< wsl-git-scan-guard <<<' "$profile")" == "1" ]] || fail "$name first end count mismatch"
  [[ "$(stat -c '%a' -- "$profile")" == "$original_mode" ]] || fail "$name mode changed"
  [[ -f "$backup" && "$(stat -c '%a' -- "$backup")" == "600" ]] || fail "$name backup contract mismatch"

  python3 - "$profile" "$block" "$expected_eol" "$expected_clean" "$expected_prefix" <<'PY'
import sys
from pathlib import Path

profile, block_path, eol_name, clean_path, prefix_path = map(Path, sys.argv[1:])
data = profile.read_bytes()
eol = b"\r\n" if str(eol_name) == "crlf" else b"\n"
block = block_path.read_bytes().replace(b"\r\n", b"\n").replace(b"\n", eol)
if not block.endswith(eol):
    block += eol
clean = clean_path.read_bytes()
prefix = prefix_path.read_bytes()
if not clean.startswith(prefix):
    raise SystemExit("invalid independent expected fixture")
expected = prefix + block + clean[len(prefix):]
if data != expected:
    raise SystemExit("installed profile bytes differ from independent expectation")
PY

  installed_hash="$(sha256sum "$profile" | cut -d' ' -f1)"
  second="$(python3 "$helper" profile-install --profile "$profile" --block "$block" --backup "$second_backup")"
  [[ "$(json_field result <<<"$second")" == "unchanged" ]] || fail "$name reinstall was not unchanged"
  [[ "$(json_field blockCount <<<"$second")" == "1" ]] || fail "$name reinstall block count mismatch"
  [[ "$(sha256sum "$profile" | cut -d' ' -f1)" == "$installed_hash" ]] || fail "$name reinstall changed bytes"
  [[ ! -e "$second_backup" ]] || fail "$name reinstall created an unnecessary backup"

  backup_hash="$(sha256sum "$backup" | cut -d' ' -f1)"
  python3 "$helper" profile-restore --profile "$profile" --backup "$backup" --expected-profile-sha "$installed_hash" --expected-backup-sha "$backup_hash"
  cmp -s -- "$profile" "$original" || fail "$name restore did not recover exact original bytes"
  [[ "$(sha256sum "$profile" | cut -d' ' -f1)" == "$original_hash" ]] || fail "$name restore hash mismatch"
}

printf '' > "$test_root/empty"
chmod 0600 "$test_root/empty"
exercise_profile empty lf '' ''
[[ "$(marker_count '# >>> wsl-git-scan-guard >>>' "$test_root/empty")" == "0" ]] || fail "empty profile lifecycle did not end at zero blocks"

printf '%b' 'export KEEP=1\nreturn 0\n' > "$test_root/lf"
chmod 0640 "$test_root/lf"
exercise_profile lf lf 'export KEEP=1\nreturn 0\n' 'export KEEP=1\n'

printf '%b' 'export KEEP=1\r\nexec true\r\n' > "$test_root/crlf"
chmod 0600 "$test_root/crlf"
exercise_profile crlf crlf 'export KEEP=1\r\nexec true\r\n' 'export KEEP=1\r\n'

printf '%s' 'export KEEP=1' > "$test_root/no-newline"
chmod 0600 "$test_root/no-newline"
exercise_profile no-newline lf 'export KEEP=1\n' 'export KEEP=1\n'

printf '%b' 'export BEFORE=1\nexec true\nexport AFTER=1\n' > "$test_root/exec"
chmod 0600 "$test_root/exec"
exercise_profile exec lf 'export BEFORE=1\nexec true\nexport AFTER=1\n' 'export BEFORE=1\n'

printf '%b' '# >>> wsl-git-scan-guard >>\nexport PARTIAL_MARKER=1\n' > "$test_root/partial-marker"
chmod 0600 "$test_root/partial-marker"
exercise_profile partial-marker lf '# >>> wsl-git-scan-guard >>\nexport PARTIAL_MARKER=1\n' '# >>> wsl-git-scan-guard >>\nexport PARTIAL_MARKER=1\n'

python3 - "$test_root/multiple-blocks" "$block" <<'PY'
import sys
from pathlib import Path

profile = Path(sys.argv[1])
block = Path(sys.argv[2]).read_bytes()
profile.write_bytes(b"export A=1\n" + block + b"export B=2\n" + block + b"exec true\n")
PY
chmod 0600 "$test_root/multiple-blocks"
exercise_profile multiple-blocks lf 'export A=1\nexport B=2\nexec true\n' 'export A=1\nexport B=2\n'

assert_malformed_rejected() {
  local name="$1" content="$2"
  local profile="$test_root/$name" backup="$test_root/$name.bak"
  local original_hash rc
  printf '%b' "$content" > "$profile"
  original_hash="$(sha256sum "$profile" | cut -d' ' -f1)"
  set +e
  python3 "$helper" profile-plan --profile "$profile" --block "$block" --backup "$backup" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" == "1" ]] || fail "$name malformed plan was accepted"
  set +e
  python3 "$helper" profile-install --profile "$profile" --block "$block" --backup "$backup" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" == "1" ]] || fail "$name malformed install was accepted"
  [[ "$(sha256sum "$profile" | cut -d' ' -f1)" == "$original_hash" ]] || fail "$name malformed profile was modified"
  [[ ! -e "$backup" ]] || fail "$name malformed profile created a backup"
}

assert_malformed_rejected nested '# >>> wsl-git-scan-guard >>>\n# >>> wsl-git-scan-guard >>>\n# <<< wsl-git-scan-guard <<<\n# <<< wsl-git-scan-guard <<<\n'
assert_malformed_rejected orphan-end '# <<< wsl-git-scan-guard <<<\n'
assert_malformed_rejected unterminated '# >>> wsl-git-scan-guard >>>\n'
printf '%s\n' 'assertion_profile_bytes_and_markers=passed'

selection_home="$test_root/selection-home"
mkdir -p "$selection_home"
select_profile() {
  HOME="$selection_home" bash -c '
    source "$1"
    managed_home="$HOME"
    guard_select_profile
    printf "%s\n" "$managed_profile"
  ' bash "$common"
}
[[ "$(select_profile)" == "$selection_home/.profile" ]] || fail "missing-profile selection mismatch"
printf '%s\n' 'profile' > "$selection_home/.profile"
[[ "$(select_profile)" == "$selection_home/.profile" ]] || fail ".profile selection mismatch"
printf '%s\n' 'login' > "$selection_home/.bash_login"
[[ "$(select_profile)" == "$selection_home/.bash_login" ]] || fail ".bash_login precedence mismatch"
printf '%s\n' 'bash-profile' > "$selection_home/.bash_profile"
[[ "$(select_profile)" == "$selection_home/.bash_profile" ]] || fail ".bash_profile precedence mismatch"
rm -f -- "$selection_home/.bash_profile"
ln -s -- "$selection_home/.profile" "$selection_home/.bash_profile"
set +e
selection_error="$(select_profile 2>&1)"
selection_rc=$?
set -e
[[ "$selection_rc" == "2" && "$selection_error" == "error=managed profile is not a regular file" ]] || fail "unsafe profile selection was not rejected"
printf '%s\n' 'assertion_profile_selection=passed'

activation_home="$test_root/activation-home"
mkdir -p "$activation_home/.git-hook/bin"
HOME="$activation_home" PATH=":$activation_home/.git-hook/bin:/usr/bin::/bin:$activation_home/.git-hook/bin:" /bin/sh -c '
  . "$1"
  . "$1"
  expected="$HOME/.git-hook/bin::/usr/bin::/bin:"
  [ "$PATH" = "$expected" ]
' sh "$activate" || fail "PATH activation did not preserve and deduplicate exact entries"
HOME="$activation_home" PATH="" /bin/sh -c '
  . "$1"
  . "$1"
  [ "$PATH" = "$HOME/.git-hook/bin:" ]
' sh "$activate" || fail "empty PATH activation did not preserve its empty entry"
printf '%s\n' 'assertion_profile_path_activation=passed'

entry_root="$test_root/entry-root"
entry_home="$test_root/entry-home"
system_entry="$entry_root/usr/local/bin/git"
user_entry="$entry_home/.git-hook/bin/git"
mkdir -p "$(dirname -- "$system_entry")" "$(dirname -- "$user_entry")"
cp -- "$user_entry_source" "$user_entry"
chmod 0755 "$user_entry"
printf '%s\n' '#!/usr/bin/env bash' 'printf '"'"'system-entry\0'"'"'' 'printf '"'"'%s\0'"'"' "$@"' 'printf '"'"'system-error\0'"'"' >&2' 'exit 73' > "$system_entry"
chmod 0755 "$system_entry"
set +e
WSL_GIT_SCAN_GUARD_TEST_MODE=1 WSL_GIT_SCAN_GUARD_TEST_ROOT="$entry_root" "$user_entry" 'arg space' '非ASCII' '' >"$test_root/entry.stdout" 2>"$test_root/entry.stderr"
entry_rc=$?
set -e
[[ "$entry_rc" == "73" ]] || fail "user entry did not preserve system-entry rc"
{
  printf 'system-entry\0'
  printf '%s\0' 'arg space' '非ASCII' ''
} > "$test_root/entry.stdout.expected"
printf 'system-error\0' > "$test_root/entry.stderr.expected"
cmp -s "$test_root/entry.stdout" "$test_root/entry.stdout.expected" || fail "user entry changed stdout or argv bytes"
cmp -s "$test_root/entry.stderr" "$test_root/entry.stderr.expected" || fail "user entry changed stderr bytes"
rm -f -- "$system_entry"
set +e
WSL_GIT_SCAN_GUARD_TEST_MODE=1 WSL_GIT_SCAN_GUARD_TEST_ROOT="$entry_root" "$user_entry" probe >"$test_root/entry-fail.stdout" 2>"$test_root/entry-fail.stderr"
entry_rc=$?
set -e
[[ "$entry_rc" == "126" ]] || fail "unavailable system entry did not return rc126"
[[ ! -s "$test_root/entry-fail.stdout" ]] || fail "unavailable system entry wrote stdout"
printf '%s\n' '[wsl-git-scan-guard] system entry is unavailable' > "$test_root/entry-fail.stderr.expected"
cmp -s "$test_root/entry-fail.stderr" "$test_root/entry-fail.stderr.expected" || fail "unavailable system entry diagnostic mismatch"
printf '%s\n' 'assertion_user_system_entry_chain=passed'

status_test_root="$(mktemp -d /tmp/wsl-git-scan-guard-test.ft07.XXXXXX)"
status_home="$status_test_root/home"
status_linux="$status_test_root/backends/linux-git"
status_windows="$status_test_root/backends/git.exe"
mkdir -p "$status_home" "$(dirname -- "$status_linux")"
printf '%s\n' 'export STATUS_KEEP=1' > "$status_home/.profile"
status_profile_original="$test_root/status-profile.original"
cp -- "$status_home/.profile" "$status_profile_original"
printf '%s\n' '#!/usr/bin/env bash' 'case "${1:-}" in' '  --version) printf "%s\n" "git version 2.45.0" ;;' '  --list-cmds=builtins) printf "%s\n" status ls-files diff diff-files diff-index rev-parse version ;;' '  *) exit 0 ;;' 'esac' > "$status_linux"
printf '%s\n' '#!/usr/bin/env bash' 'if [[ "${1:-}" == "--version" ]]; then' '  printf "%s\n" "git version 2.45.0.windows.1"' '  exit 0' 'fi' 'exit 0' > "$status_windows"
chmod 0755 "$status_linux" "$status_windows"

status_env=(
  HOME="$status_home"
  WSL_GIT_SCAN_GUARD_TEST_MODE=1
  WSL_GIT_SCAN_GUARD_TEST_ROOT="$status_test_root"
)
install_env=(
  "${status_env[@]}"
  WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT="$status_linux"
  WSL_GIT_SCAN_GUARD_TEST_WSLPATH=/usr/bin/wslpath
)
env "${install_env[@]}" bash "$install_script" --test-root "$status_test_root" --windows-git "$status_windows" > "$test_root/status-install.out"
[[ "$(marker_count '# >>> wsl-git-scan-guard >>>' "$status_home/.profile")" == "1" ]] || fail "first install profile block count mismatch"
env "${install_env[@]}" bash "$install_script" --test-root "$status_test_root" --windows-git "$status_windows" > "$test_root/status-reinstall.out"
grep -Fxq 'install_result=unchanged' "$test_root/status-reinstall.out" || fail "reinstall did not report unchanged"
[[ "$(marker_count '# >>> wsl-git-scan-guard >>>' "$status_home/.profile")" == "1" ]] || fail "reinstall profile block count mismatch"

status_output="$(env "${status_env[@]}" bash "$status_script")"
grep -Fxq "profile_path_resolution=$status_home/.git-hook/bin/git" <<<"$status_output" || fail "baseline profile resolution mismatch"
grep -Fxq 'profile_chain_active=yes' <<<"$status_output" || fail "baseline profile chain inactive"
grep -Fxq "standard_path_resolution=$status_test_root/usr/local/bin/git" <<<"$status_output" || fail "baseline system resolution mismatch"
grep -Fxq 'system_chain_active=yes' <<<"$status_output" || fail "baseline system chain inactive"
grep -Fxq 'runtime_status=ok' <<<"$status_output" || fail "baseline status was not healthy"

status_profile_installed="$test_root/status-profile.installed"
cp -- "$status_home/.profile" "$status_profile_installed"
printf '%s\n' 'PATH=/usr/bin:/bin' >> "$status_home/.profile"
set +e
status_output="$(env "${status_env[@]}" bash "$status_script" 2>"$test_root/status-profile-negative.err")"
status_rc=$?
set -e
[[ "$status_rc" == "1" ]] || fail "broken profile chain status did not fail"
grep -Fxq 'profile_chain_active=no' <<<"$status_output" || fail "broken profile chain was not reported"
grep -Fxq 'runtime_status=error' <<<"$status_output" || fail "broken profile chain did not make runtime unhealthy"
cp -- "$status_profile_installed" "$status_home/.profile"

printf '%s\n' '# <<< wsl-git-scan-guard <<<' '# >>> wsl-git-scan-guard >>>' > "$status_home/.profile"
set +e
status_output="$(env "${status_env[@]}" bash "$status_script" 2>"$test_root/status-marker-negative.err")"
status_rc=$?
set -e
[[ "$status_rc" == "1" ]] || fail "orphan/reversed marker status did not fail"
grep -Fxq 'profile_block_count=1' <<<"$status_output" || fail "invalid marker begin count mismatch"
grep -Fxq 'profile_block_status=invalid' <<<"$status_output" || fail "orphan/reversed marker was not reported invalid"
cp -- "$status_profile_installed" "$status_home/.profile"

status_system_entry="$status_test_root/usr/local/bin/git"
mv -- "$status_system_entry" "$status_system_entry.saved"
set +e
status_output="$(env "${status_env[@]}" bash "$status_script" 2>"$test_root/status-system-negative.err")"
status_rc=$?
set -e
[[ "$status_rc" == "1" ]] || fail "broken system chain status did not fail"
grep -Fxq 'system_chain_active=no' <<<"$status_output" || fail "broken system chain was not reported"
grep -Fxq 'runtime_status=error' <<<"$status_output" || fail "broken system chain did not make runtime unhealthy"
mv -- "$status_system_entry.saved" "$status_system_entry"

env "${status_env[@]}" bash "$uninstall_script" --test-root "$status_test_root" > "$test_root/status-uninstall.out"
[[ "$(marker_count '# >>> wsl-git-scan-guard >>>' "$status_home/.profile")" == "0" ]] || fail "uninstall profile block count mismatch"
cmp -s -- "$status_home/.profile" "$status_profile_original" || fail "uninstall did not restore exact profile bytes"
printf '%s\n' 'assertion_status_path_chains=passed'
printf '%s\n' 'assertion_profile_install_reinstall_uninstall=passed'
printf '%s\n' 'profile_lifecycle_tests=passed'
