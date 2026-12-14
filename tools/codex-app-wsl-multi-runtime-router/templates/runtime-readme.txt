Codex Desktop WSL Multi-Runtime Router

This directory contains installed router programs and generated runtime state.

Owned programs:
- codex-desktop-wrapper.sh
- codex-desktop-router.py
- ensure-profile.sh
- enable-desktop-router.sh
- disable-desktop-router.sh
- desktop-router-status.sh
- project-policy.sh
- migrate-shared-config.sh
- restore-runtime.sh
- The --wsl-login release adds codex-desktop-wsl-login.sh and
  desktop_router_login.py.
- Manifest v2 adds codex-desktop-wsl-bridge, desktop_router_bridge.py,
  desktop-router-windows.ps1, and the matching installed Windows PE.

Generated state:
- shared/config.toml: app-wide model, reasoning, feature, MCP, and trust settings.
- desktop-control/: control-plane CODEX_HOME and isolated SQLite state.
- desktop-project-*/: project-specific CODEX_HOME and isolated SQLite state.
- router-state/profile-map.json: project/profile and selected-Codex metadata.
- router-state/thread-map.json: thread/profile ownership.
- router-state/router.log: router decisions and lifecycle events.
- router-state/runtime-manifest.json: installed program hashes and release ID.
- router-state/entry-snapshot-v2.json: entry ownership and rollback values.
- router-state/wsl-login-entry.json: Bash login entry ownership and rollback.
- router-state/project-policy.json: global Codex source switch and per-project execution policy.
- backups/: replaced router program backups made by the installer.

The router shares config.toml, auth.json, and skills. It injects a distinct
CODEX_SQLITE_HOME for every upstream App Server and never shares SQLite state.
Run migrate-shared-config.sh --apply once when upgrading a runtime that still
has private per-profile config.toml files. Use --check to verify the invariant
and --rollback <backup-dir> to restore the pre-migration configuration.

Do not delete generated state while Codex Desktop is running. Use
disable-desktop-router.sh and fully restart Codex Desktop to roll back routing.
For an in-place upgrade whose saved entry already points to this wrapper, use
disable-desktop-router.sh --clear to select the Desktop built-in fallback.
Use restore-runtime.sh only while Codex Desktop is fully stopped.
For the wsl-login release, leave Windows CODEX_CLI_PATH unset. Enable
the Bash entry with enable-desktop-router.sh while Codex Desktop is stopped.
After launch, check entry_mode=wsl-login in desktop-router-status.sh and
"router start entry=wsl-login" in router.log. Recheck after Desktop updates.
The entry routes Desktop app-server requests to registered project workspaces.
Unknown workspaces run through desktop-control with their original cwd. Existing
threads continue to use their original profile, and history only reads existing
profiles. Registration does not grant permission to execute project-local tools.

Workspace registration:
- project-policy.sh register-workspace --project-root /absolute/wsl/project-root
- project-policy.sh unregister-workspace --project-root /absolute/wsl/project-root
- project-policy.sh show

The registeredProjectRoots array is independent of execution policy. During an
upgrade, stop Desktop and register current Desktop WSL projects before restart.
Registration reuses the same project profile across verified path aliases.
Unregistering redirects new work to desktop-control and preserves old history.
To roll back, stop Desktop and preview the program restore with
restore-runtime.sh --backup-dir PATH --dry-run. If workspace registration also
needs to be reverted, restore registeredProjectRoots from the same backup of
the policy and preserve the other fields and thread mappings.
Run the WSL login package gate and verify a regular new chat, model selection,
message send, history, and a normal Desktop restart on the target host.
For v2, Codex Desktop reads CODEX_CLI_PATH=codex-desktop-wsl-bridge.
The installed Windows command forwards to the registered official CLI.
The WSL link in ~/.local/bin points to the installed router entry.
Use desktop-router-status.sh --strict to check both resolved commands.
Source backups belong to the source work item, outside this install.

CLI selection and updates:
- Check project-policy.sh show --project-root /absolute/wsl/project-root.
  Under global project-policy, the default legacy mode uses an authorized
  ./codex even if the public CLI is newer. Only an absent file falls back
  to public. An unauthorized, broken or invalid local CLI is an error.
- project-local requires the local CLI. app-wsl requires the App-managed CLI.
  auto tries managed first, then an authorized local CLI. A global app-wsl
  override takes precedence over each project mode. Control stays public.
- Project scripts own project CLI updates. The router runs authorized hooks
  with check, prepare --no-update and print-env. It never upgrades the CLI.
  Public selection compares managed current with installed npm stable
  packages, then uses legacy locations and PATH if neither is usable.
  Restart Desktop fully after installing a new version.
- Run desktop-router-status.sh --strict --probe-cli to compare the last
  recorded choice with public and managed candidates. Check router.log
  and the running executable for the actual choice. Changing CLI keeps
  the profile, shared config link, SQLite directory and thread ownership.
- Control supplies the unscoped model list. Project requests execute in
  their own upstream. Verify the selected model on a new and resumed chat.

Global Codex source switch:
- Force every project to the Codex App managed WSL Codex:
  project-policy.sh switch-global --mode app-wsl
- Return to each project's codexMode:
  project-policy.sh switch-global --mode project-policy
- Or edit router-state/project-policy.json and change only globalCodexMode.
  Valid values are app-wsl and project-policy. Manual edits do not require
  changing globalCodexModeRevision; the router detects normalized content.
