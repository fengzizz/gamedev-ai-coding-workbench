#!/usr/bin/env sh
set -eu

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
exec python3 -B - "$runtime_root" "$@" <<'PY'
from __future__ import annotations

import hashlib
import json
import os
import stat
import subprocess
import sys
from pathlib import Path
from typing import Any


TARGETS = {
    "ensure-profile.sh": 0o700,
    "codex-desktop-wrapper.sh": 0o700,
    "codex-desktop-router.py": 0o700,
    "enable-desktop-router.sh": 0o700,
    "disable-desktop-router.sh": 0o700,
    "desktop-router-status.sh": 0o700,
    "project-policy.sh": 0o700,
    "migrate-shared-config.sh": 0o700,
    "restore-runtime.sh": 0o700,
    "readme.txt": 0o600,
}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def read_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8-sig"))


def safe_text(value: object) -> str:
    return str(value).replace("\n", " ").replace("\r", " ")


def value_status(value: object) -> str:
    return "set" if isinstance(value, str) and bool(value) else "unset"


def is_plugin_cache_path(relative: Path) -> bool:
    return len(relative.parts) >= 4 and relative.parts[1:4] == ("home", "plugins", "cache")


def probe_cli(root: Path) -> dict:
    try:
        result = subprocess.run(
            [str(root / "codex-desktop-router.py"), "--probe-public-selection"],
            stdin=subprocess.DEVNULL, capture_output=True, timeout=20, check=True,
        )
        report = json.loads(result.stdout)
        for role in ("public", "managed"):
            item = report[role]
            if item["ok"] is True:
                if not all(isinstance(item[field], str) and item[field] for field in ("path", "version", "channel", "source")):
                    return {}
            elif item["ok"] is not False or item["reason"] not in ("unavailable", "invalid", "changed_during_probe"):
                return {}
        return report
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError):
        return {}


def selection_changed(entry: dict, report: dict) -> str:
    if entry.get("switchStatus") in ("pending", "failed") or entry.get("activeAvailable") is False:
        return "unknown"
    source = entry.get("codexSource")
    if source == "project-local":
        return "n/a"
    if source == "app-wsl":
        candidate = report.get("managed")
    elif source in ("public-control", "public-fallback"):
        candidate = report.get("public")
    else:
        return "unknown"
    if not candidate or not candidate["ok"]:
        return "unknown"
    complete = True
    for field, key in (("codexPath", "path"), ("codexVersion", "version"), ("codexChannel", "channel")):
        previous = entry.get(field)
        if not isinstance(previous, str) or previous in ("", "unknown"):
            complete = False
        elif key == "path":
            if os.path.normpath(previous) != os.path.normpath(candidate[key]):
                return "true"
        elif previous != candidate[key]:
            return "true"
    return "false" if complete else "unknown"


options = sys.argv[2:]
if len(set(options)) != len(options) or set(options) - {"--strict", "--probe-cli"}:
    raise SystemExit("usage: desktop-router-status.sh [--strict] [--probe-cli]")
strict = "--strict" in options

runtime_root = Path(sys.argv[1]).expanduser().resolve(strict=False)
bridge = None
login = None
if (runtime_root / "desktop_router_bridge.py").is_file():
    sys.path.insert(0, str(runtime_root))
    import desktop_router_bridge as bridge
if (runtime_root / "desktop_router_login.py").is_file():
    sys.path.insert(0, str(runtime_root))
    import desktop_router_login as login
state_dir = runtime_root / "router-state"
manifest_path = state_dir / "runtime-manifest.json"
policy_path = state_dir / "project-policy.json"
profile_map_path = state_dir / "profile-map.json"
thread_map_path = state_dir / "thread-map.json"
errors: list[str] = []
warnings: list[str] = []

print(f"runtime_root={runtime_root}")
print(f"strict={str(strict).lower()}")

manifest: dict[str, Any] | None = None
manifest_status = "missing"
if not manifest_path.is_file():
    errors.append("runtime manifest is missing")
else:
    try:
        loaded = read_json(manifest_path)
        if not isinstance(loaded, dict) or loaded.get("schemaVersion") not in (1, 2) or loaded.get("runtimeRoot") != str(runtime_root):
            raise ValueError("unsupported schema or runtime root")
        if loaded["schemaVersion"] == 2:
            if bridge is None:
                raise ValueError("bridge deployment helper is missing")
            TARGETS.update(bridge.BRIDGE_TARGETS)
        if loaded.get("entryMode") == "wsl-login":
            if login is None:
                raise ValueError("WSL login deployment helper is missing")
            TARGETS.update(login.TARGETS)
        files = loaded.get("files")
        if not isinstance(files, dict) or set(files) != set(TARGETS):
            raise ValueError("installed target set is incomplete")
        manifest = loaded
        manifest_status = "ok"
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        manifest_status = "invalid"
        errors.append(f"runtime manifest is invalid: {exc}")

installed_hashes: dict[str, str] = {}
for name, expected_mode in TARGETS.items():
    path = runtime_root / name
    if not path.is_file() or path.is_symlink():
        errors.append(f"installed target is missing or not a regular file: {name}")
        continue
    actual_mode = stat.S_IMODE(path.stat().st_mode)
    if actual_mode != expected_mode:
        errors.append(f"installed target mode mismatch: {name} expected={expected_mode:04o} actual={actual_mode:04o}")
    actual_hash = sha256(path)
    installed_hashes[name] = actual_hash
    if manifest is not None:
        metadata = manifest["files"].get(name)
        if not isinstance(metadata, dict) or metadata.get("sha256") != actual_hash or metadata.get("mode") != f"{expected_mode:04o}":
            manifest_status = "mismatch"
            errors.append(f"installed target does not match manifest: {name}")

policy_status = "missing"
policy_projects: dict[str, Any] = {}
global_codex_mode = "project-policy"
global_codex_revision = 0
if policy_path.exists():
    try:
        loaded = read_json(policy_path)
        if not isinstance(loaded, dict) or loaded.get("schemaVersion") not in {1, 2, 3} or not isinstance(loaded.get("projects"), dict):
            raise ValueError("unsupported schema")
        if loaded["schemaVersion"] == 3:
            global_codex_mode = loaded.get("globalCodexMode", "project-policy")
            global_codex_revision = loaded.get("globalCodexModeRevision", 0)
            if global_codex_mode not in {"project-policy", "app-wsl"}:
                raise ValueError("invalid globalCodexMode")
            if not isinstance(global_codex_revision, int) or isinstance(global_codex_revision, bool) or global_codex_revision < 0:
                raise ValueError("invalid globalCodexModeRevision")
        for root, entry in loaded["projects"].items():
            if not isinstance(root, str) or not isinstance(entry, dict):
                raise ValueError("invalid project entry")
            for key in ("allowLocalCodex", "allowEnvHook", "listEnabled"):
                if not isinstance(entry.get(key), bool):
                    raise ValueError(f"invalid {key} for {root}")
            mode = entry.get("codexMode", "legacy")
            revision = entry.get("codexModeRevision", 0)
            if mode not in {"legacy", "project-local", "app-wsl", "auto"}:
                raise ValueError(f"invalid codexMode for {root}")
            if not isinstance(revision, int) or isinstance(revision, bool) or revision < 0:
                raise ValueError(f"invalid codexModeRevision for {root}")
        policy_projects = loaded["projects"]
        policy_status = "ok"
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        policy_status = "invalid"
        errors.append(f"project policy is invalid: {exc}")
else:
    warnings.append("project policy is missing; all project execution remains denied")


def load_map(path: Path, label: str) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        value = read_json(path)
        if not isinstance(value, dict):
            raise ValueError("root must be an object")
        return value
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        errors.append(f"{label} is invalid: {exc}")
        return {}


profile_map = load_map(profile_map_path, "profile map")
thread_map = load_map(thread_map_path, "thread map")
shared_config = runtime_root / "shared" / "config.toml"
shared_config_status = "missing"
if shared_config.is_file() and not shared_config.is_symlink():
    try:
        import tomllib

        shared_value = tomllib.loads(shared_config.read_text(encoding="utf-8-sig"))
        if "sqlite_home" in shared_value:
            raise ValueError("top-level sqlite_home overrides per-profile CODEX_SQLITE_HOME")
        shared_config_status = "ok"
    except (OSError, ValueError, tomllib.TOMLDecodeError) as exc:
        shared_config_status = "invalid"
        errors.append(f"shared config is invalid: {exc}")
else:
    errors.append("shared config is missing or is not a regular file")

if shared_config_status == "ok":
    expected_config = shared_config.resolve()
    for profile_dir in sorted(runtime_root.iterdir()):
        if not profile_dir.is_dir() or not (profile_dir.name == "desktop" or profile_dir.name.startswith("desktop-")):
            continue
        profile_config = profile_dir / "home" / "config.toml"
        if not profile_config.is_symlink() or profile_config.resolve(strict=False) != expected_config:
            errors.append(f"profile config does not point to shared config: {profile_config.relative_to(runtime_root)}")
active_roots = 0
stale_roots = 0
missing_version_profiles = 0
for profile, entry in profile_map.items():
    if not isinstance(entry, dict):
        errors.append(f"profile map entry is invalid: {profile}")
        continue
    root = entry.get("projectRoot")
    if isinstance(root, str) and root:
        if Path(root).is_dir():
            active_roots += 1
        else:
            stale_roots += 1
            warnings.append(f"mapped project root no longer exists: {root}")
    if profile.startswith("desktop-") and not isinstance(entry.get("codexVersion"), str):
        missing_version_profiles += 1

if missing_version_profiles:
    warnings.append(f"profiles without selected Codex version metadata: {missing_version_profiles}")
for root, entry in policy_projects.items():
    if not Path(root).is_dir():
        warnings.append(f"policy project root no longer exists: {root}")
    if entry.get("listEnabled") is False:
        warnings.append(f"project is excluded from global thread/list: {root}")
    mode = entry.get("codexMode", "legacy")
    effective_mode = "app-wsl" if global_codex_mode == "app-wsl" else mode
    revision = entry.get("codexModeRevision", 0)
    matches = [value for value in profile_map.values() if isinstance(value, dict) and value.get("projectRoot") == root]
    if matches:
        active = matches[0]
        status = active.get("switchStatus")
        if status == "failed":
            errors.append(f"Codex mode switch failed for {root}: reason=upstream-switch-failed")
        elif status == "pending":
            warnings.append(f"Codex mode switch is pending for {root}: reason=profile-busy")
        applied = active.get("appliedRevision")
        if isinstance(applied, int) and applied != revision:
            warnings.append(f"Codex mode revision drift for {root}: desired={revision} applied={applied}")
        configured = active.get("effectiveCodexMode", active.get("configuredCodexMode"))
        if isinstance(configured, str) and configured != effective_mode:
            warnings.append(f"Codex mode drift for {root}: desired={effective_mode} active={configured}")
        applied_global = active.get("appliedGlobalRevision")
        if isinstance(applied_global, int) and applied_global != global_codex_revision:
            warnings.append(
                f"global Codex mode revision drift for {root}: desired={global_codex_revision} applied={applied_global}"
            )

if runtime_root.exists() and stat.S_IMODE(runtime_root.stat().st_mode) & 0o077:
    errors.append(f"runtime root permissions are too broad: {stat.S_IMODE(runtime_root.stat().st_mode):04o}")
if runtime_root.exists():
    for path in runtime_root.rglob("*"):
        if path.is_symlink():
            continue
        relative = path.relative_to(runtime_root)
        mode = stat.S_IMODE(path.stat().st_mode)
        is_upstream_installation_id = (
            path.is_file()
            and path.name == "installation_id"
            and len(relative.parts) >= 3
            and relative.parts[-2] == "home"
            and relative.parts[0].startswith("desktop-")
        )
        if is_upstream_installation_id:
            if mode & 0o022:
                errors.append(f"upstream installation identifier is writable by group or other: {relative} mode={mode:04o}")
            continue
        if is_plugin_cache_path(relative):
            if mode & 0o022:
                errors.append(f"plugin cache path is writable by group or other: {relative} mode={mode:04o}")
            continue
        sensitive = path.is_dir() or "router-state" in relative.parts or "backups" in relative.parts or any(
            part.startswith("desktop-") or part == "desktop" for part in relative.parts
        )
        if sensitive and mode & 0o077:
            errors.append(f"sensitive path permissions are too broad: {relative} mode={mode:04o}")

router_path = str((runtime_root / "codex-desktop-router.py").resolve(strict=False))
router_processes: list[int] = []
for proc_dir in Path("/proc").glob("[0-9]*"):
    try:
        args = (proc_dir / "cmdline").read_bytes().split(b"\0")
        decoded = [item.decode("utf-8", errors="replace") for item in args if item]
        if router_path in decoded:
            router_processes.append(int(proc_dir.name))
    except (OSError, ValueError):
        continue

wrapper = str((runtime_root / "codex-desktop-wrapper.sh").resolve(strict=False))
entry_status = "unknown"
entry_mode = "unknown"
entry_details: dict = {}
windows_cli = ""
windows_runtime = ""
windows_wslenv = ""
windows_real = ""
is_bridge = manifest is not None and manifest["schemaVersion"] == 2
is_login = manifest is not None and manifest.get("entryMode") == "wsl-login"
try:
    if os.environ.get("CODEX_ROUTER_STATUS_SKIP_WINDOWS") == "1":
        raise RuntimeError("inspection disabled by CODEX_ROUTER_STATUS_SKIP_WINDOWS")
    if is_bridge:
        check = manifest.get("windowsBridge") or {}
        win_file = Path(bridge.wslpath("-u", check["path"]))
        if bridge.file_hash(win_file) != check.get("sha256"):
            manifest_status = "mismatch"
            errors.append("Windows bridge file does not match the installed manifest")
        entry_mode, entry_status, values, entry_details = bridge.inspect_entry(runtime_root, manifest)
        windows_cli = values.get("cliPath") or ""
        windows_wslenv = values.get("wslEnv") or ""
        if entry_status == "mismatch":
            errors.append("Windows Desktop entry does not match this bridge release")
    elif is_login:
        entry_mode, entry_status = login.inspect(runtime_root)
    else:
        script = (
            "$v=[ordered]@{"
            "cli=[Environment]::GetEnvironmentVariable('CODEX_CLI_PATH','User');"
            "runtime=[Environment]::GetEnvironmentVariable('CODEX_RUNTIME_ROOT','User');"
            "wslenv=[Environment]::GetEnvironmentVariable('WSLENV','User');"
            "version=[string](Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1 -ExpandProperty Version);"
            "real=[Environment]::GetEnvironmentVariable('CODEX_DESKTOP_REAL_CODEX','User')};"
            "$v|ConvertTo-Json -Compress"
        )
        result = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if result.returncode != 0:
            raise RuntimeError(result.stderr.strip() or f"exit {result.returncode}")
        values = json.loads(result.stdout.lstrip("\ufeff").strip())
        windows_cli = values.get("cli") or ""
        windows_runtime = values.get("runtime") or ""
        windows_wslenv = values.get("wslenv") or ""
        windows_real = values.get("real") or ""
        wslenv_items = {item for item in windows_wslenv.split(":") if item}
        if not windows_cli:
            entry_status = "disabled"
        elif (
            windows_cli == wrapper
            and windows_runtime == str(runtime_root)
            and not windows_real
            and {"CODEX_CLI_PATH", "CODEX_RUNTIME_ROOT"} <= wslenv_items
            and "CODEX_DESKTOP_REAL_CODEX" not in wslenv_items
        ):
            entry_status = "enabled"
        else:
            entry_status = "mismatch"
            errors.append("Windows user router environment is partially configured or points to another runtime")
        if entry_status == "enabled":
            entry_mode = "legacy"
            if values.get("version") == "26.1117.4957.0":
                entry_status = "mismatch"
                errors.append("This Desktop package cannot use the legacy Linux startup override")
        elif entry_status == "disabled":
            entry_mode = "official"
except (OSError, RuntimeError, subprocess.SubprocessError, ValueError, KeyError) as exc:
    target = errors if is_bridge or is_login else warnings
    target.append(f"Windows user environment could not be inspected: {exc}")

transaction_present = (state_dir / "program-install-transaction.json").exists()
entry_snapshot = state_dir / "entry-snapshot-v2.json"
if entry_snapshot.is_file():
    try:
        transaction_present |= read_json(entry_snapshot).get("phase") in ("prepared", "needs_recovery")
    except (OSError, ValueError, AttributeError):
        transaction_present = True
if transaction_present:
    errors.append("An interrupted Desktop router deployment requires recovery")
print("transaction_status=" + ("recovery_required" if transaction_present else "clean"))

print(f"release_id={manifest.get('releaseId', '') if manifest else ''}")
print(f"manifest_status={manifest_status}")
print(f"policy_status={policy_status}")
print(f"global_codex_status=mode={global_codex_mode} revision={global_codex_revision}")
print(f"shared_config_status={shared_config_status}")
print(f"profile_count={len(profile_map)}")
print(f"thread_mapping_count={len(thread_map)}")
print(f"active_project_root_count={active_roots}")
print(f"stale_project_root_count={stale_roots}")
print(f"router_process_count={len(router_processes)}")
print("router_process_pids=" + ",".join(str(pid) for pid in router_processes))
print(f"entry_status={entry_status}")
print(f"entry_mode={entry_mode}")
for key, value in entry_details.items():
    print(f"{key}={safe_text(value)}")
print(f"wsl_CODEX_CLI_PATH_status={value_status(os.environ.get('CODEX_CLI_PATH'))}")
print(f"wsl_CODEX_RUNTIME_ROOT_status={value_status(os.environ.get('CODEX_RUNTIME_ROOT'))}")
print(f"wsl_WSLENV_status={value_status(os.environ.get('WSLENV'))}")
print(f"windows_CODEX_CLI_PATH_status={value_status(windows_cli)}")
print(f"windows_CODEX_RUNTIME_ROOT_status={value_status(windows_runtime)}")
print(f"windows_WSLENV_status={value_status(windows_wslenv)}")
report = {}
if "--probe-cli" in options:
    report = probe_cli(runtime_root)
    for role in ("public", "managed"):
        item = report.get(role, {"ok": False, "reason": "probe_failed"})
        print(f"cli_probe_status={role} ok={str(item['ok']).lower()} "
              f"next_version={safe_text(item.get('version', ''))} next_channel={safe_text(item.get('channel', ''))} "
              f"reason={item.get('reason', '')}")
control = profile_map.get("desktop-control")
if not isinstance(control, dict):
    control = {}
print(f"control_cli_status=last_source={safe_text(control.get('codexSource', ''))} "
      f"last_version={safe_text(control.get('codexVersion', ''))} "
      f"last_channel={safe_text(control.get('codexChannel', 'unknown'))} "
      f"selection_changed={selection_changed(control, report)}")
for root, entry in sorted(policy_projects.items()):
    matching = [value for value in profile_map.values() if isinstance(value, dict) and value.get("projectRoot") == root]
    active = matching[0] if matching else {}
    print(
        "project_codex_status="
        f"root={safe_text(root)} global_mode={global_codex_mode} "
        f"project_mode={entry.get('codexMode', 'legacy')} "
        f"effective_mode={'app-wsl' if global_codex_mode == 'app-wsl' else entry.get('codexMode', 'legacy')} "
        f"desired_revision={entry.get('codexModeRevision', 0)} "
        f"applied_revision={active.get('appliedRevision', '')} "
        f"switch_status={active.get('switchStatus', 'not-started')} "
        f"active_source={active.get('codexSource', '')} "
        f"active_version={safe_text(active.get('codexVersion', ''))} "
        f"last_channel={safe_text(active.get('codexChannel', 'unknown'))} "
        f"selection_changed={selection_changed(active, report)}"
    )
for message in warnings:
    print("warning=" + safe_text(message))
for message in errors:
    print("error=" + safe_text(message))
print("runtime_status=" + ("ok" if not errors else "error"))
if strict and errors:
    raise SystemExit(1)
PY
