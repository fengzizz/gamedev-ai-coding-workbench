#!/usr/bin/env bash
set -euo pipefail

deployment_ready=0
case "${1:-}" in
  "") ;;
  --deployment-ready) deployment_ready=1 ;;
  *) printf '%s\n' 'usage: validate-package.sh [--deployment-ready]' >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { printf '%s\n' 'usage: validate-package.sh [--deployment-ready]' >&2; exit 2; }

package_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
main_document="$package_root/Plan_WSL_Local_Bin_Git_Scan_Guard.md"
validation_root="$(mktemp -d)"
test_root="/tmp/wsl-git-scan-guard-test.package-$$"
dry_root="/tmp/wsl-git-scan-guard-test.dry-$$"
integration_test_root="/tmp/wsl-git-scan-guard-test.integration-$$"
accept_mismatch_root="/tmp/wsl-git-scan-guard-test.accept-mismatch-$$"
accept_deny_mismatch_root="/tmp/wsl-git-scan-guard-test.accept-deny-mismatch-$$"
integration_repo="$(mktemp -d /mnt/e/wsl-git-scan-guard-integration.XXXXXX)"
linked_parent="$(mktemp -d /mnt/e/wsl-git-scan-guard-linked.XXXXXX)"
linked_repo="$linked_parent/worktree"
trap 'rm -rf -- "$validation_root" "$test_root" "$dry_root" "$integration_test_root" "$accept_mismatch_root" "$accept_deny_mismatch_root" "$integration_repo" "$linked_parent"' EXIT
mkdir -p "$validation_root/backends" "$validation_root/home"
printf '%s\n' 'export PRESERVE_ME=1' > "$validation_root/home/.profile"
profile_original_sha="$(sha256sum "$validation_root/home/.profile" | cut -d' ' -f1)"

mapfile -d '' root_files < <(find "$package_root" -maxdepth 1 -type f -print0)
if [[ "${#root_files[@]}" -ne 1 || "${root_files[0]}" != "$main_document" ]]; then
  printf '%s\n' 'package root must contain only the main plan document' >&2
  exit 1
fi
printf '%s\n' 'gate_root_layout=passed'

required_files=(
  Plan_WSL_Local_Bin_Git_Scan_Guard.md
  scripts/runtime/git-entry.sh
  scripts/runtime/user-git-entry.sh
  scripts/runtime/activate-user-hook.sh
  scripts/runtime/git-scan-guard.sh
  scripts/runtime/git-diff-policy.sh
  scripts/manage/common.sh
  scripts/manage/manifest-helper.py
  scripts/manage/install-guard.sh
  scripts/manage/enable-guard.sh
  scripts/manage/disable-guard.sh
  scripts/manage/guard-status.sh
  scripts/manage/accept-runtime.sh
  scripts/manage/uninstall-guard.sh
  templates/guard.conf.example
  templates/profile-block.txt
  templates/runtime-readme.txt
  tests/test-runtime.sh
  tests/test-diff-policy.sh
  tests/test-profile-lifecycle.sh
  tests/validate-package.sh
)
for relative in "${required_files[@]}"; do
  [[ -f "$package_root/$relative" && ! -L "$package_root/$relative" ]] || { printf 'required file is missing: %s\n' "$relative" >&2; exit 1; }
  if LC_ALL=C grep -q $'\r' "$package_root/$relative"; then
    printf 'CRLF is not allowed: %s\n' "$relative" >&2
    exit 1
  fi
done
printf '%s\0' "${required_files[@]}" > "$validation_root/validator-required.bin"
python3 -B - "$package_root" "$validation_root/validator-required.bin" <<'PY'
import ast
import re
import sys
from pathlib import Path

package_root = Path(sys.argv[1])
validator_required = [
    item.decode("utf-8")
    for item in Path(sys.argv[2]).read_bytes().split(b"\0")
    if item
]
helper_path = package_root / "scripts/manage/manifest-helper.py"
helper_tree = ast.parse(helper_path.read_text(encoding="utf-8"), filename=str(helper_path))
required_files = None
for node in helper_tree.body:
    if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == "REQUIRED_FILES":
        required_files = ast.literal_eval(node.value)
        break
assert required_files is not None, "manifest-helper.py REQUIRED_FILES was not found"
manifest_paths = [item[0] for item in required_files]
assert sorted(validator_required) == sorted(manifest_paths), (
    "validator required_files and manifest REQUIRED_FILES differ",
    sorted(set(validator_required) - set(manifest_paths)),
    sorted(set(manifest_paths) - set(validator_required)),
)
assert len(manifest_paths) == len(set(manifest_paths)), "duplicate REQUIRED_FILES path"
records = {path: (target, mode) for path, target, mode in required_files}
assert records["scripts/runtime/git-diff-policy.sh"] == (
    "/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh",
    0o644,
)
assert records["tests/test-diff-policy.sh"] == ("package-only", 0o755)

installer = (package_root / "scripts/manage/install-guard.sh").read_text(encoding="utf-8")
substitutions = {
    "$system_entry": "/usr/local/bin/git",
    "$runtime_root": "/usr/local/libexec/wsl-git-scan-guard",
    "$config_root": "/etc/wsl-git-scan-guard",
    "$user_root": "$HOME/.git-hook",
    "$stage": "$STAGE",
}

def parse_specs(name):
    match = re.search(rf"(?ms)^\s*{name}=\(\n(.*?)^\s*\)", installer)
    assert match, f"{name} was not found"
    result = {}
    for raw in match.group(1).splitlines():
        raw = raw.strip()
        if not raw:
            continue
        assert raw.startswith('"') and raw.endswith('"'), (name, raw)
        target, source, mode = raw[1:-1].split("|", 2)
        for old, new in substitutions.items():
            target = target.replace(old, new)
            source = source.replace(old, new)
        assert target not in result, (name, "duplicate target", target)
        result[target] = (source, mode)
    return result

install_specs = parse_specs("system_specs") | parse_specs("user_specs")
manifest_install = {
    target: f"{mode:04o}"
    for _, target, mode in required_files
    if target not in {"package-only", "profile-managed-block"}
}
for target, mode in manifest_install.items():
    assert target in install_specs, ("manifest target missing from install specs", target)
    assert install_specs[target][1] == mode, (
        "manifest/install mode mismatch",
        target,
        mode,
        install_specs[target][1],
    )
allowed_generated = {
    "/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt": "0644",
    "$HOME/.git-hook/managed-profile.path": "0600",
}
assert set(install_specs) == set(manifest_install) | set(allowed_generated), (
    "unexpected or missing install target",
    sorted(set(install_specs) - set(manifest_install) - set(allowed_generated)),
    sorted(set(manifest_install) - set(install_specs)),
)
for target, mode in allowed_generated.items():
    assert install_specs[target][1] == mode, ("generated install mode mismatch", target)
PY

git_root="$(/usr/bin/git --no-optional-locks -C "$package_root" rev-parse --show-toplevel 2>/dev/null || true)"
if [[ -n "$git_root" && "$package_root" == "$git_root/"* ]]; then
  policy_relative="${package_root#"$git_root"/}/scripts/runtime/git-diff-policy.sh"
  policy_index_record="$(/usr/bin/git --no-optional-locks -C "$git_root" ls-files -s -- "$policy_relative")"
  [[ "$policy_index_record" == 100644\ *$'\t'"$policy_relative" ]] || {
    printf '%s\n' 'policy Git index mode must be 100644' >&2
    exit 1
  }
fi
printf '%s\n' 'gate_required_files=passed'

while IFS= read -r -d '' shell_file; do
  bash -n "$shell_file"
  if [[ "$shell_file" != "$package_root/scripts/runtime/git-diff-policy.sh" ]]; then
    [[ -x "$shell_file" ]] || { printf 'shell script is not executable: %s\n' "$shell_file" >&2; exit 1; }
  fi
done < <(find "$package_root" -type f -name '*.sh' -print0)
dash -n "$package_root/scripts/runtime/activate-user-hook.sh"
pycache="$validation_root/pycache"
PYTHONPYCACHEPREFIX="$pycache" python3 -m py_compile "$package_root/scripts/manage/manifest-helper.py"
if grep -R -n -E '(^|[^[:alnum:]_])eval([^[:alnum:]_]|$)|source[[:space:]].*guard[.]conf' "$package_root/scripts" >/dev/null; then
  printf '%s\n' 'runtime or management script contains a forbidden dynamic evaluation path' >&2
  exit 1
fi
printf '%s\n' 'gate_syntax_and_eol=passed'

bash "$package_root/scripts/manage/accept-runtime.sh" --help >/dev/null
printf '%s\n' 'gate_acceptance_cli=passed'

require_receipt() {
  local output="$1" receipt="$2" count
  count="$(grep -Fxc -- "$receipt" <<<"$output" || true)"
  [[ "$count" == "1" ]] || {
    printf 'required test receipt count mismatch: receipt=%s count=%s\n' "$receipt" "$count" >&2
    exit 1
  }
}
require_assertion_count() {
  local output="$1" expected="$2" count
  count="$(grep -c '^assertion_.*=passed$' <<<"$output" || true)"
  [[ "$count" == "$expected" ]] || {
    printf 'unexpected test assertion receipt count: expected=%s actual=%s\n' "$expected" "$count" >&2
    exit 1
  }
}

runtime_output="$(bash "$package_root/tests/test-runtime.sh")"
require_receipt "$runtime_output" 'runtime_tests=passed'
require_receipt "$runtime_output" 'assertion_diff_policy_integrity=passed'
require_receipt "$runtime_output" 'assertion_diff_runtime_deny_contract=passed'
require_receipt "$runtime_output" 'assertion_diff_runtime_windows_argv=passed'
require_receipt "$runtime_output" 'assertion_diff_no_linux_fallback=passed'
require_assertion_count "$runtime_output" 4
printf '%s\n' 'gate_runtime_unit=passed'

policy_output="$(bash "$package_root/tests/test-diff-policy.sh")"
require_receipt "$policy_output" 'diff_policy_tests=passed'
require_receipt "$policy_output" 'assertion_diff_policy_source_only=passed'
require_receipt "$policy_output" 'assertion_diff_parser_matrix=passed'
require_receipt "$policy_output" 'assertion_diff_path_conversion=passed'
require_receipt "$policy_output" 'assertion_diff_linked_worktree=passed'
require_receipt "$policy_output" 'assertion_diff_policy_deny_contract=passed'
require_receipt "$policy_output" 'assertion_diff_policy_windows_argv=passed'
require_assertion_count "$policy_output" 6
printf '%s\n' 'gate_diff_policy_unit=passed'
printf '%s\n' 'gate_diff_policy_source_only=passed'
printf '%s\n' 'gate_diff_policy_integrity=passed'
printf '%s\n' 'gate_diff_parser_matrix=passed'
printf '%s\n' 'gate_diff_path_conversion=passed'
printf '%s\n' 'gate_diff_linked_worktree=passed'
require_receipt "$runtime_output" 'assertion_diff_runtime_deny_contract=passed'
printf '%s\n' 'gate_diff_deny_contract=passed'
require_receipt "$runtime_output" 'assertion_diff_runtime_windows_argv=passed'
printf '%s\n' 'gate_diff_windows_argv=passed'
printf '%s\n' 'gate_diff_no_linux_fallback=passed'

if [[ "${WSL_GIT_SCAN_GUARD_VALIDATOR_SELFTEST:-0}" != "1" ]]; then
  broken_required="$validation_root/broken-required"
  cp -a "$package_root" "$broken_required"
  rm -- "$broken_required/scripts/runtime/git-diff-policy.sh"
  set +e
  broken_output="$(WSL_GIT_SCAN_GUARD_VALIDATOR_SELFTEST=1 bash "$broken_required/tests/validate-package.sh" --deployment-ready 2>&1)"
  broken_rc=$?
  set -e
  [[ "$broken_rc" -ne 0 && "$broken_output" != *"deployment_ready=yes"* ]] || {
    printf '%s\n' 'validator accepted a package with a missing required policy' >&2
    exit 1
  }

  broken_receipt="$validation_root/broken-receipt"
  cp -a "$package_root" "$broken_receipt"
  python3 -B - "$broken_receipt/tests/test-diff-policy.sh" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
data = path.read_bytes()
old = b"assertion_diff_parser_matrix=passed"
assert data.count(old) == 1
path.write_bytes(data.replace(old, b"assertion_diff_parser_matrix=missing"))
PY
  set +e
  broken_output="$(WSL_GIT_SCAN_GUARD_VALIDATOR_SELFTEST=1 bash "$broken_receipt/tests/validate-package.sh" --deployment-ready 2>&1)"
  broken_rc=$?
  set -e
  [[ "$broken_rc" -ne 0 && "$broken_output" != *"deployment_ready=yes"* ]] || {
    printf '%s\n' 'validator accepted a package with a missing assertion receipt' >&2
    exit 1
  }
fi
printf '%s\n' 'gate_validator_failure_contract=passed'

bash "$package_root/tests/test-profile-lifecycle.sh" >/dev/null
printf '%s\n' 'gate_profile_lifecycle=passed'

real_windows_git="$(command -v git.exe 2>/dev/null || true)"
[[ -n "$real_windows_git" && -x "$real_windows_git" ]] || { printf '%s\n' 'Git for Windows is required for the synthetic byte comparison' >&2; exit 1; }
integration_home="$validation_root/integration-home"
integration_linux="$validation_root/backends/integration-linux-git"
mkdir -p "$integration_home"
printf '%s\n' 'export INTEGRATION_PROFILE=1' > "$integration_home/.profile"
cp /usr/bin/git "$integration_linux"
chmod 0755 "$integration_linux"
/usr/bin/git -C "$integration_repo" init -q
printf '%s\n' '*.ignored' > "$integration_repo/.gitignore"
printf '%s\n' 'tracked base' > "$integration_repo/tracked.txt"
printf '%s\n' 'deleted base' > "$integration_repo/deleted.txt"
mkdir -p "$integration_repo/blocked"
printf '%s\n' 'blocked base' > "$integration_repo/blocked/file.txt"
/usr/bin/git -C "$integration_repo" add .gitignore tracked.txt deleted.txt blocked/file.txt
/usr/bin/git -C "$integration_repo" -c user.name=Validator -c user.email=validator@invalid.local commit -qm baseline
/usr/bin/git -C "$integration_repo" worktree add -q --detach "$linked_repo" HEAD
printf '%s\n' 'tracked modified' >> "$integration_repo/tracked.txt"
printf '%s\n' 'staged content' > "$integration_repo/staged.txt"
/usr/bin/git -C "$integration_repo" add staged.txt
rm "$integration_repo/deleted.txt" "$integration_repo/blocked/file.txt"
rmdir "$integration_repo/blocked"
printf '%s\n' 'killed obstruction' > "$integration_repo/blocked"
printf '%s\n' 'untracked with space' > "$integration_repo/untracked file.txt"
printf '%s\n' 'non-ascii' > "$integration_repo/测试.txt"
printf '%s\n' 'ignored' > "$integration_repo/cache.ignored"
integration_env=(
  HOME="$integration_home"
  WSL_GIT_SCAN_GUARD_TEST_MODE=1
  WSL_GIT_SCAN_GUARD_TEST_ROOT="$integration_test_root"
  WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT="$integration_linux"
  WSL_GIT_SCAN_GUARD_TEST_WSLPATH=/usr/bin/wslpath
)
env "${integration_env[@]}" bash "$package_root/scripts/manage/install-guard.sh" \
  --test-root "$integration_test_root" --windows-git "$real_windows_git" >/dev/null
env "${integration_env[@]}" bash "$package_root/scripts/manage/enable-guard.sh" >/dev/null
integration_guard="$integration_test_root/usr/local/bin/git"
windows_repo="$(/usr/bin/wslpath -m "$integration_repo")"
tracked_mode=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --renames --porcelain=v1 -z --untracked-files=no)
full_mode=(-c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --no-renames --porcelain=v1 -z --untracked-files=normal)
untracked_mode=(-c core.hooksPath=/dev/null -c core.fsmonitor= ls-files --others --exclude-standard -z)
for mode_name in tracked_mode full_mode untracked_mode; do
  declare -n mode_args="$mode_name"
  translated_args=()
  for arg in "${mode_args[@]}"; do
    if [[ "$arg" == "core.hooksPath=/dev/null" ]]; then translated_args+=(core.hooksPath=NUL); else translated_args+=("$arg"); fi
  done
  (
    cd "$integration_repo"
    GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 /usr/bin/git "${mode_args[@]}" > "$validation_root/$mode_name.linux"
    GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 "$real_windows_git" \
      --no-optional-locks "--git-dir=$windows_repo/.git" "--work-tree=$windows_repo" -C "$windows_repo" -c core.bare=false \
      "${translated_args[@]}" > "$validation_root/$mode_name.windows"
    env "${integration_env[@]}" GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 \
      "$integration_guard" "${mode_args[@]}" > "$validation_root/$mode_name.guard"
  )
  if ! cmp "$validation_root/$mode_name.linux" "$validation_root/$mode_name.windows"; then
    printf 'synthetic v1 mismatch: mode=%s side=linux-vs-windows\n' "$mode_name" >&2
    exit 1
  fi
  if ! cmp "$validation_root/$mode_name.windows" "$validation_root/$mode_name.guard"; then
    printf 'synthetic v1 mismatch: mode=%s side=windows-vs-guard\n' "$mode_name" >&2
    exit 1
  fi
done
printf '%s\n' 'gate_synthetic_three_mode_byte_comparison=passed'

diff_name_only=(diff --name-only)
diff_name_status=(diff --name-status)
diff_stat=(diff --stat)
diff_patch=(diff --patch)
diff_cached=(diff --cached --name-status HEAD)
diff_one_endpoint=(diff HEAD)
diff_two_endpoints=(diff HEAD HEAD)
diff_range=(diff HEAD..HEAD)
diff_pathspec=(diff -- tracked.txt)
diff_files=(diff-files --name-status -- tracked.txt)
diff_index=(diff-index HEAD -- tracked.txt)
modified_files=(ls-files -m -z -- tracked.txt)
deleted_files=(ls-files -d -z -- deleted.txt)
killed_files=(ls-files -k -z -- blocked/file.txt)
for mode_name in diff_name_only diff_name_status diff_stat diff_patch diff_cached diff_one_endpoint diff_two_endpoints diff_range diff_pathspec diff_files diff_index modified_files deleted_files killed_files; do
  declare -n mode_args="$mode_name"
  command_name="${mode_args[0]}"
  direct_args=("$command_name")
  if [[ "$command_name" != "ls-files" ]]; then direct_args+=(--no-ext-diff --no-textconv --ignore-submodules=all); fi
  direct_args+=("${mode_args[@]:1}")
  (
    cd "$integration_repo"
    /usr/bin/git "${mode_args[@]}" > "$validation_root/$mode_name.linux"
    "$real_windows_git" --no-pager --no-optional-locks \
      "--git-dir=$windows_repo/.git" "--work-tree=$windows_repo" -C "$windows_repo" \
      -c core.bare=false -c core.hooksPath=NUL -c core.fsmonitor= -c core.autocrlf=false \
      "${direct_args[@]}" > "$validation_root/$mode_name.windows"
    env "${integration_env[@]}" "$integration_guard" "${mode_args[@]}" > "$validation_root/$mode_name.guard"
  )
  if ! cmp "$validation_root/$mode_name.linux" "$validation_root/$mode_name.windows"; then
    printf 'synthetic diff mismatch: mode=%s side=linux-vs-windows\n' "$mode_name" >&2
    printf '%s\n' 'linux bytes:' >&2
    od -An -tx1c "$validation_root/$mode_name.linux" >&2
    printf '%s\n' 'windows bytes:' >&2
    od -An -tx1c "$validation_root/$mode_name.windows" >&2
    printf '%s\n' 'linux index debug:' >&2
    /usr/bin/git -C "$integration_repo" ls-files --debug -- .gitignore staged.txt >&2
    printf '%s\n' 'windows index debug:' >&2
    "$real_windows_git" --git-dir="$windows_repo/.git" --work-tree="$windows_repo" -C "$windows_repo" ls-files --debug -- .gitignore staged.txt >&2
    printf '%s\n' 'windows focused patch:' >&2
    "$real_windows_git" --git-dir="$windows_repo/.git" --work-tree="$windows_repo" -C "$windows_repo" -c core.autocrlf=false diff --no-ext-diff --no-textconv -- .gitignore staged.txt >&2
    exit 1
  fi
  if ! cmp "$validation_root/$mode_name.windows" "$validation_root/$mode_name.guard"; then
    printf 'synthetic diff mismatch: mode=%s side=windows-vs-guard\n' "$mode_name" >&2
    exit 1
  fi
done
printf '%s\n' 'gate_synthetic_common_diff_byte_comparison=passed'

cat > "$validation_root/backends/linux-git" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf '%s\n' 'git version linux-test' ;;
  --list-cmds=builtins) printf '%s\n' status ls-files diff diff-files diff-index rev-parse version ;;
  *) printf 'linux\0result' ;;
esac
SH
cat > "$validation_root/backends/windows-git.exe" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then printf '%s\n' 'git version 2.45.0.windows.1'; else printf 'windows\0result'; fi
SH
cat > "$validation_root/backends/wslpath" <<'SH'
#!/usr/bin/env bash
case "$1" in
  -w) printf 'C:\\fake\\git.exe\n' ;;
  -u) printf '/mnt/c/fake/git.exe\n' ;;
  -m)
    value="$2"; drive="${value:5:1}"
    printf '%s:/%s\n' "${drive^^}" "${value:7}"
    ;;
  *) exit 1 ;;
esac
SH
chmod 0755 "$validation_root/backends/"*

test_env=(
  HOME="$validation_root/home"
  WSL_GIT_SCAN_GUARD_TEST_MODE=1
  WSL_GIT_SCAN_GUARD_TEST_ROOT="$test_root"
  WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT="$validation_root/backends/linux-git"
  WSL_GIT_SCAN_GUARD_TEST_WSLPATH="$validation_root/backends/wslpath"
)
dry_env=(
  HOME="$validation_root/home"
  WSL_GIT_SCAN_GUARD_TEST_MODE=1
  WSL_GIT_SCAN_GUARD_TEST_ROOT="$dry_root"
  WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT="$validation_root/backends/linux-git"
  WSL_GIT_SCAN_GUARD_TEST_WSLPATH="$validation_root/backends/wslpath"
)

dry_output="$(env "${dry_env[@]}" bash "$package_root/scripts/manage/install-guard.sh" --dry-run --test-root "$dry_root" --windows-git "$validation_root/backends/windows-git.exe")"
grep -q '^write_count=0$' <<<"$dry_output"
grep -q '^install_result=dry-run$' <<<"$dry_output"
[[ ! -e "$dry_root" ]]
[[ "$(sha256sum "$validation_root/home/.profile" | cut -d' ' -f1)" == "$profile_original_sha" ]]
[[ "$(find "$validation_root/home" -type f | wc -l | tr -d ' ')" == "1" ]]
printf '%s\n' 'gate_installer_dry_run=passed'

install_output="$(env "${test_env[@]}" bash "$package_root/scripts/manage/install-guard.sh" --test-root "$test_root" --windows-git "$validation_root/backends/windows-git.exe")"
grep -q '^install_result=installed$' <<<"$install_output"
grep -q '^enabled=no$' <<<"$install_output"
[[ ! -e "$test_root/etc/wsl-git-scan-guard/enabled" ]]
printf '%s\n' 'gate_test_root_install=passed'

status_output="$(env "${test_env[@]}" bash "$package_root/scripts/manage/guard-status.sh" --strict)"
grep -q '^runtime_status=ok$' <<<"$status_output"
grep -q '^diff_policy_status=ok$' <<<"$status_output"
grep -q '^profile_chain_active=yes$' <<<"$status_output"
grep -q '^system_chain_active=yes$' <<<"$status_output"
grep -q '^enabled=no$' <<<"$status_output"
python3 "$package_root/scripts/manage/manifest-helper.py" validate-pair \
  --system "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json" \
  --user "$validation_root/home/.git-hook/user-manifest.json" >/dev/null
python3 - "$test_root" "$validation_root/home" <<'PY'
import os, stat, sys
from pathlib import Path
test_root, home = map(Path, sys.argv[1:])
expected = {
    test_root / "usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json": 0o644,
    test_root / "usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh": 0o644,
    home / ".git-hook/user-manifest.json": 0o600,
    home / ".git-hook": 0o700,
    home / ".git-hook/backups": 0o700,
}
for path, mode in expected.items():
    assert path.exists() and not path.is_symlink(), path
    assert stat.S_IMODE(path.stat().st_mode) == mode, (path, oct(stat.S_IMODE(path.stat().st_mode)))
PY
printf '%s\n' 'gate_manifest_permissions_status=passed'
python3 - "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json" "$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh" <<'PY'
import json, sys
manifest = json.load(open(sys.argv[1], encoding="utf-8"))
matches = [item for item in manifest["files"] if item["target"] == sys.argv[2]]
assert len(matches) == 1 and matches[0]["mode"] == "0644"
PY
cmp "$package_root/scripts/runtime/git-diff-policy.sh" "$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh"
printf '%s\n' 'gate_diff_policy_lifecycle=passed'

accept_output="$(env "${test_env[@]}" bash "$package_root/scripts/manage/accept-runtime.sh" \
  --repo "$integration_repo" --repo "$linked_repo" --samples 1 --p95-ms 60000)"
require_receipt "$accept_output" 'repository_count=2'
require_receipt "$accept_output" 'main_repository_count=1'
require_receipt "$accept_output" 'linked_repository_count=1'
require_receipt "$accept_output" 'repo_1_workspace=main_worktree'
require_receipt "$accept_output" 'repo_1_selected_mode_count=7'
require_receipt "$accept_output" 'repo_2_workspace=linked_worktree'
require_receipt "$accept_output" 'repo_2_selected_mode_count=4'
require_receipt "$accept_output" 'samples_per_mode=1'
require_receipt "$accept_output" 'dual_entry_pair_count=11'
require_receipt "$accept_output" 'dual_entry_expected_pair_count=11'
require_receipt "$accept_output" 'system_entry_capture_count=11'
require_receipt "$accept_output" 'user_entry_capture_count=11'
require_receipt "$accept_output" 'dual_entry_decision_parity=passed'
require_receipt "$accept_output" 'diff_deny_case_count=10'
require_receipt "$accept_output" 'diff_deny_expected_case_count=10'
require_receipt "$accept_output" 'diff_deny_entry_check_count=20'
require_receipt "$accept_output" 'diff_deny_expected_entry_check_count=20'
require_receipt "$accept_output" 'diff_deny_pair_count=10'
require_receipt "$accept_output" 'diff_deny_windows_backend_spawn_delta=0'
require_receipt "$accept_output" 'diff_deny_linux_backend_spawn_delta=0'
require_receipt "$accept_output" 'diff_deny_contract=passed'
require_receipt "$accept_output" 'diff_deny_dual_entry_parity=passed'
require_receipt "$accept_output" 'diff_deny_backend_sentinels=passed'
require_receipt "$accept_output" 'selected_installation_enabled_unchanged=yes'
require_receipt "$accept_output" 'selected_installation_guard_conf_unchanged=yes'
require_receipt "$accept_output" 'repository_state_check_count=2'
require_receipt "$accept_output" 'repo_1_common_config_unchanged=yes'
require_receipt "$accept_output" 'repo_1_worktree_index_unchanged=yes'
require_receipt "$accept_output" 'repo_2_common_config_unchanged=yes'
require_receipt "$accept_output" 'repo_2_worktree_index_unchanged=yes'
require_receipt "$accept_output" 'acceptance_state_unchanged=passed'
require_receipt "$accept_output" 'acceptance_cleanup=passed'
require_receipt "$accept_output" 'runtime_acceptance=passed'
[[ "$(grep -c '^repo_1_.*_p95_ms=' <<<"$accept_output" || true)" == "7" ]] || {
  printf '%s\n' 'samples=1 acceptance did not report all seven selected-entry p95 values' >&2
  exit 1
}
[[ "$(grep -c '^repo_2_.*_p95_ms=' <<<"$accept_output" || true)" == "4" ]] || {
  printf '%s\n' 'linked acceptance did not report exactly four supported common-diff p95 values' >&2
  exit 1
}
accept_mismatch_variant="$validation_root/accept-mismatch-variant"
accept_mismatch_home="$validation_root/accept-mismatch-home"
mkdir -p "$accept_mismatch_variant" "$accept_mismatch_home"
cp -a "$package_root/." "$accept_mismatch_variant/"
printf '%s\n' 'export ACCEPT_MISMATCH_PROFILE=1' > "$accept_mismatch_home/.profile"
python3 -B - "$accept_mismatch_variant/scripts/runtime/user-git-entry.sh" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
data = path.read_bytes()
old = b"set -euo pipefail\n"
new = old + b"printf '%s\\n' 'synthetic user entry mismatch' >&2\n"
assert data.count(old) == 1
path.write_bytes(data.replace(old, new, 1))
PY
accept_mismatch_env=(
  HOME="$accept_mismatch_home"
  WSL_GIT_SCAN_GUARD_TEST_MODE=1
  WSL_GIT_SCAN_GUARD_TEST_ROOT="$accept_mismatch_root"
  WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT="$validation_root/backends/linux-git"
  WSL_GIT_SCAN_GUARD_TEST_WSLPATH="$validation_root/backends/wslpath"
)
env "${accept_mismatch_env[@]}" bash "$accept_mismatch_variant/scripts/manage/install-guard.sh" \
  --test-root "$accept_mismatch_root" --windows-git "$validation_root/backends/windows-git.exe" >/dev/null
set +e
accept_mismatch_output="$(env "${accept_mismatch_env[@]}" \
  bash "$accept_mismatch_variant/scripts/manage/accept-runtime.sh" \
  --repo "$integration_repo" --samples 1 --p95-ms 60000 2>&1)"
accept_mismatch_rc=$?
set -e
[[ "$accept_mismatch_rc" -ne 0 ]] || {
  printf '%s\n' 'samples=1 acceptance ignored a synthetic user-entry mismatch' >&2
  exit 1
}
grep -q '^error=stderr mismatch .* sample=1 entry=user$' <<<"$accept_mismatch_output" || {
  printf '%s\n' 'samples=1 mismatch did not fail at the user-entry comparison' >&2
  exit 1
}
[[ "$accept_mismatch_output" != *"dual_entry_decision_parity=passed"* ]] || {
  printf '%s\n' 'dual-entry parity passed after a user-entry mismatch' >&2
  exit 1
}
printf '%s\n' 'gate_acceptance_dual_entry_samples_one=passed'

accept_deny_mismatch_variant="$validation_root/accept-deny-mismatch-variant"
accept_deny_mismatch_home="$validation_root/accept-deny-mismatch-home"
mkdir -p "$accept_deny_mismatch_variant" "$accept_deny_mismatch_home"
cp -a "$package_root/." "$accept_deny_mismatch_variant/"
printf '%s\n' 'export ACCEPT_DENY_MISMATCH_PROFILE=1' > "$accept_deny_mismatch_home/.profile"
python3 -B - "$accept_deny_mismatch_variant/scripts/runtime/user-git-entry.sh" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
data = path.read_bytes()
old = b"set -euo pipefail\n"
new = old + b"if [[ \" $* \" == *\" --wsg-acceptance-unknown \"* ]]; then printf '%s\\n' 'synthetic deny mismatch' >&2; fi\n"
assert data.count(old) == 1
path.write_bytes(data.replace(old, new, 1))
PY
accept_deny_mismatch_env=(
  HOME="$accept_deny_mismatch_home"
  WSL_GIT_SCAN_GUARD_TEST_MODE=1
  WSL_GIT_SCAN_GUARD_TEST_ROOT="$accept_deny_mismatch_root"
  WSL_GIT_SCAN_GUARD_TEST_LINUX_GIT="$validation_root/backends/linux-git"
  WSL_GIT_SCAN_GUARD_TEST_WSLPATH="$validation_root/backends/wslpath"
)
env "${accept_deny_mismatch_env[@]}" bash "$accept_deny_mismatch_variant/scripts/manage/install-guard.sh" \
  --test-root "$accept_deny_mismatch_root" --windows-git "$validation_root/backends/windows-git.exe" >/dev/null
set +e
accept_deny_mismatch_output="$(env "${accept_deny_mismatch_env[@]}" \
  bash "$accept_deny_mismatch_variant/scripts/manage/accept-runtime.sh" \
  --repo "$integration_repo" --samples 1 --p95-ms 60000 2>&1)"
accept_deny_mismatch_rc=$?
set -e
[[ "$accept_deny_mismatch_rc" -ne 0 ]] || {
  printf '%s\n' 'samples=1 acceptance ignored a synthetic diff-deny mismatch' >&2
  exit 1
}
grep -q '^error=diff deny contract failed .* case=unknown_option entry=user$' <<<"$accept_deny_mismatch_output" || {
  printf '%s\n' 'diff-deny mismatch did not fail at the user-entry contract' >&2
  exit 1
}
[[ "$accept_deny_mismatch_output" != *"diff_deny_contract=passed"* && \
  "$accept_deny_mismatch_output" != *"diff_deny_dual_entry_parity=passed"* && \
  "$accept_deny_mismatch_output" != *"diff_deny_backend_sentinels=passed"* ]] || {
  printf '%s\n' 'diff-deny acceptance printed passed after an entry mismatch' >&2
  exit 1
}
printf '%s\n' 'gate_acceptance_diff_deny_sentinels=passed'

policy_path="$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh"
policy_backup="$validation_root/git-diff-policy.installed"
cp -- "$policy_path" "$policy_backup"
printf '%s\n' '# validator policy tamper' >> "$policy_path"
set +e
tampered_status="$(env "${test_env[@]}" bash "$package_root/scripts/manage/guard-status.sh" --strict 2>&1)"
tampered_status_rc=$?
tampered_enable="$(env "${test_env[@]}" bash "$package_root/scripts/manage/enable-guard.sh" 2>&1)"
tampered_enable_rc=$?
tampered_accept="$(env "${test_env[@]}" bash "$package_root/scripts/manage/accept-runtime.sh" \
  --repo "$integration_repo" --samples 1 --p95-ms 60000 2>&1)"
tampered_accept_rc=$?
set -e
[[ "$tampered_status_rc" -ne 0 && "$tampered_enable_rc" -ne 0 && "$tampered_accept_rc" -ne 0 ]]
grep -q '^diff_policy_status=mismatch$' <<<"$tampered_status"
grep -q '^runtime_status=error$' <<<"$tampered_status"
grep -q '^diff_policy_status=mismatch$' <<<"$tampered_accept"
grep -q '^runtime_status=error$' <<<"$tampered_accept"
grep -q '^error=strict status preflight failed: rc=' <<<"$tampered_accept"
[[ ! -e "$test_root/etc/wsl-git-scan-guard/enabled" ]]
install -m 0644 -- "$policy_backup" "$policy_path"
env "${test_env[@]}" bash "$package_root/scripts/manage/guard-status.sh" --strict >/dev/null
printf '%s\n' 'gate_diff_policy_integrity_rejection=passed'
grep -Fq "trap 'handle_signal INT 130' INT" "$package_root/scripts/manage/accept-runtime.sh"
grep -Fq "trap 'handle_signal TERM 143' TERM" "$package_root/scripts/manage/accept-runtime.sh"
grep -Fq 'error=acceptance interrupted: signal=%s pid=%s cleanup=completed' "$package_root/scripts/manage/accept-runtime.sh"
printf '%s\n' 'gate_acceptance_state_linked_cleanup=passed'

baseline_system_sha="$(sha256sum "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json" | cut -d' ' -f1)"
baseline_user_sha="$(sha256sum "$validation_root/home/.git-hook/user-manifest.json" | cut -d' ' -f1)"
baseline_profile_sha="$(sha256sum "$validation_root/home/.profile" | cut -d' ' -f1)"
baseline_policy_sha="$(sha256sum "$policy_path" | cut -d' ' -f1)"
variant="$validation_root/package-variant"
mkdir -p "$variant"
cp -a "$package_root/." "$variant/"
printf '%s\n' 'Validation release variant.' >> "$variant/templates/runtime-readme.txt"
printf '%s\n' '# validation policy rollback variant' >> "$variant/scripts/runtime/git-diff-policy.sh"
for point in system_stage system_publish user_publish profile_write manifest_publish; do
  set +e
  env "${test_env[@]}" WSL_GIT_SCAN_GUARD_FAIL_AFTER="$point" \
    bash "$variant/scripts/manage/install-guard.sh" --test-root "$test_root" --windows-git "$validation_root/backends/windows-git.exe" >/dev/null 2>&1
  failure_rc=$?
  set -e
  [[ "$failure_rc" -ne 0 ]] || { printf 'failure injection unexpectedly passed: %s\n' "$point" >&2; exit 1; }
  [[ "$(sha256sum "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json" | cut -d' ' -f1)" == "$baseline_system_sha" ]]
  [[ "$(sha256sum "$validation_root/home/.git-hook/user-manifest.json" | cut -d' ' -f1)" == "$baseline_user_sha" ]]
  [[ "$(sha256sum "$validation_root/home/.profile" | cut -d' ' -f1)" == "$baseline_profile_sha" ]]
  [[ "$(sha256sum "$policy_path" | cut -d' ' -f1)" == "$baseline_policy_sha" ]]
  [[ ! -e "$test_root/etc/wsl-git-scan-guard/enabled" ]]
  python3 "$package_root/scripts/manage/manifest-helper.py" validate-pair \
    --system "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json" \
    --user "$validation_root/home/.git-hook/user-manifest.json" >/dev/null
done
printf '%s\n' 'gate_failure_auto_rollback=passed'

before_timestamp="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["installedAtUtc"])' "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json")"
unchanged_output="$(env "${test_env[@]}" bash "$package_root/scripts/manage/install-guard.sh" --test-root "$test_root" --windows-git "$validation_root/backends/windows-git.exe")"
grep -q '^install_result=unchanged$' <<<"$unchanged_output"
after_timestamp="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["installedAtUtc"])' "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json")"
[[ "$before_timestamp" == "$after_timestamp" ]]
printf '%s\n' 'gate_idempotent_install=passed'

env "${test_env[@]}" bash "$package_root/scripts/manage/enable-guard.sh" >/dev/null
[[ -f "$test_root/etc/wsl-git-scan-guard/enabled" ]]
env "${test_env[@]}" bash "$package_root/scripts/manage/disable-guard.sh" >/dev/null
[[ ! -e "$test_root/etc/wsl-git-scan-guard/enabled" ]]
printf '%s\n' 'gate_enable_disable=passed'

uninstall_dry="$(env "${test_env[@]}" bash "$package_root/scripts/manage/uninstall-guard.sh" --dry-run --test-root "$test_root")"
grep -q '^write_count=0$' <<<"$uninstall_dry"
printf '%s\n' 'preserve system content' > "$test_root/usr/local/libexec/wsl-git-scan-guard/unmanaged.keep"
printf '%s\n' 'preserve user content' > "$validation_root/home/.git-hook/unmanaged.keep"
env "${test_env[@]}" bash "$package_root/scripts/manage/uninstall-guard.sh" --test-root "$test_root" >/dev/null
[[ ! -e "$test_root/usr/local/bin/git" ]]
[[ ! -e "$test_root/usr/local/libexec/wsl-git-scan-guard/runtime-manifest.json" ]]
[[ ! -e "$test_root/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh" ]]
[[ ! -e "$validation_root/home/.git-hook/bin/git" ]]
[[ ! -e "$validation_root/home/.git-hook/user-manifest.json" ]]
[[ -f "$test_root/usr/local/libexec/wsl-git-scan-guard/unmanaged.keep" ]]
[[ -f "$validation_root/home/.git-hook/unmanaged.keep" ]]
[[ "$(sha256sum "$validation_root/home/.profile" | cut -d' ' -f1)" == "$profile_original_sha" ]]
find "$validation_root/home/.git-hook/backups" -type f -name '*.bak' -print -quit | grep -q .
printf '%s\n' 'gate_layered_uninstall=passed'

if find "$package_root" -type d -name '__pycache__' -print -quit | grep -q .; then
  printf '%s\n' 'generated __pycache__ exists in the source package' >&2
  exit 1
fi
if find "$package_root" -type f \( -name '*.tmp' -o -name 'runtime-manifest.json' -o -name 'user-manifest.json' -o -name 'audit.log*' \) -print -quit | grep -q .; then
  printf '%s\n' 'generated runtime artifact exists in the source package' >&2
  exit 1
fi
printf '%s\n' 'gate_no_artifacts=passed'
printf '%s\n' 'package_validation=passed'
if [[ "$deployment_ready" == "1" ]]; then printf '%s\n' 'deployment_ready=yes'; fi
