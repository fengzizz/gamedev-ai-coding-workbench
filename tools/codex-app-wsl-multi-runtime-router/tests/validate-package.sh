#!/usr/bin/env bash
set -euo pipefail

deployment_ready=0
windows_bridge=""
wsl_login=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --deployment-ready) deployment_ready=1; shift ;;
    --wsl-login) wsl_login=1; shift ;;
    --windows-bridge)
      if [[ $# -lt 2 || "$2" != /* || -n "$windows_bridge" ]]; then
        echo "--windows-bridge requires one WSL absolute path" >&2
        exit 2
      fi
      windows_bridge="$2"
      shift 2 ;;
    *) echo "usage: validate-package.sh [--deployment-ready] [--windows-bridge PATH | --wsl-login]" >&2; exit 2 ;;
  esac
done
if [[ -n "$windows_bridge" && "$wsl_login" -eq 1 ]]; then
  echo "--wsl-login and --windows-bridge select different releases" >&2
  exit 2
fi

package_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
validation_root="$(mktemp -d)"
pycache_dir="$validation_root/pycache"
runtime_root="$validation_root/runtime"
dry_run_root="$validation_root/dry-run-runtime"
package_copy="$validation_root/package-v2"
trap 'rm -rf -- "$validation_root"' EXIT

main_document="$package_root/Plan_Codex_App_WSL_Multi_Runtime_Router.md"
mapfile -d '' root_files < <(find "$package_root" -maxdepth 1 -type f -print0)
if [[ "${#root_files[@]}" -ne 1 || "${root_files[0]}" != "$main_document" ]]; then
  echo "package root must contain only the main plan document: $main_document" >&2
  exit 1
fi
if ! head -n 20 "$main_document" | grep -q '文档定位'; then
  echo "main plan must declare its positioning at the beginning" >&2
  exit 1
fi

required_files=(
  scripts/runtime/codex-desktop-router.py
  scripts/runtime/codex-desktop-wrapper.sh
  scripts/runtime/codex-desktop-wsl-bridge
  scripts/runtime/codex-desktop-wsl-login.sh
  scripts/windows/CodexDesktopWslBridge.cs
  scripts/windows/build-windows-bridge.ps1
  scripts/manage/desktop_router_bridge.py
  scripts/manage/desktop_router_login.py
  scripts/manage/desktop-router-windows.ps1
  scripts/runtime/ensure-profile.sh
  scripts/manage/install-runtime.sh
  scripts/manage/enable-desktop-router.sh
  scripts/manage/disable-desktop-router.sh
  scripts/manage/desktop-router-status.sh
  scripts/manage/project-policy.sh
  scripts/manage/migrate-shared-config.sh
  scripts/manage/restore-runtime.sh
  templates/codex_env.sh.example
  templates/project-policy.json.example
  templates/runtime-readme.txt
  tests/test_router_helpers.py
  tests/test_project_policy.py
  tests/test_status.py
  tests/test_shared_config.py
  tests/test_section_position.py
  tests/test_startup_config.py
  tests/validate-package.sh
)
for relative in "${required_files[@]}"; do
  [[ -f "$package_root/$relative" ]] || { echo "required package file is missing: $relative" >&2; exit 1; }
done
echo "gate=required-files status=passed count=${#required_files[@]}"

while IFS= read -r -d '' shell_file; do
  if head -n 1 "$shell_file" | grep -q 'bash'; then
    bash -n "$shell_file"
  else
    sh -n "$shell_file"
  fi
  if LC_ALL=C grep -q $'\r' "$shell_file"; then
    echo "CRLF is not allowed in shell script: $shell_file" >&2
    exit 1
  fi
done < <(find "$package_root" -path "$package_root/backups" -prune -o -type f \( -name '*.sh' -o -name '*.bash' \) -print0)
sh -n "$package_root/scripts/runtime/codex-desktop-wsl-bridge"
PYTHONPYCACHEPREFIX="$pycache_dir" python3 -m py_compile \
  "$package_root/scripts/runtime/codex-desktop-router.py" \
  "$package_root/scripts/manage/desktop_router_bridge.py" \
  "$package_root/scripts/manage/desktop_router_login.py" \
  "$package_root/tests/test_router_helpers.py" \
  "$package_root/tests/test_project_policy.py" \
  "$package_root/tests/test_status.py" \
  "$package_root/tests/test_shared_config.py" \
  "$package_root/tests/test_section_position.py" \
  "$package_root/tests/test_startup_config.py"
echo "gate=syntax-and-eol status=passed"

PYTHONPYCACHEPREFIX="$pycache_dir" python3 "$package_root/tests/test_router_helpers.py"
echo "gate=router-unit-tests status=passed"

PYTHONPYCACHEPREFIX="$pycache_dir" python3 "$package_root/tests/test_project_policy.py"
echo "gate=project-policy-tests status=passed"

PYTHONPYCACHEPREFIX="$pycache_dir" python3 "$package_root/tests/test_status.py"
echo "gate=status-tests status=passed"

PYTHONPYCACHEPREFIX="$pycache_dir" python3 "$package_root/tests/test_shared_config.py"
echo "gate=shared-config-tests status=passed count=6"

PYTHONPYCACHEPREFIX="$pycache_dir" python3 "$package_root/tests/test_section_position.py"
echo "gate=section-position-tests status=passed count=16"

PYTHONPYCACHEPREFIX="$pycache_dir" python3 "$package_root/tests/test_startup_config.py"
echo "gate=startup-config-tests status=passed"

sh "$package_root/scripts/manage/install-runtime.sh" --runtime-root "$dry_run_root" --dry-run
if [[ -e "$dry_run_root" ]]; then
  echo "installer dry-run modified the target runtime root" >&2
  exit 1
fi
echo "gate=installer-dry-run status=passed"

install_output="$(sh "$package_root/scripts/manage/install-runtime.sh" --runtime-root "$runtime_root")"
grep -q '^install_result=installed$' <<<"$install_output"
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/ensure-profile.sh" desktop-control
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/migrate-shared-config.sh" --check | \
  grep -q '^shared_config_status=ok$'
project_root="$validation_root/project"
mkdir -p "$project_root"
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" set \
  --project-root "$project_root" \
  --local-codex allow \
  --env-hook deny \
  --global-list enable >/dev/null
cp /bin/true "$project_root/codex"
chmod 0755 "$project_root/codex"
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" switch-codex \
  --project-root "$project_root" \
  --mode project-local | grep -q '^project_root='
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" show --project-root "$project_root" | \
  grep -q '"codexMode": "project-local"'
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" show --project-root "$project_root" | \
  grep -q '"schemaVersion": 3'
missing_root="$validation_root/missing-project"
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" set \
  --project-root "$missing_root" \
  --local-codex deny \
  --env-hook deny \
  --global-list disable >/dev/null
if CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" set \
  --project-root "$missing_root" \
  --local-codex allow \
  --env-hook deny \
  --global-list disable >/dev/null 2>&1; then
  echo "policy allowed executable authorization for a missing project root" >&2
  exit 1
fi
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" revoke --project-root "$project_root" >/dev/null
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/project-policy.sh" show --project-root "$project_root" | \
  grep -q '"allowLocalCodex": false'
echo "gate=project-policy status=passed"

validate_manifest() {
  python3 - "$runtime_root" <<'PY'
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
manifest = json.loads((root / "router-state/runtime-manifest.json").read_text(encoding="utf-8"))
assert manifest["schemaVersion"] == 1
assert manifest["runtimeRoot"] == str(root)
for name, metadata in manifest["files"].items():
    path = root / name
    assert path.is_file() and not path.is_symlink(), name
    assert hashlib.sha256(path.read_bytes()).hexdigest() == metadata["sha256"], name
    assert stat.S_IMODE(path.stat().st_mode) == int(metadata["mode"], 8), name
for path in root.rglob("*"):
    if path.is_symlink():
        continue
    relative = path.relative_to(root)
    sensitive = path.is_dir() or "router-state" in relative.parts or "backups" in relative.parts or any(
        part.startswith("desktop-") or part == "desktop" for part in relative.parts
    )
    if sensitive:
        assert stat.S_IMODE(path.stat().st_mode) & 0o077 == 0, (relative, oct(stat.S_IMODE(path.stat().st_mode)))
print(manifest["releaseId"])
PY
}

release_one="$(validate_manifest)"
CODEX_RUNTIME_ROOT="$runtime_root" CODEX_ROUTER_STATUS_SKIP_WINDOWS=1 \
  "$runtime_root/desktop-router-status.sh" --strict | grep -q '^runtime_status=ok$'
echo "gate=install-manifest-permissions-status status=passed"

mkdir -p "$package_copy"
cp -a "$package_root/scripts" "$package_root/templates" "$package_root/tests" "$package_copy/"
printf '\nValidation release variant.\n' >> "$package_copy/templates/runtime-readme.txt"

if CODEX_ROUTER_INSTALL_FAIL_AFTER=4 sh "$package_copy/scripts/manage/install-runtime.sh" \
  --runtime-root "$runtime_root" >/dev/null 2>&1; then
  echo "fault-injected installation unexpectedly succeeded" >&2
  exit 1
fi
release_after_failure="$(validate_manifest)"
[[ "$release_after_failure" == "$release_one" ]] || { echo "fault rollback changed the installed release" >&2; exit 1; }
echo "gate=install-failure-auto-rollback status=passed"

second_output="$(sh "$package_copy/scripts/manage/install-runtime.sh" --runtime-root "$runtime_root")"
grep -q '^install_result=installed$' <<<"$second_output"
release_two="$(validate_manifest)"
[[ "$release_two" != "$release_one" ]] || { echo "release variant did not change the release ID" >&2; exit 1; }
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/restore-runtime.sh" --latest --dry-run | \
  grep -q '^restore_result=dry-run$'
CODEX_RUNTIME_ROOT="$runtime_root" "$runtime_root/restore-runtime.sh" --latest | \
  grep -q '^restore_result=restored$'
release_after_restore="$(validate_manifest)"
[[ "$release_after_restore" == "$release_one" ]] || { echo "explicit restore did not recover the previous release" >&2; exit 1; }
CODEX_RUNTIME_ROOT="$runtime_root" CODEX_ROUTER_STATUS_SKIP_WINDOWS=1 \
  "$runtime_root/desktop-router-status.sh" --strict | grep -q '^runtime_status=ok$'
echo "gate=explicit-program-restore status=passed"

unchanged_output="$(sh "$package_root/scripts/manage/install-runtime.sh" --runtime-root "$runtime_root")"
grep -q '^install_result=unchanged$' <<<"$unchanged_output"
echo "gate=idempotent-install status=passed"

if find "$package_root" -path "$package_root/backups" -prune -o -type d -name '__pycache__' -print -quit | grep -q .; then
  echo "generated __pycache__ must not be stored in the package" >&2
  exit 1
fi
if [[ -n "$windows_bridge" ]]; then
  sh "$package_root/scripts/manage/install-runtime.sh" --runtime-root "$validation_root/bridge-dry-run" \
    --dry-run --windows-bridge "$windows_bridge" | grep -q '^install_result=dry-run$'
  [[ ! -e "$validation_root/bridge-dry-run" ]]
  windows_version="$("$windows_bridge" --version)"
  wsl_version="$(sh "$package_root/scripts/runtime/codex-desktop-wsl-bridge" --version)"
  [[ "$windows_version" =~ ^codex-cli[[:space:]][0-9] ]]
  [[ "$wsl_version" =~ ^codex-cli[[:space:]][0-9] ]]
  echo "gate=bridge-main-flow status=passed windows=$windows_version wsl=$wsl_version"
fi
if [[ "$wsl_login" -eq 1 ]]; then
  login_root="$validation_root/wsl-login"
  sh "$package_root/scripts/manage/install-runtime.sh" --runtime-root "$login_root" \
    --wsl-login --dry-run | grep -q '^install_result=dry-run$'
  [[ ! -e "$login_root" ]]
  sh "$package_root/scripts/manage/install-runtime.sh" --runtime-root "$login_root" \
    --wsl-login | grep -q '^install_result=installed$'
  cmp "$package_root/templates/runtime-readme.txt" "$login_root/readme.txt"
  python3 -B "$package_root/tests/check-wsl-login.py" "$login_root"
  CODEX_RUNTIME_ROOT="$login_root" "$login_root/restore-runtime.sh" --latest | grep -q '^restore_result=restored$'
  [[ ! -e "$login_root/codex-desktop-wsl-login.sh" ]]
  echo "gate=wsl-login-main-flow status=passed"
fi
echo "package_validation=passed"
if [[ "$deployment_ready" -eq 1 && ( -n "$windows_bridge" || "$wsl_login" -eq 1 ) ]]; then
  echo "deployment_ready=yes"
elif [[ "$deployment_ready" -eq 1 ]]; then
  echo "legacy_deployment_ready=yes"
fi
