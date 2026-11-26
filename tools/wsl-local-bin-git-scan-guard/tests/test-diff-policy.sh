#!/usr/bin/env bash
set -euo pipefail

package_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
policy="$package_root/scripts/runtime/git-diff-policy.sh"
test_root="$(mktemp -d /mnt/e/wsl-git-scan-guard-policy.XXXXXX)"
cross_drive_root=""
cleanup() {
  rm -rf -- "$test_root"
  [[ -z "$cross_drive_root" ]] || rm -rf -- "$cross_drive_root"
}
trap cleanup EXIT

source_sandbox="$test_root/source-sandbox"
mkdir -p "$source_sandbox/cwd" "$source_sandbox/home" "$source_sandbox/tmp"
tree_digest() {
  (
    cd "$1"
    find . -mindepth 1 -printf '%y\t%P\t%m\n' | LC_ALL=C sort
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  ) | sha256sum | cut -d' ' -f1
}
source_tree_before="$(tree_digest "$source_sandbox")"
policy_before="$(sha256sum "$policy" | cut -d' ' -f1)"
set +e
(
  cd "$source_sandbox/cwd"
  HOME="$source_sandbox/home" TMPDIR="$source_sandbox/tmp" \
    bash -c 'set -euo pipefail; source "$1"' bash "$policy"
) > "$test_root/source.stdout" 2> "$test_root/source.stderr"
source_rc=$?
set -e
[[ "$source_rc" == "0" ]]
[[ ! -s "$test_root/source.stdout" && ! -s "$test_root/source.stderr" ]]
[[ "$(tree_digest "$source_sandbox")" == "$source_tree_before" ]]
[[ "$(sha256sum "$policy" | cut -d' ' -f1)" == "$policy_before" ]]
printf '%s\n' 'assertion_diff_policy_source_only=passed'
# shellcheck source=../scripts/runtime/git-diff-policy.sh
. "$policy"

fail() {
  printf 'policy test failed: %s\n' "$*" >&2
  exit 1
}

assert_classified() {
  local command="$1" command_index="$2" expected="$3"; shift 3
  local args=("$@")
  wsg_diff_reset
  wsg_diff_classify "$command" "$command_index" args
  [[ "$wsg_diff_protected" == "$expected" ]] || fail "classification command=$command expected=$expected"
}

assert_allow() {
  local command="$1" command_index="$2"; shift 2
  local args=("$@")
  wsg_diff_reset
  wsg_diff_classify "$command" "$command_index" args
  [[ "$wsg_diff_protected" == "1" ]] || fail "allowed case was not protected: $*"
  wsg_diff_parse "$command" "$command_index" args || fail "allowed case denied: reason=$wsg_diff_deny_reason argv=$*"
}

assert_deny() {
  local reason="$1" command="$2" command_index="$3"; shift 3
  local args=("$@")
  wsg_diff_reset
  wsg_diff_classify "$command" "$command_index" args
  if wsg_diff_parse "$command" "$command_index" args; then fail "denied case passed: argv=$*"; fi
  [[ "$wsg_diff_deny_reason" == "$reason" ]] || fail "reason mismatch expected=$reason actual=$wsg_diff_deny_reason argv=$*"
}

assert_array_equals() {
  local actual_name="$1" expected_name="$2" label="$3" index
  local -n actual_ref="$actual_name" expected_ref="$expected_name"
  [[ ${#actual_ref[@]} == ${#expected_ref[@]} ]] || fail "$label length expected=${#expected_ref[@]} actual=${#actual_ref[@]}"
  for ((index=0; index<${#expected_ref[@]}; index++)); do
    [[ "${actual_ref[index]}" == "${expected_ref[index]}" ]] || fail "$label index=$index expected=${expected_ref[index]} actual=${actual_ref[index]}"
  done
}

assert_resolve_deny() {
  local expected_reason="$1" cwd="$2" label="$3"
  wsg_diff_reset
  if wsg_diff_resolve_worktree "$cwd"; then fail "$label passed"; fi
  [[ "$wsg_diff_deny_reason" == "$expected_reason" ]] || fail "$label reason expected=$expected_reason actual=$wsg_diff_deny_reason"
}

backend_probe_log="$test_root/parser-backend-spawn.log"
git() { printf 'linux\n' >> "$backend_probe_log"; return 97; }
wslpath() { printf 'wslpath\n' >> "$backend_probe_log"; return 97; }
find() { printf 'recursive-find\n' >> "$backend_probe_log"; return 97; }

# Protected-family refinement: all diff commands, every selector spelling, valid
# short clusters, and invalid clusters containing m/d/k must remain protected.
assert_classified diff 0 1 diff
assert_classified diff-files 0 1 diff-files
assert_classified diff-index 0 1 diff-index HEAD
for selector in -m -d -k --modified --deleted --killed --modified=invalid --deleted=invalid --killed=invalid; do
  assert_classified ls-files 0 1 ls-files "$selector"
done
for cluster in -mz -zm -dz -zd -kz -zk -md -mk -dk -mdk -mdkz -zmdk -mx -dx -kx -zmx; do
  assert_classified ls-files 0 1 ls-files "$cluster"
done
assert_classified ls-files 0 0 ls-files --others
assert_classified ls-files 0 0 ls-files -oz
assert_classified ls-files 0 0 ls-files -- -m
assert_classified rev-parse 0 0 rev-parse --show-toplevel
# Classify must clear its own result even when called consecutively.
args=(diff)
wsg_diff_classify diff 0 args
args=(rev-parse)
wsg_diff_classify rev-parse 0 args
[[ "$wsg_diff_protected" == "0" ]] || fail "classification state leaked"

# Every approved common option is accepted once and rejected when the identical
# single-value token is repeated.
common_options=(
  -p --patch -u -s --no-patch -U0 -U999 --unified=0 --unified=999
  --raw --name-only --name-status --stat --numstat --shortstat --summary --check -z --binary
  --exit-code --quiet --no-color --color=never
  -w --ignore-all-space -b --ignore-space-change --ignore-space-at-eol --ignore-cr-at-eol
  --no-renames '--diff-filter=ACDMRTUXB*'
  --no-ext-diff --no-textconv --ignore-submodules=all
)
for option in "${common_options[@]}"; do
  assert_allow diff 0 diff "$option"
  assert_deny unsupported_windows_diff_shape diff 0 diff "$option" "$option"
done
assert_allow diff 0 diff -U001 --unified=001 --diff-filter=A --diff-filter=MD
assert_allow diff 0 diff -p --patch -u
assert_allow diff 0 diff -s --no-patch
assert_allow diff 0 diff -U1 --unified=1
for enabled_patch in -p --patch -u; do
  for disabled_patch in -s --no-patch; do
    assert_deny unsupported_windows_diff_shape diff 0 diff "$enabled_patch" "$disabled_patch"
    assert_deny unsupported_windows_diff_shape diff 0 diff "$disabled_patch" "$enabled_patch"
  done
done
for invalid_value in -U -U1000 --unified= --unified=x --unified=1000 --diff-filter= --diff-filter=AZ; do
  assert_deny unsupported_windows_diff_shape diff 0 diff "$invalid_value"
done
assert_deny unknown_diff_option diff 0 diff -Ux
assert_deny unknown_diff_option diff 0 diff -pz

# Approved global grammar, including sequential -C and both target-pair forms.
assert_allow diff 1 --no-pager diff
assert_allow diff 1 --no-optional-locks diff
assert_allow diff 3 -C "$test_root" -C. diff
assert_allow diff 1 "-C$test_root" diff
assert_allow diff 4 --git-dir .git --work-tree . diff
assert_allow diff 2 --git-dir=.git --work-tree=. diff

# Endpoint and explicit -- grammar for all four protected commands.
assert_allow diff 0 diff
assert_allow diff 0 diff --cached
assert_allow diff 0 diff --staged HEAD
assert_allow diff 0 diff HEAD
assert_allow diff 0 diff HEAD^ HEAD
assert_allow diff 0 diff A..B
assert_allow diff 0 diff A...B
assert_allow diff 0 diff --
assert_allow diff 0 diff A...B -- 'Source/*.cpp' '文件 名.txt' --name-only
assert_allow diff 0 diff --cached HEAD -- staged.txt
assert_allow diff-files 0 diff-files
assert_allow diff-files 0 diff-files --name-status -- Source
assert_allow diff-index 0 diff-index HEAD
assert_allow diff-index 0 diff-index --cached HEAD -- Source
for selector in -m -d -k --modified --deleted --killed; do
  assert_allow ls-files 0 ls-files "$selector"
done
for cluster in -mz -zm -dz -zd -kz -zk -md -mk -dk -mdk -mdkz -zmdk; do
  assert_allow ls-files 0 ls-files "$cluster"
done
assert_allow ls-files 0 ls-files --modified --full-name -z -- Source

# The most specific deny reason is stable for every forbidden option class.
assert_deny unsupported_no_index_diff diff 0 diff --no-index a b
assert_deny unsupported_diff_output diff 0 diff --output=result.patch
for option in --ext-diff --textconv; do
  assert_deny external_diff_disabled diff 0 diff "$option"
done
for option in --interactive --word-diff --word-diff=plain --color-words; do
  assert_deny unsupported_interactive_diff diff 0 diff "$option"
done
for option in --stat=80 --stat-width=80 --find-renames -M --find-copies -C --dirstat --diff-algorithm=myers -Sneedle -Gregex -Oorderfile --relative --submodule=log --ignore-submodules=dirty --ita-visible-in-index; do
  assert_deny unsupported_diff_option diff 0 diff "$option"
done
assert_deny unknown_diff_option diff 0 diff --definitely-unknown
assert_deny unknown_diff_option diff 0 diff -Unknown

# Operand counts, malformed ranges, command-specific modes, and duplicate shapes.
assert_deny ambiguous_diff_operand diff 0 diff one two three
assert_deny ambiguous_diff_operand diff 0 diff 'HEAD:path'
assert_deny ambiguous_diff_operand diff 0 diff ''
assert_deny ambiguous_diff_operand diff 0 diff $'HEAD\nother'
for range in HEAD.. ..HEAD HEAD... ...HEAD A....B A...B...C A..B..C; do
  assert_deny ambiguous_diff_operand diff 0 diff "$range"
done
assert_deny ambiguous_diff_operand diff 0 diff A..B HEAD
assert_deny ambiguous_diff_operand diff 0 diff --cached one two
assert_deny ambiguous_diff_operand diff-files 0 diff-files HEAD
assert_deny unsupported_diff_option diff-files 0 diff-files --cached
assert_deny ambiguous_diff_operand diff-index 0 diff-index
assert_deny ambiguous_diff_operand diff-index 0 diff-index one two
assert_deny unsupported_diff_option diff-index 0 diff-index --staged HEAD
assert_deny ambiguous_diff_operand diff-index 0 diff-index --cached
assert_deny unsupported_windows_diff_shape ls-files 0 ls-files -z
assert_deny unsupported_diff_option ls-files 0 ls-files operand
for cluster in -mx -dx -kx -zmx -mm -mdm -zzm; do
  assert_deny unsupported_diff_option ls-files 0 ls-files "$cluster"
done
assert_deny unsupported_diff_option ls-files 0 ls-files --modified=invalid
assert_deny unsupported_windows_diff_shape diff 0 diff --cached --staged

# Unsafe global shapes never become subcommand operands.
assert_deny unsafe_git_config diff 2 -c core.fsmonitor= diff
for global in --config-env --namespace --exec-path --super-prefix; do
  assert_deny unsafe_git_config diff 2 "$global" value diff
  assert_deny unsafe_git_config diff 1 "$global=value" diff
done
assert_deny unsafe_git_config diff 1 --bare diff
assert_deny unsafe_git_config diff 2 --git-dir .git diff
assert_deny unsafe_git_config diff 2 --work-tree . diff
assert_deny unsafe_git_config diff 3 --git-dir=.git --git-dir=.git --work-tree=. diff
assert_deny unsafe_git_config diff 3 --git-dir=.git --work-tree=. --work-tree=. diff
assert_deny unsupported_windows_diff_shape diff 1 --literal-pathspecs diff
assert_deny unsupported_windows_diff_shape status 0 status

# Reset is an explicit API boundary: an allow, deny, then allow sequence must not
# carry options, endpoints, pathspecs, selector flags, target counts, or reasons.
args=(diff --name-only HEAD -- first.txt)
wsg_diff_reset
wsg_diff_parse diff 0 args || fail "reset fixture initial parse failed"
[[ "${wsg_diff_options[*]}" == "--name-only" && "${wsg_diff_endpoints[*]}" == "HEAD" && "${wsg_diff_pathspecs[*]}" == "first.txt" ]]
args=(diff --definitely-unknown)
wsg_diff_reset
if wsg_diff_parse diff 0 args; then fail "reset fixture deny passed"; fi
[[ "$wsg_diff_deny_reason" == "unknown_diff_option" ]]
args=(ls-files -m)
wsg_diff_reset
wsg_diff_parse ls-files 0 args || fail "reset fixture final parse failed"
[[ "$wsg_diff_mode" == "ls-files-modified" && "$wsg_diff_selector_seen" == "1" ]]
[[ "$wsg_diff_deny_reason" == "" && "$wsg_diff_explicit_git_dir_count" == "0" && "$wsg_diff_explicit_work_tree_count" == "0" ]]
[[ "${wsg_diff_options[*]}" == "-m" && ${#wsg_diff_endpoints[@]} == 0 && ${#wsg_diff_pathspecs[@]} == 0 ]]
[[ ! -e "$backend_probe_log" ]] || fail "pure parser invoked a backend helper"
printf '%s\n' 'assertion_diff_parser_matrix=passed'

main_repo="$test_root/main"
mkdir -p "$main_repo/.git" "$main_repo/subdir"
wsg_diff_reset
wsg_diff_resolve_worktree "$main_repo/subdir" || fail "main worktree resolution: $wsg_diff_deny_reason"
[[ "$wsg_diff_workspace" == "main_worktree" && "$wsg_diff_worktree" == "$main_repo" && "$wsg_diff_gitdir" == "$main_repo/.git" ]]

linked_main="$test_root/linked-main"
linked_worktree="$test_root/linked-worktree"
linked_admin="$linked_main/.git/worktrees/linked-one"
mkdir -p "$linked_admin" "$linked_worktree/subdir"
printf 'gitdir: %s\n' "$linked_admin" > "$linked_worktree/.git"
printf '%s\n' '../..' > "$linked_admin/commondir"
printf '%s\n' "$linked_worktree/.git" > "$linked_admin/gitdir"
wsg_diff_reset
wsg_diff_resolve_worktree "$linked_worktree/subdir" || fail "linked worktree resolution: $wsg_diff_deny_reason"
[[ "$wsg_diff_workspace" == "linked_worktree" && "$wsg_diff_worktree" == "$linked_worktree" && "$wsg_diff_gitdir" == "$linked_admin" && "$wsg_diff_common_gitdir" == "$linked_main/.git" ]]
[[ "$wsg_diff_effective_cwd" == "$linked_worktree/subdir" ]]

make_linked_fixture() {
  local name="$1"
  fixture_worktree="$test_root/$name-worktree"
  fixture_admin="$linked_main/.git/worktrees/$name"
  mkdir -p "$fixture_worktree/subdir" "$fixture_admin"
  printf 'gitdir: %s\n' "$fixture_admin" > "$fixture_worktree/.git"
  printf '%s\n' '../..' > "$fixture_admin/commondir"
  printf '%s\n' "$fixture_worktree/.git" > "$fixture_admin/gitdir"
}

non_project="$test_root/non-project"
mkdir -p "$non_project"
wsg_diff_reset
if wsg_diff_resolve_worktree "$non_project"; then fail "non-project resolution passed"; fi
[[ "$wsg_diff_deny_reason" == "non_project_diff_scan" ]]

invalid_worktree="$test_root/invalid-worktree"
mkdir -p "$invalid_worktree"
printf '%s\n' 'not-a-gitfile' > "$invalid_worktree/.git"
assert_resolve_deny invalid_gitfile "$invalid_worktree" "invalid gitfile"

make_linked_fixture multiline-marker
printf 'gitdir: %s\nextra\n' "$fixture_admin" > "$fixture_worktree/.git"
assert_resolve_deny invalid_gitfile "$fixture_worktree" "multiline gitfile"

make_linked_fixture control-marker
printf 'gitdir: %s\tbad\n' "$fixture_admin" > "$fixture_worktree/.git"
assert_resolve_deny invalid_gitfile "$fixture_worktree" "control-character gitfile"

missing_target_worktree="$test_root/missing-target-worktree"
mkdir -p "$missing_target_worktree"
printf 'gitdir: %s\n' "$test_root/does-not-exist/admin" > "$missing_target_worktree/.git"
assert_resolve_deny invalid_gitfile "$missing_target_worktree" "missing linked admin"

make_linked_fixture missing-commondir
rm -f -- "$fixture_admin/commondir"
assert_resolve_deny unsupported_windows_worktree "$fixture_worktree" "missing commondir"

make_linked_fixture multiline-commondir
printf '../..\n../..\n' > "$fixture_admin/commondir"
assert_resolve_deny unsupported_windows_worktree "$fixture_worktree" "multiline commondir"

make_linked_fixture control-commondir
printf '../..\tbad\n' > "$fixture_admin/commondir"
assert_resolve_deny unsupported_windows_worktree "$fixture_worktree" "control-character commondir"

make_linked_fixture missing-backpointer
rm -f -- "$fixture_admin/gitdir"
assert_resolve_deny unsupported_windows_worktree "$fixture_worktree" "missing backpointer"

make_linked_fixture multiline-backpointer
printf '%s\n%s\n' "$fixture_worktree/.git" "$fixture_worktree/.git" > "$fixture_admin/gitdir"
assert_resolve_deny unsupported_windows_worktree "$fixture_worktree" "multiline backpointer"

make_linked_fixture control-backpointer
printf '%s\tbad\n' "$fixture_worktree/.git" > "$fixture_admin/gitdir"
assert_resolve_deny unsupported_windows_worktree "$fixture_worktree" "control-character backpointer"

make_linked_fixture wrong-backpointer
wrong_backpointer="$test_root/wrong-backpointer-marker"
printf '%s\n' marker > "$wrong_backpointer"
printf '%s\n' "$wrong_backpointer" > "$fixture_admin/gitdir"
assert_resolve_deny invalid_gitfile "$fixture_worktree" "wrong backpointer"

wrong_parent_worktree="$test_root/wrong-parent-worktree"
wrong_parent_admin="$linked_main/.git/not-worktrees/wrong-parent"
mkdir -p "$wrong_parent_worktree" "$wrong_parent_admin"
printf 'gitdir: %s\n' "$wrong_parent_admin" > "$wrong_parent_worktree/.git"
printf '%s\n' '../..' > "$wrong_parent_admin/commondir"
printf '%s\n' "$wrong_parent_worktree/.git" > "$wrong_parent_admin/gitdir"
assert_resolve_deny unsupported_windows_worktree "$wrong_parent_worktree" "wrong admin parent"

symlink_admin_worktree="$test_root/symlink-admin-worktree"
symlink_admin_target="$linked_main/.git/worktrees/symlink-target"
symlink_admin_path="$test_root/symlink-admin"
mkdir -p "$symlink_admin_worktree" "$symlink_admin_target"
ln -s "$symlink_admin_target" "$symlink_admin_path"
printf 'gitdir: %s\n' "$symlink_admin_path" > "$symlink_admin_worktree/.git"
printf '%s\n' '../..' > "$symlink_admin_target/commondir"
printf '%s\n' "$symlink_admin_worktree/.git" > "$symlink_admin_target/gitdir"
assert_resolve_deny invalid_gitfile "$symlink_admin_worktree" "symlink admin directory"

symlink_worktree="$test_root/symlink-worktree"
mkdir -p "$symlink_worktree"
ln -s "$main_repo/.git" "$symlink_worktree/.git"
assert_resolve_deny invalid_gitfile "$symlink_worktree" "symlink git marker"

submodule_worktree="$test_root/submodule-worktree"
submodule_admin="$main_repo/.git/modules/submodule"
mkdir -p "$submodule_worktree" "$submodule_admin"
printf 'gitdir: %s\n' "$submodule_admin" > "$submodule_worktree/.git"
assert_resolve_deny unsupported_windows_worktree "$submodule_worktree" "submodule gitfile"

cross_drive_root="$(mktemp -d /mnt/c/wsl-git-scan-guard-policy-cross-drive.XXXXXX)" || fail "cannot create cross-drive fixture"
cross_worktree="$test_root/cross-drive-worktree"
cross_common="$cross_drive_root/main/.git"
cross_admin="$cross_common/worktrees/cross-one"
mkdir -p "$cross_worktree" "$cross_admin"
printf 'gitdir: %s\n' "$cross_admin" > "$cross_worktree/.git"
printf '%s\n' '../..' > "$cross_admin/commondir"
printf '%s\n' "$cross_worktree/.git" > "$cross_admin/gitdir"
assert_resolve_deny unsupported_windows_worktree "$cross_worktree" "cross-drive linked admin"
[[ ! -e "$backend_probe_log" ]] || fail "worktree resolver invoked a backend helper"
printf '%s\n' 'assertion_diff_linked_worktree=passed'

absolute_space_glob="$main_repo/abs dir/文件 *.cpp"
absolute_missing_input="$main_repo/missing/../未来/**/*.h"
absolute_missing_canonical="$(realpath -m -- "$absolute_missing_input")"
args=(diff -- relative.txt 'dir with space/file name.txt' '文件/名字.cpp' 'Source/**/*.cpp' "$absolute_space_glob" "$absolute_missing_input")
wsg_diff_reset
wsg_diff_classify diff 0 args
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
wsg_diff_validate_pathspecs || fail "valid pathspecs denied: $wsg_diff_deny_reason"
expected_pathspecs=(relative.txt 'dir with space/file name.txt' '文件/名字.cpp' 'Source/**/*.cpp' "$absolute_space_glob" "$absolute_missing_canonical")
expected_path_types=(0 0 0 0 1 1)
expected_conversion_ids=(worktree gitdir cwd pathspec:4 pathspec:5)
expected_conversion_paths=("$main_repo" "$main_repo/.git" "$main_repo/subdir" "$absolute_space_glob" "$absolute_missing_canonical")
assert_array_equals wsg_diff_pathspecs expected_pathspecs "normalized pathspecs"
assert_array_equals wsg_diff_pathspec_is_absolute expected_path_types "pathspec types"
assert_array_equals wsg_diff_conversion_ids expected_conversion_ids "conversion request ids"
assert_array_equals wsg_diff_conversion_paths expected_conversion_paths "conversion request paths"

# A later rejected validation cannot expose a stale or partial conversion set.
wsg_diff_pathspecs=("$main_repo/inside.txt" /mnt/c/outside-drive.txt)
wsg_diff_pathspec_is_absolute=(0 0)
if wsg_diff_validate_pathspecs; then fail "mixed valid/cross-drive pathspec set passed"; fi
[[ "$wsg_diff_deny_reason" == "outside_worktree_path" ]]
[[ ${#wsg_diff_conversion_ids[@]} == 0 && ${#wsg_diff_conversion_paths[@]} == 0 ]] || fail "denied validation exposed conversion requests"

args=(diff -- ../outside.txt)
wsg_diff_reset
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
if wsg_diff_validate_pathspecs; then fail "parent pathspec passed"; fi
[[ "$wsg_diff_deny_reason" == "outside_worktree_path" ]]

args=(diff -- '..\\outside.txt')
wsg_diff_reset
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
if wsg_diff_validate_pathspecs; then fail "backslash pathspec passed"; fi
[[ "$wsg_diff_deny_reason" == "unsupported_windows_path" ]]

args=(diff -- /mnt/c/outside-drive.txt)
wsg_diff_reset
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
if wsg_diff_validate_pathspecs; then fail "cross-drive pathspec passed"; fi
[[ "$wsg_diff_deny_reason" == "outside_worktree_path" ]]

args=(diff -- "$test_root/outside.txt")
wsg_diff_reset
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
if wsg_diff_validate_pathspecs; then fail "outside absolute pathspec passed"; fi
[[ "$wsg_diff_deny_reason" == "outside_worktree_path" ]]

args=(diff -- ':(glob)Source/**')
wsg_diff_reset
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
if wsg_diff_validate_pathspecs; then fail "pathspec magic passed"; fi
[[ "$wsg_diff_deny_reason" == "unsupported_windows_path" ]]

path_escape_target="$test_root/path-escape-target"
mkdir -p "$path_escape_target"
ln -s "$path_escape_target" "$main_repo/escape-link"
args=(diff -- "$main_repo/escape-link/missing.txt")
wsg_diff_reset
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
if wsg_diff_validate_pathspecs; then fail "symlink-escape absolute pathspec passed"; fi
[[ "$wsg_diff_deny_reason" == "outside_worktree_path" ]]

args=(diff -- $'control\tpath.txt')
wsg_diff_reset
wsg_diff_parse diff 0 args
wsg_diff_resolve_worktree "$main_repo/subdir"
if wsg_diff_validate_pathspecs; then fail "control-character pathspec passed"; fi
[[ "$wsg_diff_deny_reason" == "unsupported_windows_path" ]]
[[ ! -e "$backend_probe_log" ]] || fail "path validation invoked a backend helper"
printf '%s\n' 'assertion_diff_path_conversion=passed'

args=(diff --name-only HEAD -- absolute.txt)
wsg_diff_reset
wsg_diff_parse diff 0 args
converted=(absolute.txt)
wsg_diff_build_windows_args built E:/repo E:/repo/.git E:/repo/subdir converted
[[ "${built[0]}" == "--no-pager" ]]
[[ " ${built[*]} " == *" -c core.hooksPath=NUL "* ]]
[[ " ${built[*]} " == *" -c core.fsmonitor= "* ]]
[[ " ${built[*]} " == *" -c core.autocrlf=false "* ]]
[[ "${built[*]}" == *" diff --no-ext-diff --no-textconv --ignore-submodules=all --name-only HEAD -- absolute.txt" ]]
printf '%s\n' 'assertion_diff_policy_windows_argv=passed'

hint_cases=(
  'unsupported_windows_diff_shape|use a documented common diff shape and place pathspecs after --'
  'unsupported_diff_option|remove the unsupported option or use a documented allowlisted option'
  'unknown_diff_option|remove the unknown option and retry with an allowlisted diff shape'
  'ambiguous_diff_operand|use at most two revisions and place every pathspec after --'
  'non_project_diff_scan|run the command inside a Git worktree'
  'unsupported_no_index_diff|--no-index is not supported by this guard'
  'outside_worktree_path|limit every pathspec to the current worktree'
  'unsupported_diff_output|write output through the caller instead of a Git output option'
  'external_diff_disabled|remove external diff or textconv settings and retry'
  'unsafe_git_environment|unset Git semantic override variables and retry'
  'unsafe_git_config|remove Git config overrides and retry'
  'invalid_gitfile|repair the linked-worktree gitfile before retrying'
  'unsupported_windows_worktree|run from a supported main or linked Windows worktree'
  'unsupported_windows_path|use a path under the current Windows-mounted worktree'
  'unsupported_interactive_diff|use a non-interactive diff output mode'
  'bridge_dependency_unavailable|keep the guard disabled until the Windows bridge is repaired'
)
for hint_case in "${hint_cases[@]}"; do
  reason="${hint_case%%|*}"
  expected_hint="${hint_case#*|}"
  actual_hint="$(wsg_diff_hint_for_reason "$reason")" || fail "known hint returned nonzero: $reason"
  [[ "$actual_hint" == "$expected_hint" ]] || fail "hint mismatch: $reason"
done
legacy_reasons=(
  filesystem_root_scan mount_container_scan drive_root_scan
  non_project_status_scan non_project_untracked_scan ambiguous_argv
  alias_or_unknown_command unresolved_effective_cwd unsupported_windows_status_scan
  runtime_integrity_error
)
for reason in "${legacy_reasons[@]}"; do
  [[ "$(wsg_diff_hint_for_reason "$reason")" == "use an approved read-only shape or run from a repository" ]] || fail "legacy hint mismatch: $reason"
done
unknown_hint=""
if unknown_hint="$(wsg_diff_hint_for_reason not_a_reason)"; then fail "unknown hint reason returned success"; fi
[[ -z "$unknown_hint" ]] || fail "unknown hint reason emitted output"
[[ ! -e "$backend_probe_log" ]] || fail "pure policy invoked a backend helper"
printf '%s\n' 'assertion_diff_policy_deny_contract=passed'

printf '%s\n' 'diff_policy_tests=passed'
