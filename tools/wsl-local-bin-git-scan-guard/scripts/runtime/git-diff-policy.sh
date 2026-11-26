#!/usr/bin/env bash

# Source-only policy library for protected Windows-mounted Git diff commands.
# This file intentionally performs no work until one of its functions is called.

wsg_diff_reset() {
  wsg_diff_protected=0
  wsg_diff_command=""
  wsg_diff_mode="none"
  wsg_diff_deny_reason=""
  wsg_diff_had_separator=0
  wsg_diff_selector_seen=0
  wsg_diff_explicit_git_dir=""
  wsg_diff_explicit_work_tree=""
  wsg_diff_explicit_git_dir_count=0
  wsg_diff_explicit_work_tree_count=0
  wsg_diff_workspace="non_project"
  wsg_diff_worktree=""
  wsg_diff_gitdir=""
  wsg_diff_common_gitdir=""
  wsg_diff_effective_cwd=""
  wsg_diff_options=()
  wsg_diff_endpoints=()
  wsg_diff_pathspecs=()
  wsg_diff_pathspec_is_absolute=()
  wsg_diff_conversion_ids=()
  wsg_diff_conversion_paths=()
}

wsg_diff_set_deny() {
  wsg_diff_deny_reason="$1"
  return 1
}

wsg_diff_has_control() {
  local value="$1"
  [[ "$value" =~ [[:cntrl:]] ]]
}

wsg_diff_classify() {
  local command="$1" command_index="$2" argv_name="$3" index arg cluster
  local -n argv_ref="$argv_name"
  wsg_diff_protected=0
  case "$command" in
    diff|diff-files|diff-index)
      wsg_diff_protected=1
      return 0
      ;;
    ls-files)
      for ((index=command_index+1; index<${#argv_ref[@]}; index++)); do
        arg="${argv_ref[index]}"
        [[ "$arg" == "--" ]] && break
        case "$arg" in
          -m|-d|-k|--modified|--deleted|--killed|--modified=*|--deleted=*|--killed=*)
            wsg_diff_protected=1
            return 0
            ;;
          -?*)
            [[ "$arg" == --* ]] && continue
            cluster="${arg#-}"
            [[ "$cluster" == *m* || "$cluster" == *d* || "$cluster" == *k* ]] || continue
            wsg_diff_protected=1
            return 0
            ;;
        esac
      done
      ;;
  esac
}

wsg_diff_parse_globals() {
  local command_index="$1" argv_name="$2" index=0 arg value
  local -n argv_ref="$argv_name"
  while (( index < command_index )); do
    arg="${argv_ref[index]}"
    case "$arg" in
      -C)
        (( index + 1 < command_index )) || wsg_diff_set_deny "unsupported_windows_diff_shape" || return 1
        ((index+=2))
        ;;
      -C?*|--no-pager|--no-optional-locks)
        ((index+=1))
        ;;
      --git-dir|--work-tree)
        (( index + 1 < command_index )) || wsg_diff_set_deny "unsafe_git_config" || return 1
        value="${argv_ref[index+1]}"
        [[ -n "$value" ]] || wsg_diff_set_deny "unsafe_git_config" || return 1
        if [[ "$arg" == "--git-dir" ]]; then
          wsg_diff_explicit_git_dir="$value"
          ((wsg_diff_explicit_git_dir_count+=1))
        else
          wsg_diff_explicit_work_tree="$value"
          ((wsg_diff_explicit_work_tree_count+=1))
        fi
        ((index+=2))
        ;;
      --git-dir=*|--work-tree=*)
        value="${arg#*=}"
        [[ -n "$value" ]] || wsg_diff_set_deny "unsafe_git_config" || return 1
        if [[ "$arg" == --git-dir=* ]]; then
          wsg_diff_explicit_git_dir="$value"
          ((wsg_diff_explicit_git_dir_count+=1))
        else
          wsg_diff_explicit_work_tree="$value"
          ((wsg_diff_explicit_work_tree_count+=1))
        fi
        ((index+=1))
        ;;
      -c)
        (( index + 1 < command_index )) || wsg_diff_set_deny "unsafe_git_config" || return 1
        wsg_diff_set_deny "unsafe_git_config"
        return 1
        ;;
      --config-env|--namespace|--exec-path|--super-prefix)
        (( index + 1 < command_index )) || wsg_diff_set_deny "unsafe_git_config" || return 1
        wsg_diff_set_deny "unsafe_git_config"
        return 1
        ;;
      --config-env=*|--namespace=*|--exec-path=*|--super-prefix=*|--bare)
        wsg_diff_set_deny "unsafe_git_config"
        return 1
        ;;
      *)
        wsg_diff_set_deny "unsupported_windows_diff_shape"
        return 1
        ;;
    esac
  done
  if (( wsg_diff_explicit_git_dir_count > 1 || wsg_diff_explicit_work_tree_count > 1 )); then
    wsg_diff_set_deny "unsafe_git_config"
    return 1
  fi
  if (( (wsg_diff_explicit_git_dir_count == 1) != (wsg_diff_explicit_work_tree_count == 1) )); then
    wsg_diff_set_deny "unsafe_git_config"
    return 1
  fi
}

wsg_diff_validate_revision() {
  local value="$1"
  [[ -n "$value" && "$value" != -* ]] || return 1
  wsg_diff_has_control "$value" && return 1
  [[ "$value" != *:* ]]
}

wsg_diff_append_common_option() {
  local option="$1" number filter
  case "$option" in
    -p|--patch|-u|-s|--no-patch|--raw|--name-only|--name-status|--stat|--numstat|--shortstat|--summary|--check|-z|--binary|--exit-code|--quiet|--no-color|--color=never|-w|--ignore-all-space|-b|--ignore-space-change|--ignore-space-at-eol|--ignore-cr-at-eol|--no-renames|--no-ext-diff|--no-textconv|--ignore-submodules=all)
      wsg_diff_options+=("$option")
      return 0
      ;;
    -U[0-9]* )
      number="${option#-U}"
      [[ "$number" =~ ^[0-9]+$ ]] && (( 10#$number <= 999 )) || return 1
      wsg_diff_options+=("$option")
      return 0
      ;;
    --unified=*)
      number="${option#*=}"
      [[ "$number" =~ ^[0-9]+$ ]] && (( 10#$number <= 999 )) || return 1
      wsg_diff_options+=("$option")
      return 0
      ;;
    --diff-filter=*)
      filter="${option#*=}"
      [[ -n "$filter" && "$filter" != *[!ACDMRTUXB\*]* ]] || return 1
      wsg_diff_options+=("$option")
      return 0
      ;;
  esac
  return 1
}

wsg_diff_forbidden_option_reason() {
  local option="$1"
  case "$option" in
    --no-index) printf '%s' unsupported_no_index_diff ;;
    --output|--output=*) printf '%s' unsupported_diff_output ;;
    --ext-diff|--textconv) printf '%s' external_diff_disabled ;;
    --interactive|--patch-with-raw|--word-diff|--word-diff=*|--word-diff-regex=*|--color-words|--color-words=*) printf '%s' unsupported_interactive_diff ;;
    --stat=*|--stat-width=*|--stat-name-width=*|--stat-graph-width=*|--stat-count=*|--compact-summary|--dirstat|--dirstat=*|--cumulative|--dirstat-by-file|--find-renames|--find-renames=*|-M|-M?*|--find-copies|--find-copies=*|-C|-C?*|--find-copies-harder|--irreversible-delete|-D|--diff-algorithm=*|--minimal|--patience|--histogram|--anchored=*|-S|-S?*|-G|-G?*|--pickaxe-all|--pickaxe-regex|--find-object=*|-O|-O?*|--skip-to=*|--rotate-to=*|--relative|--relative=*|--submodule|--submodule=*|--ignore-submodules|--ignore-submodules=*|--ita-invisible-in-index|--ita-visible-in-index)
      printf '%s' unsupported_diff_option
      ;;
    *) printf '%s' unknown_diff_option ;;
  esac
}

wsg_diff_parse_ls_files_option() {
  local option="$1" cluster letter seen=""
  case "$option" in
    -m|-d|-k|--modified|--deleted|--killed)
      wsg_diff_selector_seen=1
      wsg_diff_options+=("$option")
      return 0
      ;;
    -z|--full-name)
      wsg_diff_options+=("$option")
      return 0
      ;;
    -?*)
      [[ "$option" != --* ]] || return 1
      cluster="${option#-}"
      [[ -n "$cluster" && "$cluster" != *[!mdkz]* ]] || return 1
      while [[ -n "$cluster" ]]; do
        letter="${cluster:0:1}"
        [[ "$seen" != *"$letter"* ]] || return 1
        seen+="$letter"
        cluster="${cluster:1}"
      done
      cluster="${option#-}"
      [[ "$cluster" == *m* || "$cluster" == *d* || "$cluster" == *k* ]] && wsg_diff_selector_seen=1
      wsg_diff_options+=("$option")
      return 0
      ;;
  esac
  return 1
}

wsg_diff_validate_pathspecs() {
  local index value canonical root drive path_drive
  wsg_diff_conversion_ids=()
  wsg_diff_conversion_paths=()
  root="$wsg_diff_worktree"
  [[ "$root" =~ ^/mnt/([A-Za-z])(/|$) ]] || wsg_diff_set_deny "unsupported_windows_worktree" || return 1
  drive="${BASH_REMATCH[1],,}"
  for ((index=0; index<${#wsg_diff_pathspecs[@]}; index++)); do
    value="${wsg_diff_pathspecs[index]}"
    [[ -n "$value" ]] || wsg_diff_set_deny "ambiguous_diff_operand" || return 1
    wsg_diff_has_control "$value" && { wsg_diff_set_deny "unsupported_windows_path"; return 1; }
    [[ "$value" != :* ]] || wsg_diff_set_deny "unsupported_windows_path" || return 1
    if [[ "$value" == *\\* || "$value" =~ ^[A-Za-z]: || "$value" == //* ]]; then
      wsg_diff_set_deny "unsupported_windows_path"
      return 1
    fi
    if [[ "$value" == /* ]]; then
      [[ "$value" =~ ^/mnt/([A-Za-z])(/|$) ]] || wsg_diff_set_deny "unsupported_windows_path" || return 1
      path_drive="${BASH_REMATCH[1],,}"
      [[ "$path_drive" == "$drive" ]] || wsg_diff_set_deny "outside_worktree_path" || return 1
      canonical="$(realpath -m -- "$value" 2>/dev/null)" || wsg_diff_set_deny "unsupported_windows_path" || return 1
      [[ "$canonical" == "$root" || "$canonical" == "$root/"* ]] || wsg_diff_set_deny "outside_worktree_path" || return 1
      wsg_diff_pathspecs[index]="$canonical"
      wsg_diff_pathspec_is_absolute[index]=1
    else
      case "/$value/" in
        */../*) wsg_diff_set_deny "outside_worktree_path"; return 1 ;;
      esac
      wsg_diff_pathspec_is_absolute[index]=0
    fi
  done
  wsg_diff_conversion_ids=(worktree gitdir cwd)
  wsg_diff_conversion_paths=("$wsg_diff_worktree" "$wsg_diff_gitdir" "$wsg_diff_effective_cwd")
  for ((index=0; index<${#wsg_diff_pathspecs[@]}; index++)); do
    if [[ "${wsg_diff_pathspec_is_absolute[index]}" == "1" ]]; then
      wsg_diff_conversion_ids+=("pathspec:$index")
      wsg_diff_conversion_paths+=("${wsg_diff_pathspecs[index]}")
    fi
  done
}

wsg_diff_parse() {
  local command="$1" command_index="$2" argv_name="$3" index arg reason range_count=0 cached_mode_count=0 patch_mode="" range_left range_right
  local -n argv_ref="$argv_name"
  local -A seen_options=()
  wsg_diff_command="$command"
  case "$command" in
    diff) wsg_diff_mode="diff" ;;
    diff-files) wsg_diff_mode="diff-files" ;;
    diff-index) wsg_diff_mode="diff-index" ;;
    ls-files) wsg_diff_mode="ls-files-modified" ;;
    *) wsg_diff_set_deny "unsupported_windows_diff_shape"; return 1 ;;
  esac
  wsg_diff_parse_globals "$command_index" "$argv_name" || return 1
  for ((index=command_index+1; index<${#argv_ref[@]}; index++)); do
    arg="${argv_ref[index]}"
    if (( wsg_diff_had_separator == 1 )); then
      wsg_diff_pathspecs+=("$arg")
      wsg_diff_pathspec_is_absolute+=(0)
      continue
    fi
    if [[ "$arg" == "--" ]]; then
      wsg_diff_had_separator=1
      continue
    fi
    if [[ "$command" == "ls-files" ]]; then
      [[ ! -v "seen_options[$arg]" ]] || { wsg_diff_set_deny "unsupported_windows_diff_shape"; return 1; }
      seen_options["$arg"]=1
      wsg_diff_parse_ls_files_option "$arg" || { wsg_diff_set_deny "unsupported_diff_option"; return 1; }
      continue
    fi
    if [[ "$arg" == --cached || "$arg" == --staged ]]; then
      if [[ "$arg" == "--staged" ]]; then
        [[ "$command" == "diff" ]] || { wsg_diff_set_deny "unsupported_diff_option"; return 1; }
      else
        [[ "$command" == "diff" || "$command" == "diff-index" ]] || { wsg_diff_set_deny "unsupported_diff_option"; return 1; }
      fi
      ((cached_mode_count+=1))
      (( cached_mode_count == 1 )) || { wsg_diff_set_deny "unsupported_windows_diff_shape"; return 1; }
      wsg_diff_options+=("$arg")
      continue
    fi
    if [[ "$arg" == -* ]]; then
      [[ ! -v "seen_options[$arg]" ]] || { wsg_diff_set_deny "unsupported_windows_diff_shape"; return 1; }
      seen_options["$arg"]=1
      if wsg_diff_append_common_option "$arg"; then
        case "$arg" in
          -p|--patch|-u)
            [[ "$patch_mode" != "disabled" ]] || { wsg_diff_set_deny "unsupported_windows_diff_shape"; return 1; }
            patch_mode="enabled"
            ;;
          -s|--no-patch)
            [[ "$patch_mode" != "enabled" ]] || { wsg_diff_set_deny "unsupported_windows_diff_shape"; return 1; }
            patch_mode="disabled"
            ;;
        esac
        continue
      fi
      case "$arg" in
        -U|-U[0-9]*|--unified=*|--diff-filter=*)
          wsg_diff_set_deny "unsupported_windows_diff_shape"
          return 1
          ;;
      esac
      reason="$(wsg_diff_forbidden_option_reason "$arg")"
      wsg_diff_set_deny "$reason"
      return 1
    fi
    wsg_diff_validate_revision "$arg" || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
    if [[ "$arg" == *...* ]]; then
      [[ "$arg" != *....* ]] || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
      range_left="${arg%%...*}"
      range_right="${arg#*...}"
      [[ -n "$range_left" && -n "$range_right" && "$range_left" != *..* && "$range_right" != *..* ]] || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
    elif [[ "$arg" == *..* ]]; then
      range_left="${arg%%..*}"
      range_right="${arg#*..}"
      [[ -n "$range_left" && -n "$range_right" && "$range_left" != *..* && "$range_right" != *..* ]] || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
    fi
    wsg_diff_endpoints+=("$arg")
    [[ "$arg" == *...* || "$arg" == *..* ]] && ((range_count+=1))
  done
  case "$command" in
    diff)
      (( range_count <= 1 )) || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
      if (( range_count == 1 && ${#wsg_diff_endpoints[@]} != 1 )); then
        wsg_diff_set_deny "ambiguous_diff_operand"
        return 1
      fi
      if [[ " ${wsg_diff_options[*]} " == *" --cached "* || " ${wsg_diff_options[*]} " == *" --staged "* ]]; then
        (( ${#wsg_diff_endpoints[@]} <= 1 )) || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
      else
        (( ${#wsg_diff_endpoints[@]} <= 2 )) || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
      fi
      ;;
    diff-files)
      (( ${#wsg_diff_endpoints[@]} == 0 )) || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
      ;;
    diff-index)
      (( ${#wsg_diff_endpoints[@]} == 1 )) || { wsg_diff_set_deny "ambiguous_diff_operand"; return 1; }
      ;;
    ls-files)
      (( wsg_diff_selector_seen == 1 )) || { wsg_diff_set_deny "unsupported_windows_diff_shape"; return 1; }
      ;;
  esac
}

wsg_diff_read_one_line() {
  local path="$1" output_name="$2" read_value
  local -a lines=()
  [[ -f "$path" && ! -L "$path" ]] || return 1
  mapfile -t lines < "$path" || return 1
  (( ${#lines[@]} == 1 )) || return 1
  read_value="${lines[0]%$'\r'}"
  [[ -n "$read_value" ]] || return 1
  wsg_diff_has_control "$read_value" && return 1
  printf -v "$output_name" '%s' "$read_value"
}

wsg_diff_resolve_relative_existing() {
  local base="$1" value="$2"
  if [[ "$value" == /* ]]; then
    realpath -e -- "$value" 2>/dev/null
  else
    realpath -e -- "$base/$value" 2>/dev/null
  fi
}

wsg_diff_path_contains_symlink() {
  local path="$1" current="" part
  local -a parts=()
  [[ "$path" == /* ]] || return 1
  IFS='/' read -r -a parts <<<"$path"
  for part in "${parts[@]}"; do
    case "$part" in
      ""|.) continue ;;
      ..) current="${current%/*}"; [[ -n "$current" ]] || current="/" ;;
      *)
        if [[ "$current" == "/" ]]; then current="/$part"; else current="$current/$part"; fi
        [[ ! -L "$current" ]] || return 0
        ;;
    esac
  done
  return 1
}

wsg_diff_same_windows_drive() {
  local first="$1" second="$2" first_drive second_drive
  [[ "$first" =~ ^/mnt/([A-Za-z])(/|$) ]] || return 1
  first_drive="${BASH_REMATCH[1],,}"
  [[ "$second" =~ ^/mnt/([A-Za-z])(/|$) ]] || return 1
  second_drive="${BASH_REMATCH[1],,}"
  [[ "$first_drive" == "$second_drive" ]]
}

wsg_diff_resolve_worktree() {
  local requested_cwd="$1" cursor marker line linked_gitdir linked_requested commondir_line common_gitdir common_requested
  local backpointer_line backpointer marker_real admin_parent expected_admin_parent
  wsg_diff_effective_cwd="$requested_cwd"
  [[ "$requested_cwd" =~ ^/mnt/[A-Za-z](/|$) ]] || { wsg_diff_set_deny "unsupported_windows_path"; return 1; }
  cursor="$requested_cwd"
  while [[ "$cursor" != "/" && -n "$cursor" ]]; do
    marker="$cursor/.git"
    if [[ -L "$marker" ]]; then
      wsg_diff_set_deny "invalid_gitfile"
      return 1
    fi
    if [[ -d "$marker" ]]; then
      wsg_diff_workspace="main_worktree"
      wsg_diff_worktree="$cursor"
      wsg_diff_gitdir="$(realpath -e -- "$marker" 2>/dev/null)" || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      wsg_diff_common_gitdir="$wsg_diff_gitdir"
      return 0
    fi
    if [[ -f "$marker" ]]; then
      wsg_diff_read_one_line "$marker" line || { wsg_diff_set_deny "invalid_gitfile"; return 1; }
      [[ "$line" == "gitdir: "* && -n "${line#gitdir: }" ]] || { wsg_diff_set_deny "invalid_gitfile"; return 1; }
      if [[ "${line#gitdir: }" == /* ]]; then linked_requested="${line#gitdir: }"; else linked_requested="$cursor/${line#gitdir: }"; fi
      wsg_diff_path_contains_symlink "$linked_requested" && { wsg_diff_set_deny "invalid_gitfile"; return 1; }
      linked_gitdir="$(wsg_diff_resolve_relative_existing "$cursor" "${line#gitdir: }")" || { wsg_diff_set_deny "invalid_gitfile"; return 1; }
      [[ -d "$linked_gitdir" && ! -L "$linked_gitdir" ]] || { wsg_diff_set_deny "invalid_gitfile"; return 1; }
      wsg_diff_read_one_line "$linked_gitdir/commondir" commondir_line || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      if [[ "$commondir_line" == /* ]]; then common_requested="$commondir_line"; else common_requested="$linked_gitdir/$commondir_line"; fi
      wsg_diff_path_contains_symlink "$common_requested" && { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      common_gitdir="$(wsg_diff_resolve_relative_existing "$linked_gitdir" "$commondir_line")" || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      [[ -d "$common_gitdir" && ! -L "$common_gitdir" ]] || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      wsg_diff_read_one_line "$linked_gitdir/gitdir" backpointer_line || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      backpointer="$(wsg_diff_resolve_relative_existing "$linked_gitdir" "$backpointer_line")" || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      marker_real="$(realpath -e -- "$marker" 2>/dev/null)" || { wsg_diff_set_deny "invalid_gitfile"; return 1; }
      [[ "$backpointer" == "$marker_real" ]] || { wsg_diff_set_deny "invalid_gitfile"; return 1; }
      admin_parent="$(realpath -e -- "$(dirname -- "$linked_gitdir")" 2>/dev/null)" || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      expected_admin_parent="$(realpath -m -- "$common_gitdir/worktrees" 2>/dev/null)" || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      [[ "$admin_parent" == "$expected_admin_parent" && -n "$(basename -- "$linked_gitdir")" ]] || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      wsg_diff_same_windows_drive "$cursor" "$linked_gitdir" && wsg_diff_same_windows_drive "$cursor" "$common_gitdir" || { wsg_diff_set_deny "unsupported_windows_worktree"; return 1; }
      wsg_diff_workspace="linked_worktree"
      wsg_diff_worktree="$cursor"
      wsg_diff_gitdir="$linked_gitdir"
      wsg_diff_common_gitdir="$common_gitdir"
      return 0
    fi
    cursor="${cursor%/*}"
    [[ -n "$cursor" ]] || cursor="/"
  done
  wsg_diff_set_deny "non_project_diff_scan"
}

wsg_diff_validate_explicit_targets() {
  local requested canonical
  (( wsg_diff_explicit_git_dir_count == 1 )) || return 0
  requested="$wsg_diff_explicit_git_dir"
  if [[ "$requested" == /* ]]; then canonical="$(realpath -e -- "$requested" 2>/dev/null)"; else canonical="$(realpath -e -- "$wsg_diff_effective_cwd/$requested" 2>/dev/null)"; fi
  [[ -n "$canonical" && "$canonical" == "$wsg_diff_gitdir" ]] || { wsg_diff_set_deny "unsafe_git_config"; return 1; }
  requested="$wsg_diff_explicit_work_tree"
  if [[ "$requested" == /* ]]; then canonical="$(realpath -e -- "$requested" 2>/dev/null)"; else canonical="$(realpath -e -- "$wsg_diff_effective_cwd/$requested" 2>/dev/null)"; fi
  [[ -n "$canonical" && "$canonical" == "$wsg_diff_worktree" ]] || { wsg_diff_set_deny "unsafe_git_config"; return 1; }
}

wsg_diff_build_windows_args() {
  local output_name="$1" windows_worktree="$2" windows_gitdir="$3" windows_cwd="$4" converted_name="$5" option
  local -n output_ref="$output_name" converted_ref="$converted_name"
  output_ref=(
    --no-pager
    --no-optional-locks
    "--git-dir=$windows_gitdir"
    "--work-tree=$windows_worktree"
    -C "$windows_cwd"
    -c core.bare=false
    -c core.hooksPath=NUL
    -c core.fsmonitor=
    -c core.autocrlf=false
    "$wsg_diff_command"
  )
  if [[ "$wsg_diff_command" != "ls-files" ]]; then
    output_ref+=(--no-ext-diff --no-textconv --ignore-submodules=all)
  fi
  for option in "${wsg_diff_options[@]}"; do
    case "$option" in
      --no-ext-diff|--no-textconv|--ignore-submodules=all) ;;
      *) output_ref+=("$option") ;;
    esac
  done
  output_ref+=("${wsg_diff_endpoints[@]}")
  if (( wsg_diff_had_separator == 1 )); then
    output_ref+=(-- "${converted_ref[@]}")
  fi
}

wsg_diff_hint_for_reason() {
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
    *) return 1 ;;
  esac
}
