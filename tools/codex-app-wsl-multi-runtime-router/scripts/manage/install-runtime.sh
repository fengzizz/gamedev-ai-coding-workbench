#!/usr/bin/env sh
set -eu

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
package_root="$(CDPATH= cd -- "$script_dir/../.." && pwd)"
exec python3 -B - "$package_root" "$@" <<'PY'
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


TARGETS = (
    ("scripts/runtime/ensure-profile.sh", "ensure-profile.sh", 0o700),
    ("scripts/runtime/codex-desktop-wrapper.sh", "codex-desktop-wrapper.sh", 0o700),
    ("scripts/runtime/codex-desktop-router.py", "codex-desktop-router.py", 0o700),
    ("scripts/manage/enable-desktop-router.sh", "enable-desktop-router.sh", 0o700),
    ("scripts/manage/disable-desktop-router.sh", "disable-desktop-router.sh", 0o700),
    ("scripts/manage/desktop-router-status.sh", "desktop-router-status.sh", 0o700),
    ("scripts/manage/project-policy.sh", "project-policy.sh", 0o700),
    ("scripts/manage/migrate-shared-config.sh", "migrate-shared-config.sh", 0o700),
    ("scripts/manage/restore-runtime.sh", "restore-runtime.sh", 0o700),
    ("templates/runtime-readme.txt", "readme.txt", 0o600),
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def write_json_atomic(path: Path, value: dict[str, Any], mode: int = 0o600) -> None:
    descriptor, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            json.dump(value, output, ensure_ascii=False, indent=2, sort_keys=True)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temp_name, mode)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def safe_runtime_root(value: str) -> Path:
    path = Path(value).expanduser().resolve(strict=False)
    if not path.is_absolute() or path in {Path("/"), Path.home().resolve()}:
        raise SystemExit(f"refusing unsafe runtime root: {path}")
    return path


def validate_stage(stage: Path) -> None:
    for _, target, _ in TARGETS:
        path = stage / target
        if target == "codex-desktop-wsl-login.sh":
            subprocess.run(["bash", "-n", str(path)], check=True)
        elif target.endswith(".sh") or target == "codex-desktop-wsl-bridge":
            subprocess.run(["sh", "-n", str(path)], check=True)
        elif target.endswith(".py"):
            compile(path.read_text(encoding="utf-8"), str(path), "exec")


def release_id(stage: Path) -> str:
    payload = bytearray()
    for _, target, mode in sorted(TARGETS, key=lambda item: item[1].encode("utf-8")):
        payload.extend(target.encode("utf-8"))
        payload.extend(b"\0")
        payload.extend(sha256(stage / target).encode("ascii"))
        payload.extend(b"\0")
        payload.extend(f"{mode:04o}".encode("ascii"))
        payload.extend(b"\n")
    return hashlib.sha256(payload).hexdigest()


def install_file(source: Path, target: Path, mode: int) -> None:
    descriptor, temp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".new", dir=target.parent)
    os.close(descriptor)
    temp = Path(temp_name)
    try:
        shutil.copyfile(source, temp)
        temp.chmod(mode)
        os.replace(temp, target)
    finally:
        if temp.exists():
            temp.unlink()


def snapshot_before_switch(runtime_root: Path, manifest_path: Path, backup_dir: Path) -> dict[str, Any]:
    backup_dir.mkdir(parents=True, mode=0o700)
    backup_dir.chmod(0o700)
    files: dict[str, Any] = {}
    absent: list[str] = []
    for _, target, _ in TARGETS:
        current = runtime_root / target
        if current.is_file():
            shutil.copy2(current, backup_dir / target)
            (backup_dir / target).chmod(stat.S_IMODE(current.stat().st_mode))
            files[target] = {"sha256": sha256(current), "mode": f"{stat.S_IMODE(current.stat().st_mode):04o}"}
        else:
            absent.append(target)
    previous_manifest = None
    if manifest_path.is_file():
        shutil.copy2(manifest_path, backup_dir / "runtime-manifest.json")
        (backup_dir / "runtime-manifest.json").chmod(0o600)
        previous_manifest = {"sha256": sha256(manifest_path)}
    value = {
        "schemaVersion": 1,
        "runtimeRoot": str(runtime_root),
        "createdAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "files": files,
        "absentTargets": absent,
        "previousManifest": previous_manifest,
    }
    write_json_atomic(backup_dir / "backup-manifest.json", value)
    return value


def restore_snapshot(runtime_root: Path, manifest_path: Path, backup_dir: Path, snapshot: dict[str, Any]) -> None:
    absent = set(snapshot.get("absentTargets", []))
    files = snapshot.get("files", {})
    for _, target, _ in TARGETS:
        destination = runtime_root / target
        if target in absent:
            if destination.exists() or destination.is_symlink():
                destination.unlink()
            continue
        metadata = files.get(target)
        source = backup_dir / target
        if not isinstance(metadata, dict) or not source.is_file() or sha256(source) != metadata.get("sha256"):
            raise RuntimeError(f"backup file validation failed during rollback: {target}")
        install_file(source, destination, int(str(metadata["mode"]), 8))
    previous = snapshot.get("previousManifest")
    backup_manifest = backup_dir / "runtime-manifest.json"
    if isinstance(previous, dict):
        if not backup_manifest.is_file() or sha256(backup_manifest) != previous.get("sha256"):
            raise RuntimeError("previous runtime manifest validation failed during rollback")
        install_file(backup_manifest, manifest_path, 0o600)
    elif manifest_path.exists():
        manifest_path.unlink()


def harden_runtime(runtime_root: Path) -> None:
    runtime_root.chmod(0o700)
    scope = (runtime_root / "backups").rglob("*") if args.wsl_login else runtime_root.rglob("*")
    for path in scope:
        if path.is_symlink():
            continue
        if path.is_dir():
            path.chmod(0o700)
        elif path.is_file() and (
            "router-state" in path.parts
            or "backups" in path.parts
            or any(part.startswith("desktop-") or part == "desktop" for part in path.parts)
        ):
            path.chmod(0o600)
    for _, target, mode in TARGETS:
        path = runtime_root / target
        if path.exists():
            path.chmod(mode)


def installed_release_is_unchanged(runtime_root: Path, manifest_path: Path, current_release: str, files: dict[str, Any]) -> bool:
    unchanged = all(
        (runtime_root / target).is_file()
        and not (runtime_root / target).is_symlink()
        and sha256(runtime_root / target) == metadata["sha256"]
        and stat.S_IMODE((runtime_root / target).stat().st_mode) == int(metadata["mode"], 8)
        for target, metadata in files.items()
    )
    if not unchanged or not manifest_path.is_file():
        return False
    try:
        existing_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return False
    return existing_manifest.get("releaseId") == current_release


parser = argparse.ArgumentParser(prog="install-runtime.sh")
parser.add_argument("--runtime-root", default=os.environ.get("CODEX_RUNTIME_ROOT", str(Path.home() / ".codex-runtime")))
parser.add_argument("--dry-run", action="store_true")
parser.add_argument("--enable", action="store_true")
entry_mode = parser.add_mutually_exclusive_group()
entry_mode.add_argument("--windows-bridge", type=Path)
entry_mode.add_argument("--wsl-login", action="store_true")
args = parser.parse_args(sys.argv[2:])

package_root = Path(sys.argv[1]).resolve()
runtime_root = safe_runtime_root(args.runtime_root)
state_dir = runtime_root / "router-state"
manifest_path = state_dir / "runtime-manifest.json"
installed_manifest = json.loads(manifest_path.read_text()) if manifest_path.is_file() else {}
bridge = None
if args.windows_bridge is not None:
    if not args.windows_bridge.is_absolute():
        raise SystemExit("--windows-bridge must be a WSL absolute path")
    sys.path.insert(0, str(package_root / "scripts/manage"))
    import desktop_router_bridge as bridge
    TARGETS += tuple(
        (f"scripts/{'runtime' if name == bridge.COMMAND else 'manage'}/{name}", name, mode)
        for name, mode in bridge.BRIDGE_TARGETS.items()
    )
elif installed_manifest.get("schemaVersion") == 2 or (
    state_dir / "program-install-transaction.json"
).exists():
    raise SystemExit("A bridge runtime requires --windows-bridge. Use restore-runtime.sh for an explicit rollback.")
if installed_manifest.get("entryMode") == "wsl-login" and not args.wsl_login:
    raise SystemExit("A WSL login runtime requires --wsl-login. Use restore-runtime.sh for an explicit rollback.")
if args.wsl_login:
    sys.path.insert(0, str(package_root / "scripts/manage"))
    import desktop_router_login as login
    TARGETS += tuple(
        (f"scripts/{'runtime' if name == login.HOOK else 'manage'}/{name}", name, mode)
        for name, mode in login.TARGETS.items()
    )
if args.dry_run or bridge is not None:
    stage = Path(tempfile.mkdtemp(prefix="codex-router-install-stage-"))
else:
    runtime_root.mkdir(parents=True, exist_ok=True, mode=0o700)
    runtime_root.chmod(0o700)
    state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    state_dir.chmod(0o700)
    if args.wsl_login:
        (runtime_root / "backups").mkdir(exist_ok=True, mode=0o700)
    stage = Path(tempfile.mkdtemp(prefix=".install-stage-", dir=runtime_root))
backup_dir: Path | None = None
snapshot: dict[str, Any] | None = None
manifest_path = state_dir / "runtime-manifest.json"
try:
    for source_name, target, mode in TARGETS:
        source = package_root / source_name
        if not source.is_file():
            raise RuntimeError(f"package file missing: {source}")
        shutil.copy2(source, stage / target)
        (stage / target).chmod(mode)
    validate_stage(stage)
    files = {
        target: {"sha256": sha256(stage / target), "mode": f"{mode:04o}"}
        for _, target, mode in TARGETS
    }
    if bridge is not None:
        bridge.install_bridge(runtime_root, stage, package_root, args.windows_bridge, files, dry_run=args.dry_run)
        if args.enable and not args.dry_run:
            env = {**os.environ, "CODEX_RUNTIME_ROOT": str(runtime_root)}
            subprocess.run([str(runtime_root / "enable-desktop-router.sh")], env=env, check=True)
        raise SystemExit(0)
    current_release = release_id(stage)
    print(f"release_id={current_release}")
    print(f"runtime_root={runtime_root}")
    if args.dry_run:
        for _, target, _ in TARGETS:
            status = "unchanged" if (runtime_root / target).is_file() and sha256(runtime_root / target) == files[target]["sha256"] else "replace"
            print(f"dry_run_target={target} status={status}")
        print("backup_dir=none")
        print("manifest=" + str(manifest_path))
        print("install_result=dry-run")
        raise SystemExit(0)

    install_lock = state_dir / "install.lock"
    with install_lock.open("a+b") as lock:
        install_lock.chmod(0o600)
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        unchanged = installed_release_is_unchanged(runtime_root, manifest_path, current_release, files)
        if unchanged:
            harden_runtime(runtime_root)
            print("backup_dir=none")
            print("manifest=" + str(manifest_path))
            print("install_result=unchanged")
        else:
            stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
            backup_dir = runtime_root / "backups" / f"{stamp}-{current_release[:12]}"
            snapshot = snapshot_before_switch(runtime_root, manifest_path, backup_dir)
            fail_after = int(os.environ.get("CODEX_ROUTER_INSTALL_FAIL_AFTER", "0"))
            switched = 0
            try:
                for _, target, mode in TARGETS:
                    install_file(stage / target, runtime_root / target, mode)
                    switched += 1
                    if fail_after and switched >= fail_after:
                        raise RuntimeError(f"injected install failure after {switched} targets")
                manifest = {
                    "schemaVersion": 1,
                    "releaseId": current_release,
                    "installedAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
                    "runtimeRoot": str(runtime_root),
                    "backupDir": str(backup_dir),
                    "files": files,
                }
                if args.wsl_login:
                    manifest["entryMode"] = "wsl-login"
                write_json_atomic(manifest_path, manifest)
                harden_runtime(runtime_root)
            except Exception:
                restore_snapshot(runtime_root, manifest_path, backup_dir, snapshot)
                raise
            print("backup_dir=" + str(backup_dir))
            print("manifest=" + str(manifest_path))
            print("install_result=installed")
        fcntl.flock(lock.fileno(), fcntl.LOCK_UN)

    if args.enable:
        env = dict(os.environ)
        env["CODEX_RUNTIME_ROOT"] = str(runtime_root)
        subprocess.run([str(runtime_root / "enable-desktop-router.sh")], env=env, check=True)
finally:
    shutil.rmtree(stage, ignore_errors=True)
PY
