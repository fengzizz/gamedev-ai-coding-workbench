#!/usr/bin/env sh
set -eu

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
if [ -f "$runtime_root/desktop_router_login.py" ]; then
  exec python3 -B "$runtime_root/desktop_router_login.py" enable "$runtime_root" "$@"
fi
if [ -f "$runtime_root/desktop_router_bridge.py" ]; then
  exec python3 -B "$runtime_root/desktop_router_bridge.py" enable "$runtime_root" "$@"
fi
wrapper="$runtime_root/codex-desktop-wrapper.sh"
router="$runtime_root/codex-desktop-router.py"
state_dir="$runtime_root/router-state"
backup_file="$state_dir/windows-user-env-before-router.json"

if [ ! -x "$wrapper" ]; then
  echo "missing executable wrapper: $wrapper" >&2
  exit 1
fi

if [ ! -f "$router" ]; then
  echo "missing router: $router" >&2
  exit 1
fi

if ! command -v powershell.exe >/dev/null 2>&1; then
  echo "powershell.exe is required to set Windows user environment variables" >&2
  exit 1
fi

mkdir -p "$state_dir"

ps_wrapper="$(printf '%s' "$wrapper" | sed "s/'/''/g")"
ps_runtime="$(printf '%s' "$runtime_root" | sed "s/'/''/g")"
backup_file_win="$(wslpath -w "$backup_file")"
ps_backup="$(printf '%s' "$backup_file_win" | sed "s/'/''/g")"

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\
  \$backupPath = '$ps_backup'; \
  if (-not (Test-Path -LiteralPath \$backupPath)) { \
    \$backup = [ordered]@{ \
      CODEX_CLI_PATH = [Environment]::GetEnvironmentVariable('CODEX_CLI_PATH','User'); \
      CODEX_DESKTOP_REAL_CODEX = [Environment]::GetEnvironmentVariable('CODEX_DESKTOP_REAL_CODEX','User'); \
      CODEX_RUNTIME_ROOT = [Environment]::GetEnvironmentVariable('CODEX_RUNTIME_ROOT','User'); \
      WSLENV = [Environment]::GetEnvironmentVariable('WSLENV','User') \
    }; \
    \$backup | ConvertTo-Json | Set-Content -LiteralPath \$backupPath -Encoding UTF8; \
  }; \
  \$wslenv = [Environment]::GetEnvironmentVariable('WSLENV','User'); \
  if ([string]::IsNullOrEmpty(\$wslenv)) { \$items = @() } else { \$items = \$wslenv -split ':' }; \
  \$items = @(\$items | Where-Object { \$_ -and \$_ -ne 'CODEX_DESKTOP_REAL_CODEX' }); \
  foreach (\$item in @('CODEX_CLI_PATH','CODEX_RUNTIME_ROOT')) { \
    if (\$items -notcontains \$item) { \$items += \$item } \
  }; \
  [Environment]::SetEnvironmentVariable('CODEX_CLI_PATH', '$ps_wrapper', 'User'); \
  [Environment]::SetEnvironmentVariable('CODEX_RUNTIME_ROOT', '$ps_runtime', 'User'); \
  [Environment]::SetEnvironmentVariable('CODEX_DESKTOP_REAL_CODEX', \$null, 'User'); \
  [Environment]::SetEnvironmentVariable('WSLENV', (\$items -join ':'), 'User')" >/dev/null

echo "enabled Codex Desktop router for future Windows app launches"
echo "CODEX_CLI_PATH=$wrapper"
echo "CODEX_RUNTIME_ROOT=$runtime_root"
echo "backup=$backup_file"
echo "restart Codex Desktop App for the new environment to take effect"
