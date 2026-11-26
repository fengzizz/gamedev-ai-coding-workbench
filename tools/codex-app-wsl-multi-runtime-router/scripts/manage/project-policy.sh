#!/usr/bin/env sh
set -eu

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
exec python3 - "$runtime_root" "$0" "$@" <<'PY'
from __future__ import annotations

import fcntl
import json
import os
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path


def fail(message: str, code: int = 2) -> None:
    print(message, file=sys.stderr)
    raise SystemExit(code)


def usage() -> None:
    fail(
        "usage: project-policy.sh set --project-root PATH --local-codex allow|deny "
        "--env-hook allow|deny --global-list enable|disable [--codex-mode legacy|project-local|app-wsl|auto]\n"
        "       project-policy.sh show [--project-root PATH]\n"
        "       project-policy.sh register-workspace --project-root PATH\n"
        "       project-policy.sh unregister-workspace --project-root PATH\n"
        "       project-policy.sh revoke --project-root PATH\n"
        "       project-policy.sh switch-codex --project-root PATH "
        "--mode legacy|project-local|app-wsl|auto [--wait SECONDS]\n"
        "       project-policy.sh switch-global --mode project-policy|app-wsl [--wait SECONDS]"
    )


def canonical_root(value: str) -> str:
    router = runtime_root / "codex-desktop-router.py"
    if not router.is_file():
        router = Path(sys.argv[2]).resolve().parent.parent / "runtime" / router.name
    result = subprocess.run(
        [sys.executable, str(router), "--canonical-project-root", value],
        capture_output=True, text=True, check=False,
    )
    if result.returncode != 0:
        fail(result.stderr.strip() or "project root resolution failed")
    return result.stdout.strip()


def same_root(path: str, root: str) -> bool:
    if path == root:
        return True
    try:
        return os.path.samefile(path, root)
    except OSError:
        return False


def matching_root(path: str, roots) -> str | None:
    if path in roots:
        return path
    return next((root for root in sorted(roots) if same_root(path, root)), None)


def parse_options(values: list[str]) -> dict[str, str]:
    result: dict[str, str] = {}
    index = 0
    while index < len(values):
        key = values[index]
        if not key.startswith("--") or index + 1 >= len(values):
            usage()
        result[key] = values[index + 1]
        index += 2
    return result


def load_policy(path: Path, *, preserve_fields: bool = False) -> dict[str, object]:
    if not path.exists():
        return {
            "schemaVersion": 3,
            "globalCodexMode": "project-policy",
            "globalCodexModeRevision": 0,
            "registeredProjectRoots": [],
            "projects": {},
        }
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"project policy is invalid: {path}: {exc}", 1)
    if not isinstance(value, dict) or value.get("schemaVersion") not in {1, 2, 3} or not isinstance(value.get("projects"), dict):
        fail(f"project policy has unsupported schema: {path}", 1)
    source_schema = value["schemaVersion"]
    projects = value["projects"]
    assert isinstance(projects, dict)
    original = {**value, "projects": projects.copy()} if preserve_fields and source_schema == 3 else None
    for root, raw_entry in list(projects.items()):
        if not isinstance(root, str) or not isinstance(raw_entry, dict):
            fail(f"project policy has invalid project entry: {root!r}", 1)
        entry = dict(raw_entry)
        for key in ("allowLocalCodex", "allowEnvHook", "listEnabled"):
            if key in entry and not isinstance(entry[key], bool):
                fail(f"project policy has invalid {key} for {root}", 1)
        entry.setdefault("allowLocalCodex", False)
        entry.setdefault("allowEnvHook", False)
        entry.setdefault("listEnabled", True)
        if source_schema == 1:
            entry["codexMode"] = "legacy"
            entry["codexModeRevision"] = 1
        else:
            entry.setdefault("codexMode", "legacy")
            entry.setdefault("codexModeRevision", 0)
        if entry["codexMode"] not in {"legacy", "project-local", "app-wsl", "auto"}:
            fail(f"project policy has invalid codexMode for {root}", 1)
        if not isinstance(entry["codexModeRevision"], int) or isinstance(entry["codexModeRevision"], bool) or entry["codexModeRevision"] < 0:
            fail(f"project policy has invalid codexModeRevision for {root}", 1)
        projects[root] = entry
    if source_schema == 3:
        global_mode = value.get("globalCodexMode", "project-policy")
        global_revision = value.get("globalCodexModeRevision", 0)
        if global_mode not in {"project-policy", "app-wsl"}:
            fail(f"project policy has invalid globalCodexMode: {global_mode!r}", 1)
        if not isinstance(global_revision, int) or isinstance(global_revision, bool) or global_revision < 0:
            fail(f"project policy has invalid globalCodexModeRevision: {global_revision!r}", 1)
    else:
        global_mode = "project-policy"
        global_revision = 0
    value["schemaVersion"] = 3
    value["globalCodexMode"] = global_mode
    value["globalCodexModeRevision"] = global_revision
    roots = value.setdefault("registeredProjectRoots", [])
    if not isinstance(roots, list) or any(
        not isinstance(root, str) or not Path(root).is_absolute() for root in roots
    ):
        fail("registeredProjectRoots must contain absolute WSL paths", 1)
    if original is not None:
        return {**original, "registeredProjectRoots": roots}
    return value


def write_policy(path: Path, value: dict[str, object]) -> None:
    descriptor, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            json.dump(value, output, ensure_ascii=False, indent=2, sort_keys=True)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temp_name, 0o600)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


if len(sys.argv) < 4:
    usage()

runtime_root = Path(sys.argv[1]).expanduser().resolve(strict=False)
command = sys.argv[3]
options = parse_options(sys.argv[4:])
state_dir = runtime_root / "router-state"
policy_file = state_dir / "project-policy.json"
lock_file = state_dir / "state.lock"
state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
state_dir.chmod(0o700)

if command == "show":
    if set(options) - {"--project-root"}:
        usage()
    policy = load_policy(policy_file)
    projects = policy["projects"]
    assert isinstance(projects, dict)
    roots = policy["registeredProjectRoots"]
    if "--project-root" in options:
        root = canonical_root(options["--project-root"])
        key = matching_root(root, projects)
        projects = {root: projects.get(key, {})}
        roots = [registered for registered in roots if same_root(root, registered)]
    print(json.dumps({
        "schemaVersion": 3,
        "globalCodexMode": policy["globalCodexMode"],
        "globalCodexModeRevision": policy["globalCodexModeRevision"],
        "registeredProjectRoots": roots,
        "projects": projects,
    }, ensure_ascii=False, indent=2, sort_keys=True))
    raise SystemExit(0)

if command in {"register-workspace", "unregister-workspace"}:
    if set(options) != {"--project-root"}:
        usage()
    root = canonical_root(options["--project-root"])
    registering = command == "register-workspace"
    if registering and not Path(root).is_dir():
        fail(f"cannot register a missing workspace: {root}")
    with lock_file.open("a+b") as lock:
        lock_file.chmod(0o600)
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        policy = load_policy(policy_file, preserve_fields=True)
        roots = policy["registeredProjectRoots"]
        current = matching_root(root, roots)
        if registering and current is None:
            roots.append(root)
            roots.sort()
            write_policy(policy_file, policy)
        elif not registering and current is not None:
            roots[:] = [entry for entry in roots if not same_root(root, entry)]
            write_policy(policy_file, policy)
    print(f"project_root={current or root} workspace_registered={str(registering).lower()}")
    raise SystemExit(0)

if command == "switch-global":
    if set(options) - {"--mode", "--wait"} or "--mode" not in options:
        usage()
    if options["--mode"] not in {"project-policy", "app-wsl"}:
        usage()
    try:
        wait_seconds = float(options.get("--wait", "0"))
    except ValueError:
        usage()
    if wait_seconds < 0:
        usage()
    if options["--mode"] == "app-wsl":
        router = runtime_root / "codex-desktop-router.py"
        if not router.is_file():
            fail(f"Codex router is missing: {router}", 1)
        probe = subprocess.run([str(router), "--probe-global-mode", "app-wsl"], text=True, capture_output=True, check=False)
        if probe.returncode != 0:
            fail((probe.stderr or probe.stdout).strip() or "global Codex mode preflight failed", 1)
    with lock_file.open("a+b") as lock:
        lock_file.chmod(0o600)
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        policy = load_policy(policy_file)
        old_mode = policy["globalCodexMode"]
        old_revision = policy["globalCodexModeRevision"]
        assert isinstance(old_mode, str) and isinstance(old_revision, int)
        policy["globalCodexMode"] = options["--mode"]
        policy["globalCodexModeRevision"] = old_revision + (1 if old_mode != options["--mode"] else 0)
        policy["globalUpdatedAt"] = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        write_policy(policy_file, policy)
        fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
    desired_revision = policy["globalCodexModeRevision"]
    print(f"global_codex_mode={policy['globalCodexMode']} desired_global_revision={desired_revision}")
    if wait_seconds <= 0:
        print(f"switch_result=requested scope=global mode={policy['globalCodexMode']} desired_global_revision={desired_revision}")
        raise SystemExit(0)
    profile_map_file = state_dir / "profile-map.json"
    deadline = time.monotonic() + wait_seconds
    while time.monotonic() < deadline:
        try:
            profile_map = json.loads(profile_map_file.read_text(encoding="utf-8")) if profile_map_file.exists() else {}
        except (OSError, json.JSONDecodeError):
            profile_map = {}
        active = [
            value for value in profile_map.values()
            if isinstance(value, dict) and value.get("projectRoot") and value.get("activeAvailable") is not False
            and value.get("codexPath")
        ]
        failed = [value for value in active if value.get("switchStatus") == "failed" and value.get("desiredGlobalRevision") == desired_revision]
        if failed:
            fail(f"switch_result=failed scope=global mode={policy['globalCodexMode']} desired_global_revision={desired_revision}", 1)
        if all(
            value.get("configuredGlobalCodexMode") == policy["globalCodexMode"]
            and value.get("appliedGlobalRevision") == desired_revision
            for value in active
        ):
            print(f"switch_result=applied scope=global mode={policy['globalCodexMode']} applied_global_revision={desired_revision}")
            raise SystemExit(0)
        time.sleep(0.1)
    fail(f"switch_result=timeout scope=global mode={policy['globalCodexMode']} desired_global_revision={desired_revision}", 3)

if command not in {"set", "revoke", "switch-codex"}:
    usage()
if "--project-root" not in options:
    usage()
root = canonical_root(options["--project-root"])

if command == "set":
    required = {"--project-root", "--local-codex", "--env-hook", "--global-list"}
    if not required <= set(options) or set(options) - required != ({"--codex-mode"} if "--codex-mode" in options else set()):
        usage()
    if options["--local-codex"] not in {"allow", "deny"}:
        usage()
    if options["--env-hook"] not in {"allow", "deny"}:
        usage()
    if options["--global-list"] not in {"enable", "disable"}:
        usage()
    if options.get("--codex-mode", "legacy") not in {"legacy", "project-local", "app-wsl", "auto"}:
        usage()
    allow_local = options["--local-codex"] == "allow"
    allow_hook = options["--env-hook"] == "allow"
    if (allow_local or allow_hook) and not Path(root).is_dir():
        fail(f"cannot authorize executable files for missing project root: {root}")
    entry = {
        "allowLocalCodex": allow_local,
        "allowEnvHook": allow_hook,
        "listEnabled": options["--global-list"] == "enable",
        "updatedAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
    }
elif command == "revoke":
    if set(options) != {"--project-root"}:
        usage()
    entry = None
else:
    allowed = {"--project-root", "--mode", "--wait"}
    if set(options) - allowed or "--mode" not in options:
        usage()
    if options["--mode"] not in {"legacy", "project-local", "app-wsl", "auto"}:
        usage()
    try:
        wait_seconds = float(options.get("--wait", "0"))
    except ValueError:
        usage()
    if wait_seconds < 0:
        usage()
    router = runtime_root / "codex-desktop-router.py"
    if not router.is_file():
        fail(f"Codex router is missing: {router}", 1)
    probe = subprocess.run([str(router), "--probe-codex-mode", root, options["--mode"]], text=True, capture_output=True, check=False)
    if probe.returncode != 0:
        fail((probe.stderr or probe.stdout).strip() or "Codex mode preflight failed", 1)
    entry = None

with lock_file.open("a+b") as lock:
    lock_file.chmod(0o600)
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
    policy = load_policy(policy_file)
    projects = policy["projects"]
    assert isinstance(projects, dict)
    project_key = matching_root(root, projects) or root
    existing = projects.get(project_key, {})
    if not isinstance(existing, dict):
        existing = {}
    if command == "revoke":
        entry = dict(existing)
        entry["allowLocalCodex"] = False
        entry["allowEnvHook"] = False
        entry.setdefault("listEnabled", True)
        entry.setdefault("codexMode", "legacy")
        entry.setdefault("codexModeRevision", 0)
        entry["updatedAt"] = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    elif command == "set":
        assert isinstance(entry, dict)
        entry["codexMode"] = options.get("--codex-mode", existing.get("codexMode", "legacy"))
        entry["codexModeRevision"] = existing.get("codexModeRevision", 0)
        if entry["codexMode"] != existing.get("codexMode", "legacy"):
            entry["codexModeRevision"] += 1
    else:
        entry = dict(existing)
        entry.setdefault("allowLocalCodex", False)
        entry.setdefault("allowEnvHook", False)
        entry.setdefault("listEnabled", True)
        old_mode = entry.get("codexMode", "legacy")
        old_revision = entry.get("codexModeRevision", 0)
        entry["codexMode"] = options["--mode"]
        entry["codexModeRevision"] = old_revision + (1 if old_mode != options["--mode"] else 0)
        entry["updatedAt"] = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    assert isinstance(entry, dict)
    projects[project_key] = entry
    write_policy(policy_file, policy)
    fcntl.flock(lock.fileno(), fcntl.LOCK_UN)

print(
    f"project_root={root} allow_local_codex={str(entry['allowLocalCodex']).lower()} "
    f"allow_env_hook={str(entry['allowEnvHook']).lower()} list_enabled={str(entry['listEnabled']).lower()} "
    f"codex_mode={entry['codexMode']} desired_revision={entry['codexModeRevision']}"
)
if command == "switch-codex":
    desired_revision = entry["codexModeRevision"]
    if wait_seconds <= 0:
        print(f"switch_result=requested project_root={root} mode={entry['codexMode']} desired_revision={desired_revision}")
        raise SystemExit(0)
    profile_map_file = state_dir / "profile-map.json"
    deadline = time.monotonic() + wait_seconds
    while time.monotonic() < deadline:
        try:
            profile_map = json.loads(profile_map_file.read_text(encoding="utf-8")) if profile_map_file.exists() else {}
        except (OSError, json.JSONDecodeError):
            profile_map = {}
        matching = [
            (value["projectRoot"] != root, name, value)
            for name, value in profile_map.items()
            if isinstance(value, dict) and isinstance(value.get("projectRoot"), str)
            and same_root(root, value["projectRoot"])
        ]
        if matching:
            status = min(matching)[2]
            if status.get("switchStatus") == "failed" and status.get("desiredRevision") == desired_revision:
                fail(f"switch_result=failed project_root={root} mode={entry['codexMode']} error={status.get('lastSwitchError', '')}", 1)
            if status.get("appliedRevision") == desired_revision and status.get("configuredCodexMode") == entry["codexMode"]:
                print(
                    f"switch_result=applied project_root={root} mode={entry['codexMode']} "
                    f"desired_revision={desired_revision} active_source={status.get('codexSource', '')} "
                    f"active_version={status.get('codexVersion', '')}"
                )
                raise SystemExit(0)
        time.sleep(0.2)
    fail(f"switch_result=timeout project_root={root} mode={entry['codexMode']} desired_revision={desired_revision}", 3)
PY
