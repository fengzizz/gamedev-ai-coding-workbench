#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import stat
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


PACKAGE_NAME = "wsl-git-scan-guard"
BEGIN_MARKER = b"# >>> wsl-git-scan-guard >>>"
END_MARKER = b"# <<< wsl-git-scan-guard <<<"
REQUIRED_FILES: tuple[tuple[str, str, int], ...] = (
    ("Plan_WSL_Local_Bin_Git_Scan_Guard.md", "package-only", 0o644),
    ("scripts/runtime/git-entry.sh", "/usr/local/bin/git", 0o755),
    ("scripts/runtime/user-git-entry.sh", "$HOME/.git-hook/bin/git", 0o755),
    ("scripts/runtime/activate-user-hook.sh", "$HOME/.git-hook/activate.sh", 0o755),
    ("scripts/runtime/git-scan-guard.sh", "/usr/local/libexec/wsl-git-scan-guard/git-scan-guard.sh", 0o755),
    ("scripts/runtime/git-diff-policy.sh", "/usr/local/libexec/wsl-git-scan-guard/git-diff-policy.sh", 0o644),
    ("scripts/manage/common.sh", "package-only", 0o755),
    ("scripts/manage/manifest-helper.py", "package-only", 0o755),
    ("scripts/manage/install-guard.sh", "package-only", 0o755),
    ("scripts/manage/enable-guard.sh", "package-only", 0o755),
    ("scripts/manage/disable-guard.sh", "package-only", 0o755),
    ("scripts/manage/guard-status.sh", "package-only", 0o755),
    ("scripts/manage/accept-runtime.sh", "package-only", 0o755),
    ("scripts/manage/uninstall-guard.sh", "package-only", 0o755),
    ("templates/guard.conf.example", "/etc/wsl-git-scan-guard/guard.conf", 0o644),
    ("templates/profile-block.txt", "profile-managed-block", 0o644),
    ("templates/runtime-readme.txt", "/usr/local/libexec/wsl-git-scan-guard/runtime-readme.txt", 0o644),
    ("tests/test-runtime.sh", "package-only", 0o755),
    ("tests/test-diff-policy.sh", "package-only", 0o755),
    ("tests/test-profile-lifecycle.sh", "package-only", 0o755),
    ("tests/validate-package.sh", "package-only", 0o755),
)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def atomic_write_bytes(path: Path, data: bytes, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temp_name, mode)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def atomic_write_json(path: Path, value: Any, mode: int) -> None:
    data = (json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
    atomic_write_bytes(path, data, mode)


def release_id(package_root: Path) -> str:
    payload = bytearray()
    for relative, target, mode in sorted(REQUIRED_FILES, key=lambda item: item[0].encode("utf-8")):
        source = package_root / relative
        if not source.is_file() or source.is_symlink():
            raise ValueError(f"required package file is missing or invalid: {relative}")
        payload.extend(relative.encode("utf-8"))
        payload.extend(b"\0")
        payload.extend(sha256_file(source).encode("ascii"))
        payload.extend(b"\0")
        payload.extend(target.encode("utf-8"))
        payload.extend(b"\0")
        payload.extend(f"{mode:04o}".encode("ascii"))
        payload.extend(b"\n")
    return "sha256:" + hashlib.sha256(payload).hexdigest()


def installation_id(records: list[dict[str, Any]]) -> str:
    payload = bytearray()
    normalized: list[tuple[str, str, str, str, int, int]] = []
    for record in records:
        normalized.append(
            (
                str(record["scope"]),
                str(record["target"]),
                str(record["sha256"]),
                str(record["mode"]),
                int(record["uid"]),
                int(record["gid"]),
            )
        )
    for scope, target, digest, mode, uid, gid in sorted(normalized, key=lambda item: (item[0], item[1])):
        payload.extend(scope.encode("utf-8"))
        payload.extend(b"\0")
        payload.extend(target.encode("utf-8"))
        payload.extend(b"\0")
        payload.extend(digest.encode("ascii"))
        payload.extend(b"\0")
        payload.extend(mode.encode("ascii"))
        payload.extend(b"\0")
        payload.extend(str(uid).encode("ascii"))
        payload.extend(b"\0")
        payload.extend(str(gid).encode("ascii"))
        payload.extend(b"\n")
    return "sha256:" + hashlib.sha256(payload).hexdigest()


def detect_eol(data: bytes) -> bytes:
    first_lf = data.find(b"\n")
    return b"\r\n" if first_lf > 0 and data[first_lf - 1 : first_lf] == b"\r" else b"\n"


def split_profile_lines(data: bytes) -> list[bytes]:
    return data.splitlines(keepends=True)


def marker_ranges(lines: list[bytes]) -> list[tuple[int, int]]:
    ranges: list[tuple[int, int]] = []
    open_index: int | None = None
    for index, line in enumerate(lines):
        stripped = line.rstrip(b"\r\n")
        if stripped == BEGIN_MARKER:
            if open_index is not None:
                raise ValueError("nested managed profile marker")
            open_index = index
        elif stripped == END_MARKER:
            if open_index is None:
                raise ValueError("orphan managed profile end marker")
            ranges.append((open_index, index))
            open_index = None
    if open_index is not None:
        raise ValueError("unterminated managed profile marker")
    return ranges


def remove_ranges(lines: list[bytes], ranges: list[tuple[int, int]]) -> list[bytes]:
    remove: set[int] = set()
    for begin, end in ranges:
        remove.update(range(begin, end + 1))
    return [line for index, line in enumerate(lines) if index not in remove]


def profile_payload(profile: Path, block_path: Path) -> tuple[bytes, bytes, int, bytes, dict[str, Any]]:
    if profile.is_symlink():
        raise ValueError("managed profile must not be a symlink")
    original = profile.read_bytes() if profile.exists() else b""
    original_mode = stat.S_IMODE(profile.stat().st_mode) if profile.exists() else 0o600
    eol = detect_eol(original)
    lines = split_profile_lines(original)
    ranges = marker_ranges(lines)
    clean_lines = remove_ranges(lines, ranges)
    insertion = len(clean_lines)
    for index, line in enumerate(clean_lines):
        if re.match(br"^[ \t]*(return|exec)(?:[ \t\r\n]|$)", line):
            insertion = index
            break
    block = block_path.read_bytes().replace(b"\r\n", b"\n").replace(b"\n", eol)
    if not block.endswith(eol):
        block += eol
    prefix = b"".join(clean_lines[:insertion])
    suffix = b"".join(clean_lines[insertion:])
    if prefix and not prefix.endswith((b"\n", b"\r")):
        prefix += eol
    installed = prefix + block + suffix
    metadata = {
        "result": "unchanged" if installed == original else "installed",
        "originalSha256": sha256_bytes(original),
        "installedSha256": sha256_bytes(installed),
        "blockSha256": sha256_bytes(block),
        "eol": "crlf" if eol == b"\r\n" else "lf",
        "mode": f"{original_mode:04o}",
        "blockCount": len(marker_ranges(split_profile_lines(installed))),
    }
    return original, installed, original_mode, block, metadata


def plan_profile(profile: Path, block_path: Path, backup_path: Path) -> dict[str, Any]:
    _, _, _, _, metadata = profile_payload(profile, block_path)
    metadata["backup"] = "" if metadata["result"] == "unchanged" else str(backup_path)
    return metadata


def install_profile(profile: Path, block_path: Path, backup_path: Path) -> dict[str, Any]:
    original, installed, original_mode, _, metadata = profile_payload(profile, block_path)
    if installed != original:
        backup_path.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(backup_path.parent, 0o700)
        atomic_write_bytes(backup_path, original, 0o600)
        atomic_write_bytes(profile, installed, original_mode)
        metadata["backup"] = str(backup_path)
    else:
        metadata["backup"] = ""
    return metadata


def restore_profile(profile: Path, backup: Path, expected_profile_sha: str, expected_backup_sha: str) -> None:
    if profile.is_symlink() or backup.is_symlink():
        raise ValueError("profile or backup is a symlink")
    if sha256_file(profile) != expected_profile_sha:
        raise ValueError("managed profile changed after installation")
    if sha256_file(backup) != expected_backup_sha:
        raise ValueError("profile backup hash mismatch")
    atomic_write_bytes(profile, backup.read_bytes(), stat.S_IMODE(profile.stat().st_mode))


def validate_file_record(record: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    path = Path(str(record.get("target", "")))
    if not path.is_file() or path.is_symlink():
        return [f"missing:{path}"]
    metadata = path.stat()
    if sha256_file(path) != record.get("sha256"):
        errors.append(f"sha256:{path}")
    if f"{stat.S_IMODE(metadata.st_mode):04o}" != record.get("mode"):
        errors.append(f"mode:{path}")
    if metadata.st_uid != int(record.get("uid", -1)) or metadata.st_gid != int(record.get("gid", -1)):
        errors.append(f"owner:{path}")
    return errors


def validate_manifest_pair(system_path: Path, user_path: Path) -> dict[str, Any]:
    errors: list[str] = []
    try:
        system = json.loads(system_path.read_text(encoding="utf-8"))
        user = json.loads(user_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        return {"ok": False, "errors": [f"manifest-read:{error}"]}
    for name, value in (("system", system), ("user", user)):
        if value.get("schemaVersion") != 1 or value.get("packageName") != PACKAGE_NAME:
            errors.append(f"schema:{name}")
        for record in value.get("files", []):
            errors.extend(validate_file_record(record))
    for key in ("releaseId", "installationId", "installedAtUtc"):
        if system.get(key) != user.get(key):
            errors.append(f"pair:{key}")
    managed = system.get("managedUser", {})
    if managed.get("uid") != user.get("uid") or managed.get("home") != user.get("home"):
        errors.append("pair:managed-user")
    profile = Path(str(user.get("managedProfile", "")))
    if not profile.is_file() or profile.is_symlink():
        errors.append("profile:missing")
    elif sha256_file(profile) != user.get("profileInstalledSha256"):
        errors.append("profile:sha256")
    return {"ok": not errors, "errors": errors, "system": system, "user": user}


def main() -> int:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)
    release_parser = subparsers.add_parser("release-id")
    release_parser.add_argument("--package-root", required=True)
    install_id_parser = subparsers.add_parser("installation-id")
    write_parser = subparsers.add_parser("atomic-write-json")
    write_parser.add_argument("--output", required=True)
    write_parser.add_argument("--mode", default="0600")
    profile_plan_parser = subparsers.add_parser("profile-plan")
    profile_plan_parser.add_argument("--profile", required=True)
    profile_plan_parser.add_argument("--block", required=True)
    profile_plan_parser.add_argument("--backup", required=True)
    profile_parser = subparsers.add_parser("profile-install")
    profile_parser.add_argument("--profile", required=True)
    profile_parser.add_argument("--block", required=True)
    profile_parser.add_argument("--backup", required=True)
    restore_parser = subparsers.add_parser("profile-restore")
    restore_parser.add_argument("--profile", required=True)
    restore_parser.add_argument("--backup", required=True)
    restore_parser.add_argument("--expected-profile-sha", required=True)
    restore_parser.add_argument("--expected-backup-sha", required=True)
    validate_parser = subparsers.add_parser("validate-pair")
    validate_parser.add_argument("--system", required=True)
    validate_parser.add_argument("--user", required=True)
    args = parser.parse_args()
    try:
        if args.command == "release-id":
            print(release_id(Path(args.package_root).resolve()))
        elif args.command == "installation-id":
            print(installation_id(json.load(os.fdopen(os.dup(0), "r", encoding="utf-8"))))
        elif args.command == "atomic-write-json":
            atomic_write_json(Path(args.output), json.load(os.fdopen(os.dup(0), "r", encoding="utf-8")), int(args.mode, 8))
        elif args.command == "profile-plan":
            print(
                json.dumps(
                    plan_profile(Path(args.profile), Path(args.block), Path(args.backup)),
                    sort_keys=True,
                )
            )
        elif args.command == "profile-install":
            print(
                json.dumps(
                    install_profile(Path(args.profile), Path(args.block), Path(args.backup)),
                    sort_keys=True,
                )
            )
        elif args.command == "profile-restore":
            restore_profile(
                Path(args.profile),
                Path(args.backup),
                args.expected_profile_sha,
                args.expected_backup_sha,
            )
        elif args.command == "validate-pair":
            result = validate_manifest_pair(Path(args.system), Path(args.user))
            print(json.dumps(result, sort_keys=True))
            return 0 if result["ok"] else 1
    except (KeyError, OSError, ValueError, json.JSONDecodeError) as error:
        print(f"error={error}", file=os.sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
