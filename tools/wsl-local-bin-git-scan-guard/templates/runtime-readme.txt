WSL Git Scan Guard
==================

Purpose
-------
The package puts a bounded Git decision guard in front of PATH-based Git calls
inside WSL. It does not replace /usr/bin/git and it does not claim to block an
explicit absolute-path invocation.

Lifecycle
---------
Run management commands as the ordinary WSL user whose profile is managed:

  bash scripts/manage/install-guard.sh --dry-run
  bash scripts/manage/install-guard.sh
  bash scripts/manage/guard-status.sh --strict
  bash scripts/manage/accept-runtime.sh --repo /absolute/windows-mounted/repository
  bash scripts/manage/enable-guard.sh
  bash scripts/manage/disable-guard.sh
  bash scripts/manage/uninstall-guard.sh --dry-run
  bash scripts/manage/uninstall-guard.sh

Installation is disabled by default. Open a new login shell and fully restart
the target application before checking the two PATH chains. Enable only after
the strict status and target-machine acceptance checks pass. The acceptance
command uses an isolated test-root and a Linux sentinel; it never enables the
production guard and never runs protected Linux Git scans in the supplied
main or linked worktrees.

Approved Windows diff shapes
----------------------------
The guard bridges a deliberately small, read-only subset:

  git diff [approved-options] [<rev> [<rev>]] [-- <pathspec> ...]
  git diff --cached [approved-options] [<rev>] [-- <pathspec> ...]
  git diff-files [approved-options] [-- <pathspec> ...]
  git diff-index [--cached] [approved-options] <rev> [-- <pathspec> ...]
  git ls-files <-m|-d|-k|approved-cluster> [-z] [--full-name] [-- <pathspec> ...]

Common patch, metadata, exit-code, color, whitespace, diff-filter and fixed
suppression options are allowlisted. Put every file path after `--`. Relative
pathspecs must not contain a `..` segment. Absolute pathspecs must be WSL
`/mnt/<drive>/...` paths inside the current worktree; the guard converts only
those approved paths before invoking Git for Windows.

Unknown options, output-file options, interactive/word diff, external diff,
textconv, `--no-index`, pathspec magic, cross-drive paths and paths outside the
worktree are denied. A denied protected Windows diff never falls back to Linux
Git. Its single stderr line includes a stable reason and an actionable hint so
the caller can retry with a documented shape.

Emergency disable
-----------------
Run:

  bash scripts/manage/disable-guard.sh

The command removes only the global enabled marker. Both entry points remain
installed and immediately pass requests to the fixed Linux Git backend.

Stable runtime outcomes
-----------------------
- disabled or allowed WSL-native command: the fixed Linux Git backend
- approved Windows read-only mode: the fixed Git for Windows backend
- unsafe, unknown, or unresolved protected scan: deny with exit code 128
- runtime integrity failure: no backend and exit code 126

The guard cannot identify whether a request came from Codex, an IDE, a shell,
an extension, or another program. It classifies only bounded argv, cwd,
selected Git semantic environment variables, TTY state, and fixed filesystem
markers.

Diagnostics
-----------
Read-only status:

  bash scripts/manage/guard-status.sh --strict

The status output must include `diff_policy_status=ok`. The policy is installed
at a fixed root-owned path with mode 0644, is covered by the runtime manifest,
and is loaded only while the guard is enabled.

Per-user deny audit:

  ${XDG_STATE_HOME:-$HOME/.local/state}/wsl-git-scan-guard/audit.log

The audit is diagnostic only. Audit failure never changes a deny decision.
