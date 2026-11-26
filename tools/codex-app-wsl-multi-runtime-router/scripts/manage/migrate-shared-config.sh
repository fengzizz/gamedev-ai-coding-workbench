#!/usr/bin/env sh
set -eu

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
exec python3 - "$runtime_root" "$@" <<'PY'
from __future__ import annotations

import argparse
import copy
import fcntl
import json
import os
import shutil
import sys
import tempfile
import tomllib
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


def safe_runtime_root(value: str) -> Path:
    path = Path(value).expanduser().resolve(strict=False)
    if not path.is_absolute() or path in {Path("/"), Path.home().resolve()}:
        raise SystemExit(f"refusing unsafe runtime root: {path}")
    return path


def atomic_write(path: Path, text: str, mode: int = 0o600) -> None:
    descriptor, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="\n") as output:
            output.write(text)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temp_name, mode)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def read_toml(path: Path) -> tuple[str, dict[str, Any]]:
    text = path.read_text(encoding="utf-8-sig")
    try:
        value = tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        raise RuntimeError(f"invalid TOML in {path}: {exc}") from exc
    return text, value


def strip_top_level_sqlite_home(text: str) -> str:
    output: list[str] = []
    in_top_level = True
    for line in text.splitlines(keepends=True):
        stripped = line.lstrip()
        if stripped.startswith("["):
            in_top_level = False
        if in_top_level and stripped.startswith("sqlite_home"):
            before_equals, separator, _ = stripped.partition("=")
            if separator and before_equals.strip() == "sqlite_home":
                continue
        output.append(line)
    result = "".join(output).lstrip("\n")
    if result and not result.endswith("\n"):
        result += "\n"
    return result


def without_isolated_values(value: dict[str, Any]) -> dict[str, Any]:
    normalized = copy.deepcopy(value)
    normalized.pop("sqlite_home", None)
    normalized.pop("projects", None)
    desktop = normalized.get("desktop")
    if isinstance(desktop, dict):
        desktop.pop("runCodexInWindowsSubsystemForLinux", None)
        if not desktop:
            normalized.pop("desktop", None)
    return normalized


def find_unpreserved_settings(base: dict[str, Any], candidate: dict[str, Any], prefix: str = "") -> list[str]:
    missing: list[str] = []
    for key, value in candidate.items():
        path = f"{prefix}.{key}" if prefix else key
        if key not in base:
            missing.append(path)
        elif isinstance(value, dict) and isinstance(base[key], dict):
            missing.extend(find_unpreserved_settings(base[key], value, path))
        elif base[key] != value:
            missing.append(path)
    return missing


def toml_quote(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def scalar_toml(value: Any) -> str:
    if isinstance(value, str):
        return toml_quote(value)
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        return repr(value)
    if isinstance(value, list) and all(isinstance(item, (str, bool, int, float)) for item in value):
        return "[" + ", ".join(scalar_toml(item) for item in value) + "]"
    raise RuntimeError(f"unsupported project config value during migration: {value!r}")


def append_project(text: str, root: str, entry: dict[str, Any]) -> str:
    if any(isinstance(value, dict) for value in entry.values()):
        raise RuntimeError(f"nested project config is not supported during migration: {root}")
    result = text.rstrip() + "\n\n" if text.strip() else ""
    result += f"[projects.{toml_quote(root)}]\n"
    for key, value in entry.items():
        result += f"{key} = {scalar_toml(value)}\n"
    return result


def profile_config_paths(runtime_root: Path) -> list[Path]:
    return [
        profile_dir / "home" / "config.toml"
        for profile_dir in sorted(runtime_root.iterdir())
        if profile_dir.is_dir() and (profile_dir.name == "desktop" or profile_dir.name.startswith("desktop-"))
    ]


def snapshot_path(path: Path, backup_dir: Path, runtime_root: Path, index: int) -> dict[str, Any]:
    relative = path.relative_to(runtime_root).as_posix()
    if path.is_symlink():
        return {"path": relative, "kind": "symlink", "target": os.readlink(path)}
    if path.is_file():
        backup_name = f"file-{index:04d}.toml"
        shutil.copy2(path, backup_dir / backup_name)
        (backup_dir / backup_name).chmod(0o600)
        return {"path": relative, "kind": "file", "backup": backup_name}
    if path.exists():
        raise RuntimeError(f"config path is not a file or symlink: {path}")
    return {"path": relative, "kind": "missing"}


def restore_entries(runtime_root: Path, backup_dir: Path, entries: list[dict[str, Any]]) -> None:
    for entry in entries:
        path = runtime_root / entry["path"]
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        if path.exists() or path.is_symlink():
            path.unlink()
        kind = entry["kind"]
        if kind == "file":
            atomic_write(path, (backup_dir / entry["backup"]).read_text(encoding="utf-8"))
        elif kind == "symlink":
            path.symlink_to(entry["target"])
        elif kind != "missing":
            raise RuntimeError(f"unsupported backup entry kind: {kind}")


def check_invariant(runtime_root: Path) -> list[str]:
    errors: list[str] = []
    shared_config = runtime_root / "shared" / "config.toml"
    if not shared_config.is_file() or shared_config.is_symlink():
        errors.append(f"shared config is missing or not a regular file: {shared_config}")
        return errors
    try:
        _, parsed = read_toml(shared_config)
        if "sqlite_home" in parsed:
            errors.append("shared config contains top-level sqlite_home")
    except RuntimeError as exc:
        errors.append(str(exc))
    expected = shared_config.resolve()
    for config in profile_config_paths(runtime_root):
        if not config.is_symlink():
            errors.append(f"profile config is not a symlink: {config}")
        elif config.resolve(strict=False) != expected:
            errors.append(f"profile config points outside shared config: {config}")
    return errors


def build_shared_config(runtime_root: Path, source_profile: str) -> tuple[str, list[Path]]:
    shared_config = runtime_root / "shared" / "config.toml"
    configs = profile_config_paths(runtime_root)
    source_config = runtime_root / source_profile / "home" / "config.toml"
    regular_configs = [path for path in configs if path.is_file() and not path.is_symlink()]
    if source_config in regular_configs:
        base_path = source_config
    elif shared_config.is_file() and not shared_config.is_symlink():
        base_path = shared_config
    elif regular_configs:
        base_path = regular_configs[0]
    else:
        return "[desktop]\nrunCodexInWindowsSubsystemForLinux = true\n", configs

    base_text, base_value = read_toml(base_path)
    canonical = strip_top_level_sqlite_home(base_text)
    canonical_value = tomllib.loads(canonical) if canonical.strip() else {}
    base_normalized = without_isolated_values(base_value)
    merged_projects = copy.deepcopy(canonical_value.get("projects", {}))
    if not isinstance(merged_projects, dict):
        raise RuntimeError(f"projects must be a table: {base_path}")

    for config in regular_configs:
        _, value = read_toml(config)
        if config != base_path:
            conflicts = find_unpreserved_settings(base_normalized, without_isolated_values(value))
            if conflicts:
                raise RuntimeError(
                    f"profile has settings not preserved by source {base_path}: {config}: " + ", ".join(conflicts)
                )
        projects = value.get("projects", {})
        if not isinstance(projects, dict):
            raise RuntimeError(f"projects must be a table: {config}")
        for root, entry in projects.items():
            if not isinstance(entry, dict):
                raise RuntimeError(f"project entry must be a table: {config}: {root}")
            if root in merged_projects and merged_projects[root] != entry:
                raise RuntimeError(f"conflicting project config for {root}: {config}")
            if root not in merged_projects:
                canonical = append_project(canonical, root, entry)
                merged_projects[root] = copy.deepcopy(entry)

    if "sqlite_home" in tomllib.loads(canonical):
        raise RuntimeError("failed to remove top-level sqlite_home from shared config")
    return canonical, configs


parser = argparse.ArgumentParser(prog="migrate-shared-config.sh")
mode = parser.add_mutually_exclusive_group(required=True)
mode.add_argument("--check", action="store_true")
mode.add_argument("--apply", action="store_true")
mode.add_argument("--rollback", metavar="BACKUP_DIR")
parser.add_argument("--source-profile", default="desktop-control")
args = parser.parse_args(sys.argv[2:])

runtime_root = safe_runtime_root(sys.argv[1])
shared_dir = runtime_root / "shared"
state_dir = runtime_root / "router-state"
shared_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
shared_dir.chmod(0o700)
state_dir.chmod(0o700)

if args.check:
    failures = check_invariant(runtime_root)
    print(f"runtime_root={runtime_root}")
    print(f"shared_config_status={'ok' if not failures else 'error'}")
    for failure in failures:
        print(f"error={failure}")
    raise SystemExit(1 if failures else 0)

lock_path = state_dir / "shared-config.lock"
with lock_path.open("a+b") as lock:
    lock_path.chmod(0o600)
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
    if args.rollback:
        backups_root = (runtime_root / "backups").resolve(strict=False)
        backup_dir = Path(args.rollback).expanduser().resolve(strict=True)
        try:
            backup_dir.relative_to(backups_root)
        except ValueError as exc:
            raise SystemExit(f"backup directory is outside runtime backups: {backup_dir}") from exc
        manifest = json.loads((backup_dir / "shared-config-manifest.json").read_text(encoding="utf-8"))
        if manifest.get("schemaVersion") != 1 or manifest.get("runtimeRoot") != str(runtime_root):
            raise SystemExit(f"invalid shared-config backup: {backup_dir}")
        restore_entries(runtime_root, backup_dir, manifest["entries"])
        print(f"runtime_root={runtime_root}")
        print(f"backup_dir={backup_dir}")
        print("migration_result=rolled-back")
    else:
        failures = check_invariant(runtime_root)
        if not failures:
            print(f"runtime_root={runtime_root}")
            print("backup_dir=none")
            print("migration_result=unchanged")
            raise SystemExit(0)
        canonical, configs = build_shared_config(runtime_root, args.source_profile)
        shared_config = shared_dir / "config.toml"
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
        backup_dir = runtime_root / "backups" / f"shared-config-{stamp}"
        backup_dir.mkdir(parents=True, mode=0o700)
        paths = list(dict.fromkeys([shared_config, *configs]))
        entries = [snapshot_path(path, backup_dir, runtime_root, index) for index, path in enumerate(paths)]
        manifest = {
            "schemaVersion": 1,
            "runtimeRoot": str(runtime_root),
            "createdAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
            "sourceProfile": args.source_profile,
            "entries": entries,
        }
        atomic_write(backup_dir / "shared-config-manifest.json", json.dumps(manifest, indent=2) + "\n")
        try:
            atomic_write(shared_config, canonical)
            for config in configs:
                config.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                if config.exists() or config.is_symlink():
                    config.unlink()
                config.symlink_to(Path("../../shared/config.toml"))
            failures = check_invariant(runtime_root)
            if failures:
                raise RuntimeError("; ".join(failures))
        except Exception:
            restore_entries(runtime_root, backup_dir, entries)
            raise
        print(f"runtime_root={runtime_root}")
        print(f"backup_dir={backup_dir}")
        print(f"profile_count={len(configs)}")
        print("migration_result=migrated")
    fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
PY
