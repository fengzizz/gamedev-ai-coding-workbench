"""Shared Windows/WSL deployment operations for the Codex Desktop router."""
from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import ntpath
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid
from datetime import datetime, timezone
from pathlib import Path


COMMAND = "codex-desktop-wsl-bridge"
WINDOWS_EXE = COMMAND + ".exe"
WINDOWS_HELPER = "desktop-router-windows.ps1"
BRIDGE_TARGETS = {
    COMMAND: 0o700,
    "desktop_router_bridge.py": 0o700,
    WINDOWS_HELPER: 0o600,
}
V1_TARGETS = {
    "ensure-profile.sh", "codex-desktop-wrapper.sh", "codex-desktop-router.py",
    "enable-desktop-router.sh", "disable-desktop-router.sh", "desktop-router-status.sh",
    "project-policy.sh", "migrate-shared-config.sh", "restore-runtime.sh", "readme.txt",
}
V2_TARGETS = V1_TARGETS | BRIDGE_TARGETS.keys()
ENTRY_FILE = "entry-snapshot-v2.json"
TRANSACTION_FILE = "program-install-transaction.json"


def sha256(path: Path) -> str:
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def file_hash(path: Path) -> str | None:
    if path.is_symlink():
        raise RuntimeError(f"Program target must not be a symbolic link: {path}")
    if not path.exists():
        return None
    if not path.is_file():
        raise RuntimeError(f"Program target is not a regular file: {path}")
    return sha256(path)


def read_json(path: Path) -> dict:
    value = json.loads(path.read_text(encoding="utf-8-sig"))
    if not isinstance(value, dict):
        raise RuntimeError(f"Expected a JSON object: {path}")
    return value


def atomic_write(path: Path, content: bytes, mode: int = 0o600) -> None:
    fd, name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temporary = Path(name)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.chmod(mode)
        os.replace(temporary, path)
        sync_directory(path.parent)
    finally:
        temporary.unlink(missing_ok=True)


def sync_directory(path: Path) -> None:
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def json_bytes(value: dict) -> bytes:
    return (json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode()


def write_json(path: Path, value: dict) -> None:
    atomic_write(path, json_bytes(value))


def wslpath(flag: str, path: str | Path) -> str:
    return subprocess.check_output(["wslpath", flag, str(path)], text=True, timeout=5).strip()


def windows(helper: Path, action: str, **arguments: object) -> dict:
    cmd = [
        "powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
        "-File", wslpath("-w", helper),
    ]
    request = json.dumps({"action": action, **arguments}).encode("ascii")
    result = subprocess.run(cmd, input=request, capture_output=True, timeout=30)
    if result.returncode:
        error = result.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"Windows bridge {action} failed: {error[:600]}")
    output = json.loads(result.stdout.decode("utf-8-sig"))
    if not isinstance(output, dict):
        raise RuntimeError(f"Invalid Windows response for {action}")
    return output


@contextlib.contextmanager
def deployment_lock(runtime: Path):
    common = Path.home() / ".local/state/codex-desktop-wsl-router"
    state = runtime / "router-state"
    common.mkdir(parents=True, exist_ok=True, mode=0o700)
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (common / "deploy.lock").open("a+b") as shared, (state / "install.lock").open("a+b") as local:
        for handle in (shared, local):
            os.fchmod(handle.fileno(), 0o600)
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        yield


def entry_manifest(runtime: Path, info: dict) -> dict:
    distro = os.environ.get("WSL_DISTRO_NAME")
    if not distro:
        raise RuntimeError("Cannot determine the WSL distribution for the Desktop router.")
    return {
        "command": COMMAND,
        "windowsPathEntry": ntpath.dirname(info["exe"]),
        "wslLinkPath": str(Path.home() / ".local/bin" / COMMAND),
        "wslTargetPath": str(runtime / COMMAND),
        "wslDistribution": distro,
    }


def check_desktop_stopped(info: dict) -> None:
    if info.get("desktopRunning"):
        raise RuntimeError("Exit the packaged ChatGPT Desktop application before changing its router.")


def check_windows_payload(source: Path, package: Path) -> dict:
    record = read_json(source.with_name("windows-bridge-build.json"))
    payload = source.read_bytes()
    pe_offset = int.from_bytes(payload[0x3C:0x40], "little")
    if (
        source.name != WINDOWS_EXE
        or source.is_symlink()
        or record.get("schemaVersion") != 1
        or record.get("fileName") != WINDOWS_EXE
        or record.get("architecture") != "x64"
        or not isinstance(record.get("compilerVersion"), str)
        or record.get("sourceSha256") != sha256(package / "scripts/windows/CodexDesktopWslBridge.cs")
        or payload[:2] != b"MZ"
        or payload[pe_offset:pe_offset + 6] != b"PE\0\0\x64\x86"
        or hashlib.sha256(payload).hexdigest() != record.get("sha256")
    ):
        raise RuntimeError("Windows bridge does not match the x64 build record or package source.")
    return record


def source_state(path: Path) -> dict | None:
    digest = file_hash(path)
    if digest is None:
        return None
    return {"sha256": digest, "mode": f"{stat.S_IMODE(path.stat().st_mode):04o}"}


def file_states(runtime: Path, win_exe: Path) -> dict:
    states = {name: source_state(runtime / name) for name in sorted(V2_TARGETS)}
    windows_hash = file_hash(win_exe)
    states[WINDOWS_EXE] = {"sha256": windows_hash} if windows_hash is not None else None
    return states


def manifest_targets(manifest: dict) -> dict:
    schema = manifest.get("schemaVersion")
    files = manifest.get("files")
    names = V2_TARGETS if schema == 2 else V1_TARGETS
    if schema not in (1, 2) or not isinstance(files, dict) or set(files) != names:
        raise RuntimeError("Installed runtime manifest has an invalid target set.")
    for value in files.values():
        if not isinstance(value, dict) or not re.fullmatch("[0-9a-f]{64}", str(value.get("sha256", ""))):
            raise RuntimeError("Installed runtime manifest has invalid file metadata.")
        if not re.fullmatch("0[0-7]{3}", str(value.get("mode", ""))):
            raise RuntimeError("Installed runtime manifest has invalid file mode.")
    return files


def set_program(runtime: Path, helper: Path, name: str, source: Path | None,
                current: dict | None, wanted: dict | None) -> None:
    if name == WINDOWS_EXE:
        windows(helper, "file", source=wslpath("-w", source) if source else None,
                expected=current["sha256"] if current else None,
                sourceHash=wanted["sha256"] if wanted else None)
        return
    destination = runtime / name
    if source_state(destination) != current:
        raise RuntimeError(f"Program changed while installing: {destination}")
    if source is None:
        destination.unlink(missing_ok=True)
        sync_directory(runtime)
    else:
        content = source.read_bytes()
        if hashlib.sha256(content).hexdigest() != wanted["sha256"]:
            raise RuntimeError(f"Program source failed verification: {source}")
        atomic_write(destination, content, int(wanted["mode"], 8))


def validated_backup(runtime: Path, backup: Path) -> tuple[dict, dict | None]:
    if not backup.resolve(strict=True).is_relative_to((runtime / "backups").resolve()):
        raise RuntimeError(f"Backup is outside the runtime backup directory: {backup}")
    record = read_json(backup / "backup-manifest.json")
    schema = record.get("schemaVersion")
    names = V2_TARGETS | {WINDOWS_EXE} if schema == 2 else V1_TARGETS
    existing = record.get("files")
    absent = record.get("absentTargets")
    if (
        schema not in (1, 2) or record.get("runtimeRoot") != str(runtime)
        or not isinstance(existing, dict) or not isinstance(absent, list)
        or set(existing) & set(absent) or set(existing) | set(absent) != names
    ):
        raise RuntimeError(f"Invalid program backup: {backup}")
    result = {name: None for name in V2_TARGETS | {WINDOWS_EXE}}
    for name, info in existing.items():
        if not isinstance(info, dict) or file_hash(backup / name) != info.get("sha256"):
            raise RuntimeError(f"Invalid program backup file: {backup / name}")
        if name != WINDOWS_EXE and not re.fullmatch("0[0-7]{3}", str(info.get("mode", ""))):
            raise RuntimeError(f"Invalid program backup mode: {name}")
        result[name] = info
    previous = record.get("previousManifest")
    if previous is None:
        return result, None
    old_file = backup / "runtime-manifest.json"
    if not isinstance(previous, dict) or file_hash(old_file) != previous.get("sha256"):
        raise RuntimeError("Previous runtime manifest failed verification.")
    old_manifest = read_json(old_file)
    if old_manifest.get("runtimeRoot") != str(runtime):
        raise RuntimeError("Previous runtime manifest belongs to another runtime.")
    manifest_targets(old_manifest)
    return result, old_manifest


def recover_programs(runtime: Path, helper: Path, win_exe: Path) -> None:
    state = runtime / "router-state"
    journal_path = state / TRANSACTION_FILE
    if not journal_path.exists():
        return
    journal = read_json(journal_path)
    if journal.get("schemaVersion") != 1 or journal.get("windowsExe") != str(win_exe):
        raise RuntimeError("Program transaction belongs to a different installation.")
    backup = Path(journal["backupDir"])
    before, _old_manifest = validated_backup(runtime, backup)
    wanted = journal["desiredFiles"]
    actual = file_states(runtime, win_exe)
    if set(wanted) != set(before):
        raise RuntimeError("Incomplete program transaction.")
    manifest_file = state / "runtime-manifest.json"
    current_hash = file_hash(manifest_file)
    old_hash = file_hash(backup / "runtime-manifest.json")
    new_hash = journal["desiredManifestSha256"]
    if current_hash != new_hash or actual != wanted:
        if current_hash not in (old_hash, new_hash):
            raise RuntimeError(f"Runtime manifest was changed outside the transaction: {manifest_file}")
        for name, value in actual.items():
            if value not in (before[name], wanted[name]):
                raise RuntimeError(f"Program was changed outside the transaction: {name}")
        for name, value in actual.items():
            if value != before[name]:
                source = backup / name if before[name] is not None else None
                set_program(runtime, helper, name, source, value, before[name])
        if old_hash is None:
            manifest_file.unlink(missing_ok=True)
        else:
            atomic_write(manifest_file, (backup / "runtime-manifest.json").read_bytes())
        if file_states(runtime, win_exe) != before:
            raise RuntimeError("Recovered program files did not match the backup.")
    journal_path.unlink()
    sync_directory(state)


def apply_programs(runtime: Path, helper: Path, win_exe: Path, source: Path, wanted: dict,
                   manifest: dict | None, *, fail_after: int = 0, exact_manifest: bytes | None = None) -> Path:
    state = runtime / "router-state"
    journal = state / TRANSACTION_FILE
    manifest_file = state / "runtime-manifest.json"
    recover_programs(runtime, helper, win_exe)
    before = file_states(runtime, win_exe)
    current = read_json(manifest_file) if manifest_file.is_file() else None
    if current is not None:
        manifest_targets(current)
        if current.get("runtimeRoot") != str(runtime):
            raise RuntimeError("Runtime manifest belongs to another installation.")
    if before[WINDOWS_EXE] is not None:
        managed = current.get("windowsBridge", {}) if current else {}
        if managed.get("sha256") != before[WINDOWS_EXE]["sha256"] or (
            wslpath("-u", managed["path"]) != str(win_exe)
        ):
            raise RuntimeError(f"Windows bridge target is not owned by this runtime: {win_exe}")
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    backup = runtime / "backups" / f"{stamp}-{uuid.uuid4().hex[:12]}"
    backup.mkdir(parents=True, mode=0o700)
    files = {}
    try:
        for name, info in before.items():
            if info is None:
                continue
            target = win_exe if name == WINDOWS_EXE else runtime / name
            atomic_write(backup / name, target.read_bytes())
            files[name] = info
        old = None
        if manifest_file.is_file():
            atomic_write(backup / "runtime-manifest.json", manifest_file.read_bytes())
            old = {"sha256": sha256(backup / "runtime-manifest.json")}
        write_json(backup / "backup-manifest.json", {
            "schemaVersion": 2, "runtimeRoot": str(runtime), "files": files,
            "absentTargets": sorted(set(before) - set(files)), "previousManifest": old,
        })
        validated_backup(runtime, backup)
    except BaseException:
        shutil.rmtree(backup)
        raise
    if manifest is not None and manifest.get("schemaVersion") == 2 and exact_manifest is None:
        manifest = {**manifest, "backupDir": str(backup)}
    desired_bytes = exact_manifest if exact_manifest is not None else (json_bytes(manifest) if manifest is not None else None)
    write_json(journal, {
        "schemaVersion": 1, "attemptId": uuid.uuid4().hex, "windowsExe": str(win_exe),
        "backupDir": str(backup), "desiredFiles": wanted,
        "previousReleaseId": current.get("releaseId") if current else None,
        "desiredReleaseId": manifest.get("releaseId") if manifest else None,
        "desiredManifestSha256": hashlib.sha256(desired_bytes).hexdigest() if desired_bytes else None,
    })
    try:
        changed = 0
        for name, value in wanted.items():
            if before[name] == value:
                continue
            set_program(runtime, helper, name, source / name if value else None, before[name], value)
            changed += 1
            if fail_after and changed >= fail_after:
                raise RuntimeError(f"Injected install failure after {changed} targets")
        if file_states(runtime, win_exe) != wanted:
            raise RuntimeError("Installed files do not match the release.")
        if desired_bytes is None:
            manifest_file.unlink(missing_ok=True)
        else:
            atomic_write(manifest_file, desired_bytes)
    except BaseException:
        recover_programs(runtime, helper, win_exe)
        raise
    journal.unlink()
    sync_directory(state)
    return backup

def install_bridge(runtime: Path, stage: Path, package: Path, artifact: Path,
                   files: dict, *, dry_run: bool) -> None:
    record = check_windows_payload(artifact, package)
    helper = package / "scripts/manage" / WINDOWS_HELPER
    info = windows(helper, "observe")
    dest = Path(wslpath("-u", info["exe"]))
    entry = entry_manifest(runtime, info)
    manifest_file = runtime / "router-state/runtime-manifest.json"
    payload = [(name, metadata["sha256"], metadata["mode"]) for name, metadata in sorted(files.items())]
    payload.append((WINDOWS_EXE, record["sha256"], "x64"))
    release = hashlib.sha256(json_bytes({"files": payload})).hexdigest()
    manifest = {
        "schemaVersion": 2, "runtimeRoot": str(runtime), "releaseId": release,
        "installedAt": datetime.now(timezone.utc).isoformat(), "files": files,
        "windowsBridge": {"path": info["exe"], "sha256": record["sha256"],
                          "architecture": "x64", "compilerVersion": record["compilerVersion"]},
        "entry": entry,
    }
    wanted = {**files, WINDOWS_EXE: {"sha256": record["sha256"]}}
    print(f"release_id={release}")
    print(f"runtime_root={runtime}")
    print(f"windows_bridge_target={info['exe']}")
    if dry_run:
        actual = file_states(runtime, dest)
        for name, metadata in wanted.items():
            state = "unchanged" if actual[name] == metadata else "replace"
            print(f"dry_run_target={name} status={state} sha256={metadata['sha256']}")
        print("backup_dir=none")
        print(f"manifest={manifest_file}")
        print("install_result=dry-run")
        return
    check_desktop_stopped(info)
    runtime.mkdir(parents=True, exist_ok=True, mode=0o700)
    runtime.chmod(0o700)
    (runtime / "backups").mkdir(exist_ok=True, mode=0o700)
    shutil.copyfile(artifact, stage / WINDOWS_EXE)
    with deployment_lock(runtime):
        check_desktop_stopped(windows(helper, "observe"))
        recover_programs(runtime, helper, dest)
        checked = read_json(manifest_file) if manifest_file.is_file() else None
        if (checked is not None and checked.get("releaseId") == release
                and checked.get("entry") == entry and file_states(runtime, dest) == wanted):
            backup = "none"
            result = "unchanged"
        else:
            snapshot_path = runtime / "router-state" / ENTRY_FILE
            if snapshot_path.is_file() and read_json(snapshot_path).get("phase") != "disabled":
                raise RuntimeError("Disable or recover the current Desktop bridge before updating its files.")
            backup = apply_programs(runtime, helper, dest, stage, wanted, manifest,
                                    fail_after=int(os.environ.get("CODEX_ROUTER_INSTALL_FAIL_AFTER", "0")))
            result = "installed"
        print(f"backup_dir={backup}")
        print(f"manifest={manifest_file}")
        print(f"install_result={result}")


def restore_bridge(runtime: Path, args) -> None:
    backups = runtime / "backups"
    if args.latest:
        choices = sorted((p for p in backups.iterdir() if (p / "backup-manifest.json").is_file()), reverse=True)
        if not choices:
            raise RuntimeError(f"No complete runtime backup found under: {backups}")
        backup = choices[0]
    else:
        backup = Path(args.backup_dir).expanduser().resolve(strict=True)
    wanted, previous = validated_backup(runtime, backup)
    print(f"runtime_root={runtime}")
    print(f"backup_dir={backup}")
    print(f"restore_targets={len(wanted)}")
    if args.dry_run:
        print("restore_result=dry-run")
        return
    # A restored release may replace the helper and remove this Python module.
    with tempfile.TemporaryDirectory(prefix="codex-router-restore-") as scratch:
        helper = Path(scratch) / WINDOWS_HELPER
        installed_helper = runtime / WINDOWS_HELPER
        shutil.copyfile(installed_helper if installed_helper.is_file() else Path(__file__).with_name(WINDOWS_HELPER), helper)
        with deployment_lock(runtime):
            info = windows(helper, "observe")
            check_desktop_stopped(info)
            if info.get("cliPath") == COMMAND:
                raise RuntimeError("Disable the Desktop bridge before restoring a release.")
            dest = Path(wslpath("-u", info["exe"]))
            recover_programs(runtime, helper, dest)
            exact_manifest = (backup / "runtime-manifest.json").read_bytes() if previous else None
            apply_programs(runtime, helper, dest, backup, wanted, previous, exact_manifest=exact_manifest)
    print("restore_result=restored")


def link_state(link: Path) -> dict:
    if link.is_symlink():
        return {"kind": "symlink", "target": os.readlink(link)}
    if link.exists():
        return {"kind": "foreign", "target": None}
    return {"kind": "missing", "target": None}


def same_windows_path(first: str | None, second: str | None) -> bool:
    return bool(first and second and ntpath.normcase(ntpath.normpath(first)) == ntpath.normcase(ntpath.normpath(second)))


def planned_environment(info: dict, entry: dict, runtime: Path) -> dict:
    path = info.get("userPathRaw")
    item = entry["windowsPathEntry"]
    paths = (path or "").split(";")
    add = None if any(same_windows_path(p.strip().strip('"'), item) for p in paths) else item
    updated = item if not path else path + ";" + item
    wsl_env = info.get("wslEnv")
    removed = None
    if info.get("cliPath") == str(runtime / "codex-desktop-wrapper.sh"):
        tokens = (wsl_env or "").split(":")
        matches = [t for t in tokens if t.split("/", 1)[0].casefold() == "codex_cli_path"]
        if matches and matches != ["CODEX_CLI_PATH"]:
            raise RuntimeError("Cannot confirm ownership of the existing CODEX_CLI_PATH WSLENV token.")
        if matches:
            removed = matches[0]
            tokens.remove(removed)
            wsl_env = ":".join(tokens)
    return {
        "cliPath": COMMAND, "userPathRaw": updated if add else path,
        "userPathKind": (info.get("userPathKind") or "ExpandString") if add else info.get("userPathKind"),
        "addedPathEntry": add, "wslEnv": wsl_env, "removedOwnedWslEnvToken": removed,
    }


def resolve_entry(helper: Path, info: dict, entry: dict, path: str | None) -> tuple[str, str, str]:
    first = windows(helper, "resolve", userPathRaw=path).get("first")
    if not same_windows_path(first, info["exe"]):
        raise RuntimeError(f"Windows command resolves to {first or '<missing>'}, expected {info['exe']}")
    command = (
        'PATH="$HOME/.local/share/codex/desktop-cli/public/current:'
        '${CODEX_INSTALL_DIR:-$HOME/.local/bin}:$PATH"; export PATH; '
        f'command -v {COMMAND} && exec {COMMAND} --version'
    )
    result = subprocess.run(
        ["wsl.exe", "-d", entry["wslDistribution"], "--exec", "/usr/bin/bash", "-lc", command],
        capture_output=True, text=True, timeout=20,
    )
    if result.returncode:
        raise RuntimeError(f"WSL command did not resolve or report a version: {result.stderr.strip()[:400]}")
    lines = result.stdout.splitlines()
    if len(lines) != 2 or not re.fullmatch(r"codex-cli [0-9][0-9A-Za-z.+-]*", lines[1]):
        raise RuntimeError("WSL bridge returned unexpected preflight output.")
    resolved = Path(lines[0])
    expected = Path(entry["wslTargetPath"])
    if resolved != Path(entry["wslLinkPath"]) or resolved.resolve(strict=True) != expected:
        raise RuntimeError(f"WSL command resolves to {resolved}, expected the installed link to {expected}")
    return first, str(resolved), lines[1]


def write_environment(helper: Path, field: str, old: dict, new: dict) -> None:
    if old.get(field) != new.get(field) or (field == "userPathRaw" and old["userPathKind"] != new["userPathKind"]):
        windows(helper, "environment", field=field, expected=old.get(field), value=new.get(field),
                expectedKind=old.get("userPathKind"), kind=new.get("userPathKind"))


def remove_added_path(current: str | None, item: str, old_present: bool) -> str | None:
    if current is None:
        return None
    items = current.split(";")
    if items.count(item) > 1:
        raise RuntimeError("Windows user PATH contains duplicate bridge entries.")
    if item not in items:
        if any(same_windows_path(x.strip().strip('"'), item) for x in items):
            raise RuntimeError("The Windows bridge PATH entry was edited outside the transaction.")
        return current
    items.remove(item)
    return ";".join(items) if items or old_present else None


def undo_entry(runtime: Path, helper: Path, snapshot: dict, *, clear: bool) -> None:
    snapshot_path = runtime / "router-state" / ENTRY_FILE
    before, after = snapshot["windowsBefore"], snapshot["windowsApplied"]
    info = windows(helper, "observe")
    selected = info["cliPath"]
    if selected not in (before["cliPath"], after["cliPath"], None if clear else before["cliPath"]):
        raise RuntimeError("Windows CODEX_CLI_PATH changed outside the entry transaction.")
    restored = {**before}
    if clear:
        restored["cliPath"] = None
    if info["wslEnv"] not in (before["wslEnv"], after["wslEnv"]):
        raise RuntimeError("Windows WSLENV changed outside the entry transaction.")
    raw, kind = info["userPathRaw"], info["userPathKind"]
    if (raw, kind) not in ((before["userPathRaw"], before["userPathKind"]),
                           (after["userPathRaw"], after["userPathKind"])):
        added = after["addedPathEntry"]
        restored["userPathRaw"] = remove_added_path(raw, added, before["userPathRaw"] is not None) if added else raw
        restored["userPathKind"] = kind
        if restored["userPathRaw"] is None:
            restored["userPathKind"] = None
    link = Path(snapshot["wslLink"])
    current_link = link_state(link)
    if current_link not in (snapshot["wslLinkBefore"], snapshot["wslLinkApplied"]):
        raise RuntimeError(f"WSL entry changed outside the entry transaction: {link}")
    snapshot["phase"] = "needs_recovery"
    snapshot["clearOnRecover"] = clear
    write_json(snapshot_path, snapshot)
    for field in ("cliPath", "wslEnv", "userPathRaw"):
        write_environment(helper, field, info, restored)
    if current_link != snapshot["wslLinkBefore"] and link.is_symlink():
        link.unlink()
        sync_directory(link.parent)
    windows(helper, "broadcast")
    snapshot["phase"] = "disabled"
    write_json(snapshot_path, snapshot)


def activate(runtime: Path, helper: Path, manifest: dict, info: dict) -> None:
    entry = entry_manifest(runtime, info)
    if entry != manifest.get("entry") or not same_windows_path(manifest["windowsBridge"]["path"], info["exe"]):
        raise RuntimeError("Installed bridge targets belong to another Windows user or WSL distribution.")
    files = manifest_targets(manifest)
    win_exe = Path(wslpath("-u", info["exe"]))
    expected = {**files, WINDOWS_EXE: {"sha256": manifest["windowsBridge"]["sha256"]}}
    if file_states(runtime, win_exe) != expected:
        raise RuntimeError("Program hashes or permissions do not match the installed release.")
    snapshot_path = runtime / "router-state" / ENTRY_FILE
    previous = read_json(snapshot_path) if snapshot_path.is_file() else None
    if previous and previous.get("phase") in ("prepared", "needs_recovery"):
        undo_entry(runtime, helper, previous, clear=bool(previous.get("clearOnRecover")))
        info = windows(helper, "observe")
    if previous and previous.get("phase") == "applied":
        if previous.get("releaseId") != manifest["releaseId"]:
            raise RuntimeError("Disable the previous Desktop bridge before enabling a different release.")
        if info.get("cliPath") != COMMAND:
            raise RuntimeError("Enabled Desktop bridge configuration was changed outside the router.")
        resolve_entry(helper, info, entry, info.get("userPathRaw"))
        print("entry_status=enabled")
        return
    if info.get("cliPath") not in (None, "", str(runtime / "codex-desktop-wrapper.sh")):
        raise RuntimeError("Windows CODEX_CLI_PATH is owned by a different Desktop runtime.")
    link = Path(entry["wslLinkPath"])
    old_link = link_state(link)
    new_link = {"kind": "symlink", "target": entry["wslTargetPath"]}
    if old_link not in ({"kind": "missing", "target": None}, new_link):
        raise RuntimeError(f"WSL command is owned by another installation: {link}")
    if old_link == new_link and not (previous and previous.get("wslLinkBefore") == old_link):
        raise RuntimeError(f"Existing WSL bridge link has no router ownership snapshot: {link}")
    updated = planned_environment(info, entry, runtime)
    snapshot = {
        "schemaVersion": 2, "releaseId": manifest["releaseId"], "attemptId": uuid.uuid4().hex, "phase": "prepared",
        "windowsBefore": {k: info[k] for k in ("cliPath", "userPathRaw", "userPathKind", "wslEnv")},
        "windowsApplied": updated, "wslLink": str(link), "wslLinkBefore": old_link, "wslLinkApplied": new_link,
    }
    write_json(snapshot_path, snapshot)
    try:
        if old_link != new_link:
            link.parent.mkdir(parents=True, exist_ok=True)
            link.symlink_to(new_link["target"])
            sync_directory(link.parent)
        resolve_entry(helper, info, entry, updated["userPathRaw"])
        for field in ("userPathRaw", "wslEnv", "cliPath"):
            write_environment(helper, field, info, updated)
        effective = windows(helper, "observe")
        if any(effective[k] != updated[k] for k in ("cliPath", "userPathRaw", "userPathKind", "wslEnv")):
            raise RuntimeError("Windows user environment verification failed.")
        windows(helper, "broadcast")
        snapshot["phase"] = "applied"
        write_json(snapshot_path, snapshot)
    except BaseException:
        undo_entry(runtime, helper, snapshot, clear=False)
        raise
    print("entry_status=enabled")


def entry_command(runtime: Path, action: str, options: list[str]) -> int:
    if options not in ([], ["--clear"]) or (action == "enable" and options):
        raise RuntimeError(f"Usage: {action}-desktop-router.sh" + (" [--clear]" if action == "disable" else ""))
    state = runtime / "router-state"
    helper = runtime / WINDOWS_HELPER
    with deployment_lock(runtime):
        if (state / TRANSACTION_FILE).exists():
            raise RuntimeError("Recover the interrupted program transaction before changing the Desktop entry.")
        info = windows(helper, "observe")
        check_desktop_stopped(info)
        if action == "enable":
            activate(runtime, helper, read_json(state / "runtime-manifest.json"), info)
        else:
            snapshot_path = state / ENTRY_FILE
            snapshot = read_json(snapshot_path) if snapshot_path.is_file() else None
            if snapshot is not None and snapshot.get("phase") != "disabled":
                undo_entry(runtime, helper, snapshot, clear=bool(options))
            elif options and info["cliPath"] == str(runtime / "codex-desktop-wrapper.sh"):
                write_environment(helper, "cliPath", info, {"cliPath": None})
                windows(helper, "broadcast")
            elif info["cliPath"] == COMMAND:
                raise RuntimeError("The Desktop bridge is enabled but its rollback snapshot is missing.")
            print("entry_status=disabled")
    return 0


def inspect_entry(runtime: Path, manifest: dict) -> tuple[str, str, dict, dict]:
    helper = runtime / WINDOWS_HELPER
    info = windows(helper, "observe")
    entry = entry_manifest(runtime, info)
    if entry != manifest.get("entry"):
        raise RuntimeError("The bridge manifest does not match the current Windows/WSL user.")
    extra = {"desktop_package_version": info.get("packageVersion") or "unknown"}
    cli = info.get("cliPath")
    if cli in (None, ""):
        return "official", "disabled", info, extra
    if cli == str(runtime / "codex-desktop-wrapper.sh"):
        return "legacy", "mismatch", info, extra
    if cli != COMMAND:
        return "unknown", "mismatch", info, extra
    win, wsl, version = resolve_entry(helper, info, entry, info["userPathRaw"])
    extra.update(windows_entry_path=win, wsl_entry_path=wsl, wsl_entry_version=version)
    return "bridge", "enabled", info, extra


if __name__ == "__main__":
    try:
        raise SystemExit(entry_command(Path(sys.argv[2]).resolve(), sys.argv[1], sys.argv[3:]))
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
        print(f"Desktop router entry operation failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
