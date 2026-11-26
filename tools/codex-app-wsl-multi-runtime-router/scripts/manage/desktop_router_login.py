"""Manage the scoped Bash login entry for the Desktop Ubuntu connection."""
from __future__ import annotations

import base64
import contextlib
import fcntl
import json
import os
import shlex
import stat
import subprocess
import sys
import tempfile
from pathlib import Path


HOOK = "codex-desktop-wsl-login.sh"
TARGETS = {HOOK: 0o700, "desktop_router_login.py": 0o700}
STATE = "wsl-login-entry.json"
BEGIN = b"# BEGIN Codex Desktop WSL Router"
END = b"# END Codex Desktop WSL Router"


def profile_for_login() -> Path:
    home = Path.home()
    for filename in (".bash_profile", ".bash_login", ".profile"):
        path = home / filename
        if path.is_symlink() or (path.exists() and os.access(path, os.R_OK)):
            return path
    return home / ".profile"


def read_profile(path: Path) -> bytes:
    if path.parent != Path.home() or path.name not in {".bash_profile", ".bash_login", ".profile"}:
        raise RuntimeError(f"Unrecognized Bash login file: {path}")
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise RuntimeError(f"Bash login file is not a regular file: {path}")
    return path.read_bytes() if path.exists() else b""


def replace(path: Path, content: bytes, mode: int) -> None:
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def windows_state() -> dict:
    script = """
    [ordered]@{
      user=[Environment]::GetEnvironmentVariable('CODEX_CLI_PATH','User')
      machine=[Environment]::GetEnvironmentVariable('CODEX_CLI_PATH','Machine')
      desktopRunning=[bool](Get-Process ChatGPT -ErrorAction SilentlyContinue)
    } | ConvertTo-Json -Compress
    """
    result = subprocess.check_output(["powershell.exe", "-NoProfile", "-NonInteractive",
                                      "-Command", script], timeout=10, text=True)
    return json.loads(result.lstrip("\ufeff"))


def snapshot_path(runtime: Path) -> Path:
    return runtime / "router-state" / STATE


def read_snapshot(runtime: Path) -> dict | None:
    path = snapshot_path(runtime)
    if path.is_file():
        value = json.loads(path.read_text())
        if value.get("schemaVersion") != 1 or value.get("runtime") != str(runtime):
            raise RuntimeError(f"Unrecognized WSL login snapshot: {path}")
        return value
    return None


def save_snapshot(runtime: Path, snapshot: dict) -> None:
    replace(snapshot_path(runtime), (json.dumps(snapshot, indent=2) + "\n").encode(), 0o600)


def inspect(runtime: Path, *, check_windows: bool = True) -> tuple[str, str]:
    saved = read_snapshot(runtime)
    if not saved or saved.get("phase") == "disabled":
        return "official", "disabled"
    path = Path(saved["profile"])
    block = base64.b64decode(saved["block"], validate=True)
    if path != profile_for_login() or read_profile(path).count(block) != 1:
        raise RuntimeError(f"Managed WSL login entry does not match its snapshot: {path}")
    if not (runtime / HOOK).is_file():
        raise RuntimeError(f"Managed WSL login hook is missing: {runtime / HOOK}")
    if saved["phase"] != "enabled":
        raise RuntimeError(f"An interrupted WSL login change requires recovery: {path}")
    if check_windows:
        state = windows_state()
        if state.get("user") or state.get("machine"):
            raise RuntimeError("WSL login mode requires the official Windows Desktop entry.")
    return "wsl-login", "enabled"


def enable(runtime: Path) -> None:
    state = windows_state()
    if state.get("user") or state.get("machine"):
        raise RuntimeError("Remove the Windows CODEX_CLI_PATH override before enabling WSL login mode.")
    if not (runtime / HOOK).is_file() or not os.access(runtime / "codex-desktop-wrapper.sh", os.X_OK):
        raise RuntimeError("Install the WSL login release before enabling it.")
    if state.get("desktopRunning"):
        raise RuntimeError("Exit Codex Desktop before enabling its WSL login entry.")
    saved = read_snapshot(runtime)
    if saved and saved["phase"] != "disabled":
        if saved["phase"] == "enabled":
            inspect(runtime, check_windows=False)
            print("entry_status=enabled")
            return
        disable(runtime, verify_stopped=False)
    path = profile_for_login()
    before = read_profile(path)
    if BEGIN in before or END in before:
        raise RuntimeError(f"Bash login file already contains an unowned router entry: {path}")
    payload = (
        "# BEGIN Codex Desktop WSL Router\n"
        "if [ -n \"${BASH_VERSION-}\" ]; then\n"
        f"    . {shlex.quote(str(runtime / HOOK))}\n"
        "fi\n"
        "# END Codex Desktop WSL Router\n"
    ).encode()
    block = (b"\n" if before and not before.endswith(b"\n") else b"") + payload
    existed = path.exists()
    mode = stat.S_IMODE(path.stat().st_mode) if existed else 0o644
    saved = {
        "schemaVersion": 1, "runtime": str(runtime), "profile": str(path),
        "before": base64.b64encode(before).decode(), "block": base64.b64encode(block).decode(),
        "beforeExisted": existed, "beforeMode": mode, "phase": "prepared",
    }
    save_snapshot(runtime, saved)
    if read_profile(path) != before:
        raise RuntimeError(f"Bash login file changed during preflight: {path}")
    replace(path, before + block, mode)
    saved["phase"] = "enabled"
    save_snapshot(runtime, saved)
    print("entry_status=enabled")


def disable(runtime: Path, *, verify_stopped: bool = True) -> None:
    saved = read_snapshot(runtime)
    if not saved or saved["phase"] == "disabled":
        print("entry_status=disabled")
        return
    if verify_stopped and windows_state().get("desktopRunning"):
        raise RuntimeError("Exit Codex Desktop before disabling its WSL login entry.")
    path = Path(saved["profile"])
    before = base64.b64decode(saved["before"], validate=True)
    block = base64.b64decode(saved["block"], validate=True)
    current = read_profile(path)
    if current.count(block) == 1:
        restored = current.replace(block, b"", 1)
        if restored == before == b"" and not saved["beforeExisted"]:
            path.unlink()
        else:
            replace(path, restored, stat.S_IMODE(path.stat().st_mode))
    elif current != before:
        raise RuntimeError(f"Managed WSL login block changed outside the router: {path}")
    saved["phase"] = "disabled"
    save_snapshot(runtime, saved)
    print("entry_status=disabled")


def main() -> int:
    runtime = Path(sys.argv[2]).resolve()
    action = sys.argv[1]
    options = sys.argv[3:]
    if action not in ("enable", "disable") or (options and (action != "disable" or options != ["--clear"])):
        raise RuntimeError("Usage: desktop_router_login.py enable|disable RUNTIME_ROOT [--clear]")
    os.umask(0o077)
    with contextlib.ExitStack() as stack:
        lock = stack.enter_context((runtime / "router-state/install.lock").open("a+b"))
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        if action == "enable":
            enable(runtime)
        else:
            disable(runtime)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
        print(f"WSL login entry failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
