#!/usr/bin/env sh
set -eu

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec python3 -B - "$runtime_root" "$script_dir" "$@" <<'PY'
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import shutil
import stat
import sys
import tempfile
from pathlib import Path
from typing import Any


TARGETS = {
    "ensure-profile.sh",
    "codex-desktop-wrapper.sh",
    "codex-desktop-router.py",
    "enable-desktop-router.sh",
    "disable-desktop-router.sh",
    "desktop-router-status.sh",
    "project-policy.sh",
    "migrate-shared-config.sh",
    "restore-runtime.sh",
    "readme.txt",
}
LOGIN_TARGETS = {"codex-desktop-wsl-login.sh", "desktop_router_login.py"}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def safe_runtime_root(value: str) -> Path:
    path = Path(value).expanduser().resolve(strict=False)
    if not path.is_absolute() or path in {Path("/"), Path.home().resolve()}:
        raise SystemExit(f"refusing unsafe runtime root: {path}")
    return path


def read_json(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError(f"invalid manifest {path}: {exc}") from exc
    if not isinstance(value, dict):
        raise RuntimeError(f"manifest must contain an object: {path}")
    return value


def atomic_copy(source: Path, destination: Path, mode: int) -> None:
    descriptor, temp_name = tempfile.mkstemp(prefix=f".{destination.name}.", suffix=".restore", dir=destination.parent)
    os.close(descriptor)
    temp = Path(temp_name)
    try:
        shutil.copyfile(source, temp)
        temp.chmod(mode)
        os.replace(temp, destination)
    finally:
        if temp.exists():
            temp.unlink()


def validate_backup(runtime_root: Path, backup_dir: Path) -> dict[str, Any]:
    backups_root = (runtime_root / "backups").resolve(strict=False)
    resolved = backup_dir.expanduser().resolve(strict=True)
    try:
        resolved.relative_to(backups_root)
    except ValueError as exc:
        raise RuntimeError(f"backup directory is outside runtime backups: {resolved}") from exc
    manifest = read_json(resolved / "backup-manifest.json")
    if manifest.get("schemaVersion") != 1 or manifest.get("runtimeRoot") != str(runtime_root):
        raise RuntimeError(f"backup manifest does not belong to runtime root: {resolved}")
    files = manifest.get("files")
    absent = manifest.get("absentTargets")
    if not isinstance(files, dict) or not isinstance(absent, list) or not all(isinstance(item, str) for item in absent):
        raise RuntimeError(f"backup manifest has invalid target metadata: {resolved}")
    file_names = set(files)
    absent_names = set(absent)
    declared = file_names | absent_names
    if file_names & absent_names or declared not in (TARGETS, TARGETS | LOGIN_TARGETS):
        raise RuntimeError(f"backup manifest target set is incomplete: {resolved}")
    if declared != TARGETS or (runtime_root / "desktop_router_login.py").is_file():
        TARGETS.update(LOGIN_TARGETS)
        manifest["absentTargets"] = sorted(absent_names | (TARGETS - declared))
    for name, metadata in files.items():
        if not isinstance(metadata, dict) or not isinstance(metadata.get("sha256"), str):
            raise RuntimeError(f"backup metadata is invalid: {name}")
        try:
            mode = int(str(metadata.get("mode")), 8)
        except (TypeError, ValueError) as exc:
            raise RuntimeError(f"backup mode is invalid: {name}") from exc
        if mode & ~0o777:
            raise RuntimeError(f"backup mode is unsafe: {name}")
        source = resolved / name
        if not source.is_file() or source.is_symlink() or sha256(source) != metadata["sha256"]:
            raise RuntimeError(f"backup file validation failed: {name}")
    previous = manifest.get("previousManifest")
    previous_file = resolved / "runtime-manifest.json"
    if previous is not None:
        if not isinstance(previous, dict) or not isinstance(previous.get("sha256"), str):
            raise RuntimeError("previous manifest metadata is invalid")
        if not previous_file.is_file() or sha256(previous_file) != previous["sha256"]:
            raise RuntimeError("previous runtime manifest validation failed")
    return manifest


def snapshot_current(runtime_root: Path, manifest_path: Path, scratch: Path) -> dict[str, Any]:
    files: dict[str, dict[str, object]] = {}
    absent: list[str] = []
    for name in sorted(TARGETS):
        source = runtime_root / name
        if source.is_file() and not source.is_symlink():
            shutil.copy2(source, scratch / name)
            files[name] = {"mode": stat.S_IMODE(source.stat().st_mode)}
        else:
            absent.append(name)
    has_manifest = manifest_path.is_file()
    if has_manifest:
        shutil.copy2(manifest_path, scratch / "runtime-manifest.json")
    return {"files": files, "absent": absent, "hasManifest": has_manifest}


def apply_snapshot(runtime_root: Path, manifest_path: Path, source_dir: Path, manifest: dict[str, Any]) -> None:
    files = manifest["files"]
    absent = set(manifest["absentTargets"])
    for name in sorted(TARGETS):
        destination = runtime_root / name
        if name in absent:
            if destination.exists() or destination.is_symlink():
                destination.unlink()
        else:
            metadata = files[name]
            atomic_copy(source_dir / name, destination, int(str(metadata["mode"]), 8))
    previous = manifest.get("previousManifest")
    if previous is None:
        if manifest_path.exists() or manifest_path.is_symlink():
            manifest_path.unlink()
    else:
        atomic_copy(source_dir / "runtime-manifest.json", manifest_path, 0o600)


def rollback_current(runtime_root: Path, manifest_path: Path, scratch: Path, snapshot: dict[str, Any]) -> None:
    absent = set(snapshot["absent"])
    files = snapshot["files"]
    for name in sorted(TARGETS):
        destination = runtime_root / name
        if name in absent:
            if destination.exists() or destination.is_symlink():
                destination.unlink()
        else:
            atomic_copy(scratch / name, destination, int(files[name]["mode"]))
    if snapshot["hasManifest"]:
        atomic_copy(scratch / "runtime-manifest.json", manifest_path, 0o600)
    elif manifest_path.exists() or manifest_path.is_symlink():
        manifest_path.unlink()


parser = argparse.ArgumentParser(prog="restore-runtime.sh")
selection = parser.add_mutually_exclusive_group(required=True)
selection.add_argument("--latest", action="store_true")
selection.add_argument("--backup-dir")
parser.add_argument("--dry-run", action="store_true")
args = parser.parse_args(sys.argv[3:])

runtime_root = safe_runtime_root(sys.argv[1])
backups_root = runtime_root / "backups"
if args.latest:
    candidates = sorted(
        (path for path in backups_root.iterdir() if path.is_dir() and (path / "backup-manifest.json").is_file()),
        reverse=True,
    ) if backups_root.is_dir() else []
    if not candidates:
        raise SystemExit(f"no complete runtime backup found under: {backups_root}")
    backup_dir = candidates[0]
else:
    backup_dir = Path(args.backup_dir)

if (
    (runtime_root / "desktop_router_bridge.py").is_file()
    or (runtime_root / "router-state/program-install-transaction.json").is_file()
    or read_json(backup_dir / "backup-manifest.json").get("schemaVersion") == 2
):
    sys.path[:0] = [str(runtime_root), sys.argv[2]]
    import desktop_router_bridge

    desktop_router_bridge.restore_bridge(runtime_root, args)
    raise SystemExit(0)

manifest = validate_backup(runtime_root, backup_dir)
print(f"runtime_root={runtime_root}")
print(f"backup_dir={backup_dir.resolve()}")
print("restore_targets=" + str(len(TARGETS)))
if args.dry_run:
    print("restore_result=dry-run")
    raise SystemExit(0)

state_dir = runtime_root / "router-state"
login_snapshot = state_dir / "wsl-login-entry.json"
if login_snapshot.is_file() and read_json(login_snapshot).get("phase") != "disabled":
    raise SystemExit("Disable the WSL login entry before restoring the runtime programs.")
state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
state_dir.chmod(0o700)
manifest_path = state_dir / "runtime-manifest.json"
lock_path = state_dir / "install.lock"
scratch = Path(tempfile.mkdtemp(prefix=".restore-rollback-", dir=runtime_root))
try:
    with lock_path.open("a+b") as lock:
        lock_path.chmod(0o600)
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        current = snapshot_current(runtime_root, manifest_path, scratch)
        try:
            apply_snapshot(runtime_root, manifest_path, backup_dir.resolve(), manifest)
        except Exception:
            rollback_current(runtime_root, manifest_path, scratch, current)
            raise
        finally:
            fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
finally:
    shutil.rmtree(scratch, ignore_errors=True)

print("restore_result=restored")
PY
