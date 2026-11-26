#!/usr/bin/env sh
set -eu

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
if [ -f "$runtime_root/desktop_router_login.py" ]; then
  exec python3 -B "$runtime_root/desktop_router_login.py" disable "$runtime_root" "$@"
fi
if [ -f "$runtime_root/desktop_router_bridge.py" ]; then
  exec python3 -B "$runtime_root/desktop_router_bridge.py" disable "$runtime_root" "$@"
fi
backup_file="$runtime_root/router-state/windows-user-env-before-router.json"
clear_entry=0

case "$#" in
  0) ;;
  1)
    if [ "$1" = "--clear" ]; then
      clear_entry=1
    else
      echo "usage: disable-desktop-router.sh [--clear]" >&2
      exit 2
    fi
    ;;
  *)
    echo "usage: disable-desktop-router.sh [--clear]" >&2
    exit 2
    ;;
esac

if ! command -v powershell.exe >/dev/null 2>&1; then
  echo "powershell.exe is required to restore Windows user environment variables" >&2
  exit 1
fi

if [ "$clear_entry" -eq 1 ] || [ ! -f "$backup_file" ]; then
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\
    \$wslenv = [Environment]::GetEnvironmentVariable('WSLENV','User'); \
    if ([string]::IsNullOrEmpty(\$wslenv)) { \$items = @() } else { \$items = \$wslenv -split ':' }; \
    \$items = @(\$items | Where-Object { \$_ -and \$_ -notin @('CODEX_CLI_PATH','CODEX_RUNTIME_ROOT','CODEX_DESKTOP_REAL_CODEX') }); \
    [Environment]::SetEnvironmentVariable('CODEX_CLI_PATH', \$null, 'User'); \
    [Environment]::SetEnvironmentVariable('CODEX_RUNTIME_ROOT', \$null, 'User'); \
    [Environment]::SetEnvironmentVariable('CODEX_DESKTOP_REAL_CODEX', \$null, 'User'); \
    [Environment]::SetEnvironmentVariable('WSLENV', (\$items -join ':'), 'User')" >/dev/null
  if [ "$clear_entry" -eq 1 ]; then
    echo "cleared Codex Desktop router variables; preserved backup at $backup_file"
  else
    echo "router variables cleared; no backup file was present"
  fi
  echo "restart Codex Desktop App for the new environment to take effect"
  exit 0
fi

backup_file_win="$(wslpath -w "$backup_file")"
ps_backup="$(printf '%s' "$backup_file_win" | sed "s/'/''/g")"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\
  \$backup = Get-Content -LiteralPath '$ps_backup' -Raw | ConvertFrom-Json; \
  foreach (\$name in @('CODEX_CLI_PATH','CODEX_DESKTOP_REAL_CODEX','CODEX_RUNTIME_ROOT','WSLENV')) { \
    \$value = \$backup.\$name; \
    if (\$null -eq \$value -or \$value -eq '') { \
      [Environment]::SetEnvironmentVariable(\$name, \$null, 'User'); \
    } else { \
      [Environment]::SetEnvironmentVariable(\$name, [string]\$value, 'User'); \
    } \
  }" >/dev/null

echo "restored Windows user environment from $backup_file"
echo "note: an in-place upgrade backup may itself point to a pre-existing router; use --clear for an explicit built-in fallback"
echo "restart Codex Desktop App for the restored environment to take effect"
