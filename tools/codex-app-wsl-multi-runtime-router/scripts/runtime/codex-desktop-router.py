#!/usr/bin/env python3
"""Route Codex Desktop app-server requests to per-project runtime profiles.

This program speaks the Codex app-server JSON-RPC protocol over stdio using
newline-delimited JSON or Content-Length framing. It starts one selected Codex
app-server per runtime profile and routes project-scoped requests by cwd or
threadId. Project-root ./codex is preferred; public Codex is the missing-file
fallback.
"""
from __future__ import annotations

import base64
import concurrent.futures
import contextlib
import fcntl
import hashlib
import json
import os
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
from collections.abc import Iterator
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Any

JSON = dict[str, Any]

RUNTIME_ROOT = Path(os.environ.get("CODEX_RUNTIME_ROOT", str(Path.home() / ".codex-runtime"))).expanduser()
STATE_DIR = RUNTIME_ROOT / "router-state"
LOG_FILE = STATE_DIR / "router.log"
THREAD_MAP_FILE = STATE_DIR / "thread-map.json"
PROFILE_MAP_FILE = STATE_DIR / "profile-map.json"
STATE_LOCK_FILE = STATE_DIR / "state.lock"
PROJECT_POLICY_FILE = STATE_DIR / "project-policy.json"
ENSURE_PROFILE = RUNTIME_ROOT / "ensure-profile.sh"
CONTROL_PROFILE = "desktop-control"
DESKTOP_ENTRY = os.environ.pop("CODEX_ROUTER_DESKTOP_ENTRY", "legacy")
PROJECT_PREFIX = "desktop-project-"
REQUEST_TIMEOUT_SECS = float(os.environ.get("CODEX_ROUTER_REQUEST_TIMEOUT_SECS", "20"))
ENV_TIMEOUT_SECS = float(os.environ.get("CODEX_ROUTER_ENV_TIMEOUT_SECS", "30"))
PROBE_TIMEOUT_SECS = float(os.environ.get("CODEX_ROUTER_PROBE_TIMEOUT_SECS", "5"))
LIST_TIMEOUT_SECS = float(os.environ.get("CODEX_ROUTER_LIST_TIMEOUT_SECS", "30"))
LIST_WORKERS = max(1, int(os.environ.get("CODEX_ROUTER_LIST_WORKERS", "4")))
LIST_PAGE_SIZE = max(1, int(os.environ.get("CODEX_ROUTER_LIST_PAGE_SIZE", "100")))
LIST_MAX_LIMIT = max(1, int(os.environ.get("CODEX_ROUTER_LIST_MAX_LIMIT", "1000")))
LOG_MAX_BYTES = max(1024, int(os.environ.get("CODEX_ROUTER_LOG_MAX_BYTES", str(10 * 1024 * 1024))))
LOG_BACKUPS = max(1, int(os.environ.get("CODEX_ROUTER_LOG_BACKUPS", "3")))
CURSOR_TTL_SECS = max(60, int(os.environ.get("CODEX_ROUTER_CURSOR_TTL_SECS", "600")))
ENV_EXPORT_ALLOWLIST = {
    "http_proxy",
    "https_proxy",
    "all_proxy",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "ALL_PROXY",
}


@dataclass(frozen=True)
class CodexSelection:
    path: str
    source: str
    version: str
    channel: str = "unknown"


stdout_lock = threading.Lock()
state_lock = threading.RLock()
log_lock = threading.Lock()
profiles: dict[str, "Upstream"] = {}
thread_map: dict[str, str] = {}
profile_map: dict[str, dict[str, Any]] = {}
client_pending: dict[str, tuple[str, str]] = {}
server_request_map: dict[str, tuple[str, Any]] = {}
internal_waits: dict[str, tuple[str, threading.Event, dict[str, Any]]] = {}
initial_initialize: JSON | None = None
initial_initialized: JSON | None = None
MODEL_DIAGNOSTICS = os.environ.get("CODEX_ROUTER_MODEL_DIAGNOSTICS") == "1"
internal_counter = 0
client_framing = "line"
shutdown_started = False
list_cursors: dict[str, dict[str, Any]] = {}


def to_wsl_path(path_text: str) -> str:
    if re.match(r"^[A-Za-z]:[\\/]", path_text):
        converted = shutil.which("wslpath")
        if converted:
            result = subprocess.run(
                [converted, "-u", path_text],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                check=False,
            )
            if result.returncode == 0 and result.stdout.strip():
                return result.stdout.strip()
    return path_text


def executable_file(path_text: str | None) -> str | None:
    if not path_text:
        return None
    candidate = Path(to_wsl_path(path_text)).expanduser()
    try:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    except OSError:
        return None
    return None


def probe_codex(path_text: str, source: str, env: dict[str, str] | None = None) -> CodexSelection:
    candidate = Path(to_wsl_path(path_text)).expanduser()
    try:
        resolved = candidate.resolve(strict=True)
    except (OSError, RuntimeError) as exc:
        raise RuntimeError(f"{source} Codex cannot be resolved: {candidate}: {exc}") from exc
    if not resolved.is_file():
        raise RuntimeError(f"{source} Codex is not a regular file: {resolved}")
    if not os.access(resolved, os.X_OK):
        raise RuntimeError(f"{source} Codex is not executable: {resolved}")
    try:
        with resolved.open("rb") as binary:
            magic = binary.read(4)
    except OSError as exc:
        raise RuntimeError(f"cannot read {source} Codex: {resolved}: {exc}") from exc
    if magic != b"\x7fELF":
        raise RuntimeError(f"{source} Codex must be a Linux ELF executable: {resolved}")
    try:
        result = subprocess.run(
            [str(resolved), "--version"],
            stdin=subprocess.DEVNULL,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=PROBE_TIMEOUT_SECS,
            check=False,
        )
    except (OSError, UnicodeError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"failed to probe {source} Codex: {resolved}: {exc}") from exc
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise RuntimeError(f"{source} Codex --version failed ({result.returncode}): {resolved}: {detail}")
    version = (result.stdout or result.stderr).strip().splitlines()
    return CodexSelection(path=str(resolved), source=source, version=version[0] if version else "unknown")


def candidate_wsl_bin_roots() -> list[Path]:
    roots = [Path.home() / ".codex" / "bin" / "wsl"]
    userprofile = os.environ.get("USERPROFILE")
    if not userprofile:
        powershell = shutil.which("powershell.exe")
        if powershell:
            # WSL forwards inherited stdin to Windows even for a one-shot command.
            try:
                result = subprocess.run(
                    [powershell, "-NoProfile", "-Command", "[Environment]::GetFolderPath('UserProfile')"],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    timeout=5,
                    check=False,
                )
                if result.returncode == 0 and result.stdout.strip():
                    userprofile = result.stdout.lstrip("\ufeff").strip()
            except (OSError, subprocess.TimeoutExpired):
                pass
    if userprofile:
        roots.append(Path(to_wsl_path(userprofile)).expanduser() / ".codex" / "bin" / "wsl")
    unique: list[Path] = []
    seen: set[str] = set()
    for root in roots:
        key = str(root)
        if key not in seen:
            unique.append(root)
            seen.add(key)
    return unique


def blocked_executable_paths() -> set[Path]:
    blocked = {Path(__file__).resolve()}
    for value in (os.environ.get("CODEX_CLI_PATH"), os.environ.get("CODEX_DESKTOP_ROUTER")):
        if not value:
            continue
        try:
            blocked.add(Path(to_wsl_path(value)).expanduser().resolve())
        except OSError:
            pass
    return blocked


def read_project_policy() -> dict[str, Any]:
    if not PROJECT_POLICY_FILE.exists():
        return {
            "schemaVersion": 3,
            "globalCodexMode": "project-policy",
            "globalCodexModeRevision": 0,
            "registeredProjectRoots": [],
            "projects": {},
        }
    try:
        value = json.loads(PROJECT_POLICY_FILE.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError(f"project policy is invalid: {PROJECT_POLICY_FILE}: {exc}") from exc
    if not isinstance(value, dict) or value.get("schemaVersion") not in {1, 2, 3} or not isinstance(value.get("projects"), dict):
        raise RuntimeError(f"project policy has unsupported schema: {PROJECT_POLICY_FILE}")
    roots = value.get("registeredProjectRoots", [])
    if not isinstance(roots, list) or any(
        not isinstance(root, str) or not Path(root).is_absolute() for root in roots
    ):
        raise RuntimeError("registeredProjectRoots must contain absolute WSL paths")
    value["registeredProjectRoots"] = roots
    if value["schemaVersion"] == 3:
        global_mode = value.get("globalCodexMode", "project-policy")
        global_revision = value.get("globalCodexModeRevision", 0)
        if global_mode not in {"project-policy", "app-wsl"}:
            raise RuntimeError(f"project policy has invalid globalCodexMode: {global_mode!r}")
        if not isinstance(global_revision, int) or isinstance(global_revision, bool) or global_revision < 0:
            raise RuntimeError(f"project policy has invalid globalCodexModeRevision: {global_revision!r}")
    return value


def project_policy_for(project_root: str, policy: JSON | None = None) -> dict[str, Any]:
    if policy is None:
        policy = read_project_policy()
    source_schema = policy["schemaVersion"]
    entries = policy["projects"]
    value = entries.get(project_root)
    if value is None:
        registered = matching_registered_root(project_root, policy["registeredProjectRoots"])
        if registered:
            aliases = project_policy_aliases(registered, entries)
            value = aliases.get(registered) or next(iter(aliases.values()), {})
    if not isinstance(value, dict):
        value = {}
    project_mode = "legacy" if source_schema == 1 else value.get("codexMode", "legacy")
    project_revision = 1 if source_schema == 1 else value.get("codexModeRevision", 0)
    if project_mode not in {"legacy", "project-local", "app-wsl", "auto"}:
        raise RuntimeError(f"project policy has invalid codexMode for {project_root}: {project_mode!r}")
    if not isinstance(project_revision, int) or isinstance(project_revision, bool) or project_revision < 0:
        raise RuntimeError(f"project policy has invalid codexModeRevision for {project_root}: {project_revision!r}")
    global_mode = policy.get("globalCodexMode", "project-policy") if source_schema == 3 else "project-policy"
    global_revision = policy.get("globalCodexModeRevision", 0) if source_schema == 3 else 0
    effective_mode = "app-wsl" if global_mode == "app-wsl" else project_mode
    token_payload = json.dumps(
        [global_mode, global_revision, project_mode, project_revision],
        ensure_ascii=True,
        separators=(",", ":"),
    ).encode("utf-8")
    return {
        "allowLocalCodex": value.get("allowLocalCodex") is True,
        "allowEnvHook": value.get("allowEnvHook") is True,
        "listEnabled": value.get("listEnabled") is not False,
        "globalCodexMode": global_mode,
        "globalCodexModeRevision": global_revision,
        "projectCodexMode": project_mode,
        "projectCodexModeRevision": project_revision,
        "codexMode": effective_mode,
        "codexModeRevision": project_revision,
        "policyToken": hashlib.sha256(token_payload).hexdigest(),
    }


def complete_policy_snapshot(policy: dict[str, Any]) -> dict[str, Any]:
    result = dict(policy)
    result.setdefault("globalCodexMode", "project-policy")
    result.setdefault("globalCodexModeRevision", 0)
    result.setdefault("projectCodexMode", result.get("codexMode", "legacy"))
    result.setdefault("projectCodexModeRevision", result.get("codexModeRevision", 0))
    result.setdefault("codexMode", result["projectCodexMode"])
    result.setdefault("codexModeRevision", result["projectCodexModeRevision"])
    if "policyToken" not in result:
        payload = json.dumps(
            [
                result["globalCodexMode"],
                result["globalCodexModeRevision"],
                result["projectCodexMode"],
                result["projectCodexModeRevision"],
            ],
            ensure_ascii=True,
            separators=(",", ":"),
        ).encode("utf-8")
        result["policyToken"] = hashlib.sha256(payload).hexdigest()
    return result


VersionKey = tuple[int, int, int, bool]
Installation = tuple[CodexSelection, VersionKey]
VERSION_CORE = r"([0-9]+)\.([0-9]+)\.([0-9]+)"
VERSION_SUFFIX = r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*"


def parse_cli_version(line: str) -> VersionKey | None:
    match = re.fullmatch(
        rf"codex-cli {VERSION_CORE}(-{VERSION_SUFFIX})?(?:\+{VERSION_SUFFIX})?", line.strip()
    )
    if not match:
        return None
    try:
        return int(match[1]), int(match[2]), int(match[3]), match[4] is None
    except ValueError:
        return None


class SelectionError(RuntimeError):
    def __init__(self, reason: str, detail: str):
        super().__init__(detail)
        self.reason = reason


def candidate_snapshot(entry: Path, root: Path, blocked: set[Path]) -> tuple[Path, int, int, int, int]:
    resolved = entry.resolve(strict=True)
    if resolved in blocked or not resolved.is_relative_to(root):
        raise RuntimeError(f"Disallowed Codex target: {entry}")
    info = resolved.stat()
    return resolved, info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


def probe_installation(
    entry: Path, root: Path, blocked: set[Path], source: str, env: dict[str, str] | None, channel: str,
) -> Installation:
    # The installer can replace current while --version is running.
    for attempt in range(2):
        try:
            before = candidate_snapshot(entry, root, blocked)
        except (OSError, RuntimeError) as exc:
            reason = "changed_during_probe" if attempt else "invalid"
            raise SelectionError(reason, f"Invalid {channel} entry: {entry}") from exc
        failure = None
        try:
            selection = probe_codex(str(before[0]), source, env)
        except RuntimeError as exc:
            failure = exc
        try:
            after = candidate_snapshot(entry, root, blocked)
        except (OSError, RuntimeError):
            after = None
        if before != after:
            continue
        if failure:
            raise SelectionError("invalid", str(failure)) from failure
        key = parse_cli_version(selection.version)
        if key is None:
            raise SelectionError("invalid", f"Invalid {channel} version at {entry}")
        return replace(selection, channel=channel), key
    raise SelectionError("changed_during_probe", f"Codex changed during probe: {entry}")


def stable_installation(root: Path, blocked: set[Path], source: str, env: dict[str, str] | None) -> Installation | None:
    packages = []
    for package in root.glob("npm-*"):
        match = re.fullmatch("npm-" + VERSION_CORE, package.name)
        if match:
            packages.append((tuple(map(int, match.groups())), package))
    for version, package in sorted(packages, reverse=True):
        try:
            real_package = package.resolve(strict=True)
            if real_package.parent != root.resolve() or real_package.name != package.name:
                continue
            candidate, key = probe_installation(
                package / "bin/codex", real_package, blocked, source, env, "manual-stable"
            )
        except (OSError, RuntimeError):
            continue
        if key == (*version, True):
            return candidate, key
    return None


def legacy_candidates(roots: list[Path], managed_only: bool) -> Iterator[tuple[Path, str]]:
    for index, root in enumerate(roots):
        candidates = []
        for path in root.glob("**/codex"):
            if path.relative_to(root).parts[0].startswith("npm-"):
                continue
            try:
                candidates.append((-path.stat().st_mtime_ns, path))
            except (OSError, RuntimeError):
                continue
        for _, path in sorted(candidates):
            yield path, "legacy-wsl" if index == 0 else "legacy-windows"
    if not managed_only:
        path = shutil.which("codex")
        if path:
            yield Path(path), "path"


def managed_installation(current: Path, blocked: set[Path], source: str, env: dict[str, str] | None) -> Installation | None:
    try:
        current.lstat()
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise SelectionError("invalid", f"Cannot inspect {current}") from exc
    return probe_installation(current / "codex", current.parent.resolve(), blocked, source, env, "managed-current")


def select_public_candidate(
    env: dict[str, str] | None, source: str, *, managed_only: bool, quiet: bool = False,
) -> CodexSelection:
    managed_root = Path.home() / ".local/share/codex/desktop-cli/public"
    current = managed_root / "current"
    wsl_root = Path.home() / ".codex/bin/wsl"
    blocked = blocked_executable_paths()
    managed = None
    try:
        managed = managed_installation(current, blocked, source, env)
    except SelectionError as exc:
        if managed_only:
            raise
        with contextlib.suppress(OSError, RuntimeError):
            blocked.add((current / "codex").resolve(strict=True))
        if not quiet:
            log(f"managed Codex unavailable: {exc.reason}")
    if not managed_only:
        manual = stable_installation(wsl_root, blocked, source, env)
        if manual and (not managed or manual[1] > managed[1]):
            return manual[0]
    if managed:
        return managed[0]

    # A rejected installation must not re-enter through a legacy alias or PATH.
    roots = candidate_wsl_bin_roots()
    excluded = [managed_root.resolve()]
    for root in roots:
        for package in root.glob("npm-*"):
            with contextlib.suppress(OSError, RuntimeError):
                excluded.append(package.resolve(strict=True))
                blocked.add((package / "bin/codex").resolve(strict=True))
    for path, channel in legacy_candidates(roots, managed_only):
        try:
            resolved = path.resolve(strict=True)
            if resolved in blocked or any(
                path.is_relative_to(base) or resolved.is_relative_to(base) for base in excluded
            ):
                continue
            if not executable_file(str(resolved)):
                continue
            return replace(probe_codex(str(resolved), source, env), channel=channel)
        except (OSError, RuntimeError):
            continue
    kind = "App managed WSL" if managed_only else "public"
    raise SelectionError("unavailable", f"{kind} Codex CLI not found")


def resolve_public_codex(env: dict[str, str] | None = None, source: str = "public") -> CodexSelection:
    return select_public_candidate(env, source, managed_only=False)


def resolve_app_wsl_codex(env: dict[str, str] | None = None) -> CodexSelection:
    return select_public_candidate(env, "app-wsl", managed_only=True)


def resolve_upstream_codex(
    project_root: str | None,
    env: dict[str, str],
    policy: dict[str, Any] | None = None,
) -> CodexSelection:
    if not project_root:
        return resolve_public_codex(env, "public-control")
    selected_policy = policy or project_policy_for(project_root)
    mode = selected_policy["codexMode"]
    project_codex = Path(project_root) / "codex"
    local_exists = project_codex.exists() or project_codex.is_symlink()

    if mode == "app-wsl":
        return resolve_app_wsl_codex(env)
    if mode == "auto":
        try:
            return resolve_app_wsl_codex(env)
        except RuntimeError as app_error:
            if local_exists and selected_policy["allowLocalCodex"]:
                try:
                    return replace(probe_codex(str(project_codex), "project-local", env), channel="project-local")
                except RuntimeError as local_error:
                    raise RuntimeError(f"auto Codex selection failed: app-wsl={app_error}; project-local={local_error}") from local_error
            raise RuntimeError(f"auto Codex selection failed: app-wsl={app_error}; project-local is unavailable or not authorized") from app_error
    if mode == "project-local":
        if not selected_policy["allowLocalCodex"]:
            raise RuntimeError(f"project-local Codex is not authorized for project root: {project_root}")
        if not local_exists:
            raise RuntimeError(f"project-local Codex does not exist for project root: {project_root}")
        return replace(probe_codex(str(project_codex), "project-local", env), channel="project-local")
    if not local_exists:
        return resolve_public_codex(env, "public-fallback")
    if not selected_policy["allowLocalCodex"]:
        raise RuntimeError(f"project-local Codex is not authorized for project root: {project_root}")
    return replace(probe_codex(str(project_codex), "project-local", env), channel="project-local")


def log(message: str) -> None:
    try:
        with log_lock:
            STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
            rotate_log(LOG_FILE)
            with LOG_FILE.open("a", encoding="utf-8") as f:
                f.write(time.strftime("%Y-%m-%dT%H:%M:%S%z"))
                f.write(" ")
                f.write(message)
                f.write("\n")
            LOG_FILE.chmod(0o600)
    except Exception:
        pass


def rotate_log(path: Path) -> None:
    try:
        if not path.is_file() or path.stat().st_size < LOG_MAX_BYTES:
            return
        oldest = path.with_name(f"{path.name}.{LOG_BACKUPS}")
        if oldest.exists():
            oldest.unlink()
        for index in range(LOG_BACKUPS - 1, 0, -1):
            source = path.with_name(f"{path.name}.{index}")
            if source.exists():
                source.replace(path.with_name(f"{path.name}.{index + 1}"))
        path.replace(path.with_name(f"{path.name}.1"))
    except OSError:
        return


def id_key(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def encode_json_line(message: JSON) -> bytes:
    return json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"


def encode_content_length(message: JSON) -> bytes:
    payload = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return b"Content-Length: " + str(len(payload)).encode("ascii") + b"\r\n\r\n" + payload


class InvalidFrame(ValueError):
    """The frame was consumed in full, but its payload was invalid."""


def decode_frame(payload: bytes, framing: str) -> tuple[JSON, str]:
    try:
        message = json.loads(payload.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise InvalidFrame(
            f"framing={framing} bytes={len(payload)} error={type(exc).__name__} "
            f"offset={exc.start if isinstance(exc, UnicodeDecodeError) else exc.pos}"
        ) from None
    if not isinstance(message, dict):
        raise InvalidFrame(f"framing={framing} bytes={len(payload)} error=expected-object")
    return message, framing


def read_message(reader: Any) -> tuple[JSON | None, str]:
    first = reader.readline()
    if first == b"":
        return None, "line"
    if first.lower().startswith(b"content-length:"):
        headers = [first]
        while True:
            line = reader.readline()
            if line == b"":
                raise EOFError("incomplete Content-Length headers")
            if line in (b"\r\n", b"\n"):
                break
            headers.append(line)
        length = None
        for header in headers:
            if header.lower().startswith(b"content-length:"):
                field = header.split(b":", 1)[1].strip()
                if not field.isdigit():
                    raise ValueError("invalid Content-Length")
                length = int(field)
                break
        if length is None:
            raise RuntimeError("missing Content-Length header")
        payload = reader.read(length)
        if len(payload) != length:
            raise EOFError("incomplete Content-Length body")
        return decode_frame(payload, "content-length")
    if not first.endswith(b"\n"):
        raise EOFError("incomplete JSONL frame")
    return decode_frame(first, "line")


def write_stdout(message: JSON) -> None:
    data = encode_content_length(message) if client_framing == "content-length" else encode_json_line(message)
    with stdout_lock:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()


def sanitize_profile_part(text: str) -> str:
    lowered = text.lower()
    safe = re.sub(r"[^a-z0-9._-]+", "-", lowered)
    safe = re.sub(r"-+", "-", safe).strip("-")
    return safe or "project"


def normalize_dir(path_text: str) -> str:
    try:
        path = Path(to_wsl_path(path_text)).expanduser()
        if path.exists():
            return str(path.resolve())
    except Exception:
        pass
    return to_wsl_path(path_text).rstrip("/") or path_text


def git_root_for(cwd: str) -> str | None:
    try:
        result = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--show-toplevel"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            check=False,
        )
    except Exception:
        return None
    if result.returncode != 0:
        return None
    root = result.stdout.strip()
    return root or None


def project_root_for_cwd(cwd: str) -> str:
    normalized = normalize_dir(cwd)
    root = git_root_for(normalized)
    return normalize_dir(root) if root else normalized


def same_project_root(left: str, right: str) -> bool:
    if left == right:
        return True
    left = to_wsl_path(left)
    right = to_wsl_path(right)
    if left == right:
        return True
    if left.casefold() != right.casefold():
        return False
    try:
        return os.path.samefile(left, right)
    except OSError:
        return False


def canonical_workspace_root(cwd: str) -> str:
    root = project_root_for_cwd(cwd)
    if not re.match(r"^/mnt/[a-z]/", root) or not Path(root).is_dir():
        return root
    parts = Path(root).parts
    current = Path(*parts[:3])
    for part in parts[3:]:
        requested = current / part
        try:
            names = os.listdir(current)
        except OSError:
            return root
        if part not in names:
            part = next((
                name for name in sorted(names)
                if name.casefold() == part.casefold() and same_project_root(str(requested), str(current / name))
            ), part)
        current /= part
    return str(current)


def matching_registered_root(path: str, roots: list[str]) -> str | None:
    if path in roots:
        return path
    return next((root for root in sorted(roots) if same_project_root(path, root)), None)


def project_policy_aliases(project_root: str, entries: JSON) -> JSON:
    return {
        root: entry for root, entry in entries.items()
        if isinstance(entry, dict) and same_project_root(project_root, root)
    }


def registered_root_for_cwd(cwd: str, policy: JSON) -> str | None:
    roots = policy["registeredProjectRoots"]
    if not roots:
        return None
    normalized = normalize_dir(cwd)
    if not Path(normalized).is_absolute():
        return None
    git_root = git_root_for(normalized)
    if git_root:
        return matching_registered_root(normalize_dir(git_root), roots)
    for ancestor in (Path(normalized), *Path(normalized).parents):
        registered = matching_registered_root(str(ancestor), roots)
        if registered:
            return registered
    return None


def check_project_policy_aliases(project_root: str, policy: JSON) -> None:
    aliases = project_policy_aliases(project_root, policy["projects"])
    first = next(iter(aliases.values()), {})
    defaults = {
        "allowLocalCodex": False, "allowEnvHook": False, "listEnabled": True,
        "codexMode": "legacy", "codexModeRevision": 1 if policy["schemaVersion"] == 1 else 0,
    }
    conflicts = [
        key for key, default in defaults.items()
        if any(entry.get(key, default) != first.get(key, default) for entry in aliases.values())
    ]
    if conflicts:
        raise RuntimeError(f"conflicting project policy for {', '.join(aliases)}: {', '.join(conflicts)}")


def load_json_map(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        loaded = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(loaded, dict):
            return loaded
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError(f"invalid JSON state file {path}: {exc}") from exc
    raise RuntimeError(f"JSON state file must contain an object: {path}")


@contextlib.contextmanager
def state_file_lock() -> Any:
    STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    with STATE_LOCK_FILE.open("a+b") as lock_file:
        STATE_LOCK_FILE.chmod(0o600)
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)


@contextlib.contextmanager
def project_hook_lock(project_root: str) -> Any:
    lock_dir = STATE_DIR / "hook-locks"
    lock_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock_dir.chmod(0o700)
    digest = hashlib.sha256(project_root.encode("utf-8")).hexdigest()
    lock_path = lock_dir / f"{digest}.lock"
    with lock_path.open("a+b") as lock_file:
        lock_path.chmod(0o600)
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)


def write_json_atomic(path: Path, value: dict[str, Any]) -> None:
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    try:
        with tmp.open("w", encoding="utf-8") as output:
            json.dump(value, output, ensure_ascii=False, indent=2, sort_keys=True)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        tmp.chmod(0o600)
        tmp.replace(path)
    finally:
        if tmp.exists():
            tmp.unlink()


def save_json_map(path: Path, data: dict[str, Any]) -> None:
    with state_file_lock():
        on_disk = load_json_map(path)
        merged = dict(on_disk)
        for key, value in data.items():
            if isinstance(merged.get(key), dict) and isinstance(value, dict):
                merged_entry = dict(merged[key])
                merged_entry.update(value)
                merged[key] = merged_entry
            else:
                merged[key] = value
        write_json_atomic(path, merged)


def load_thread_map() -> None:
    global thread_map
    loaded = load_json_map(THREAD_MAP_FILE)
    thread_map = {key: value for key, value in loaded.items() if isinstance(key, str) and isinstance(value, str)}


def save_thread_map(updates: dict[str, str], *, preserve_existing: bool = False) -> None:
    with state_file_lock():
        on_disk = load_json_map(THREAD_MAP_FILE)
        for thread_id, profile in updates.items():
            owner = on_disk.get(thread_id)
            if preserve_existing and isinstance(owner, str) and owner != profile:
                thread_map[thread_id] = owner
                log(f"history ownership conflict id={thread_id!r} profile={profile} owner={owner}")
            else:
                on_disk[thread_id] = profile
        write_json_atomic(THREAD_MAP_FILE, on_disk)


def load_profile_map() -> None:
    global profile_map
    loaded = load_json_map(PROFILE_MAP_FILE)
    result: dict[str, dict[str, Any]] = {}
    for profile, entry in loaded.items():
        if isinstance(profile, str) and isinstance(entry, dict):
            result[profile] = entry
    profile_map = result


def save_profile_map() -> None:
    save_json_map(PROFILE_MAP_FILE, profile_map)


def profile_map_project_root(profile: str) -> str | None:
    entry = profile_map.get(profile)
    if isinstance(entry, dict) and isinstance(entry.get("projectRoot"), str):
        return entry["projectRoot"]
    return None


def remember_profile_root(profile: str, project_root: str) -> None:
    with state_lock:
        existing = profile_map.get(profile)
        if isinstance(existing, dict) and existing.get("projectRoot") == project_root:
            return
        entry = dict(existing) if isinstance(existing, dict) else {}
        entry["projectRoot"] = project_root
        entry["updatedAt"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        profile_map[profile] = entry
        save_profile_map()
        log(f"mapped profile {profile} -> {project_root}")


def remember_profile_selection(
    profile: str,
    selection: CodexSelection,
    mode: str = "legacy",
    revision: int = 0,
    switch_status: str = "applied",
    error: str = "",
    policy: dict[str, Any] | None = None,
) -> None:
    with state_lock:
        existing = profile_map.get(profile)
        entry = dict(existing) if isinstance(existing, dict) else {}
        entry.update(
            {
                "codexPath": selection.path,
                "codexSource": selection.source,
                "codexVersion": selection.version,
                "codexChannel": selection.channel,
                "configuredCodexMode": mode,
                "desiredRevision": revision,
                "appliedRevision": revision,
                "switchStatus": switch_status,
                "pendingReason": "",
                "lastSwitchError": error,
                "activeAvailable": True,
                "lastStartedAt": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            }
        )
        if policy is not None:
            entry.update(
                {
                    "configuredGlobalCodexMode": policy["globalCodexMode"],
                    "configuredProjectCodexMode": policy["projectCodexMode"],
                    "effectiveCodexMode": policy["codexMode"],
                    "desiredGlobalRevision": policy["globalCodexModeRevision"],
                    "appliedGlobalRevision": policy["globalCodexModeRevision"],
                    "desiredPolicyToken": policy["policyToken"],
                    "appliedPolicyToken": policy["policyToken"],
                }
            )
        profile_map[profile] = entry
        save_profile_map()


def remember_profile_switch_pending(
    profile: str,
    mode: str,
    revision: int,
    reason: str,
    policy: dict[str, Any] | None = None,
) -> None:
    with state_lock:
        existing = profile_map.get(profile)
        entry = dict(existing) if isinstance(existing, dict) else {}
        entry.update(
            {
                "configuredCodexMode": mode,
                "desiredRevision": revision,
                "switchStatus": "pending",
                "pendingReason": reason,
                "lastSwitchError": "",
            }
        )
        if policy is not None:
            entry.update(
                {
                    "configuredGlobalCodexMode": policy["globalCodexMode"],
                    "configuredProjectCodexMode": policy["projectCodexMode"],
                    "effectiveCodexMode": policy["codexMode"],
                    "desiredGlobalRevision": policy["globalCodexModeRevision"],
                    "desiredPolicyToken": policy["policyToken"],
                }
            )
        profile_map[profile] = entry
        save_profile_map()


def remember_profile_switch_failed(
    profile: str,
    desired_mode: str,
    desired_revision: int,
    error: str,
    old_selection: CodexSelection | None,
    old_mode: str,
    old_revision: int,
    active_available: bool,
    desired_policy: dict[str, Any],
    old_policy: dict[str, Any] | None,
) -> None:
    desired_snapshot = complete_policy_snapshot(desired_policy)
    applied_snapshot = complete_policy_snapshot(old_policy or {
        "codexMode": old_mode,
        "codexModeRevision": old_revision,
    })
    with state_lock:
        existing = profile_map.get(profile)
        entry = dict(existing) if isinstance(existing, dict) else {}
        entry.update(
            {
                "configuredCodexMode": old_mode,
                "desiredCodexMode": desired_mode,
                "desiredRevision": desired_revision,
                "appliedRevision": old_revision,
                "switchStatus": "failed",
                "pendingReason": "",
                "lastSwitchError": error,
                "activeAvailable": active_available,
                "configuredGlobalCodexMode": desired_snapshot["globalCodexMode"],
                "configuredProjectCodexMode": desired_snapshot["projectCodexMode"],
                "effectiveCodexMode": desired_snapshot["codexMode"],
                "desiredGlobalRevision": desired_snapshot["globalCodexModeRevision"],
                "appliedGlobalRevision": applied_snapshot["globalCodexModeRevision"],
                "desiredPolicyToken": desired_snapshot["policyToken"],
                "appliedPolicyToken": applied_snapshot["policyToken"],
            }
        )
        if old_selection is not None:
            entry.update(
                {
                    "codexPath": old_selection.path,
                    "codexSource": old_selection.source,
                    "codexVersion": old_selection.version,
                    "codexChannel": old_selection.channel,
                }
            )
        profile_map[profile] = entry
        save_profile_map()


def profile_has_pending_work(profile: str) -> bool:
    with state_lock:
        if any(owner == profile for owner, _method in client_pending.values()):
            return True
        if any(owner == profile for owner, _request_id in server_request_map.values()):
            return True
        return any(owner == profile for owner, _event, _holder in internal_waits.values())


def allocate_profile_for_project_root(project_root: str) -> str:
    global profile_map
    basename = Path(project_root.rstrip("/")).name or "project"
    base_profile = PROJECT_PREFIX + sanitize_profile_part(basename)
    with state_lock:
        with state_file_lock():
            on_disk = load_json_map(PROFILE_MAP_FILE)
            profile_map = {key: value for key, value in on_disk.items() if isinstance(value, dict)}
            equivalents = [
                (entry["projectRoot"] != project_root, profile)
                for profile, entry in profile_map.items()
                if isinstance(entry.get("projectRoot"), str) and same_project_root(project_root, entry["projectRoot"])
            ]
            if equivalents:
                return min(equivalents)[1]
            existing = on_disk.get(base_profile)
            if not isinstance(existing, dict) or existing.get("projectRoot") in (None, project_root):
                profile = base_profile
            else:
                digest = hashlib.sha1(project_root.encode("utf-8")).hexdigest()[:8]
                profile = f"{base_profile}-{digest}"
                collision = on_disk.get(profile)
                if isinstance(collision, dict) and collision.get("projectRoot") != project_root:
                    raise RuntimeError(f"profile hash collision for project root: {project_root}")
            entry = dict(on_disk.get(profile)) if isinstance(on_disk.get(profile), dict) else {}
            entry["projectRoot"] = project_root
            entry["updatedAt"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
            on_disk[profile] = entry
            write_json_atomic(PROFILE_MAP_FILE, on_disk)
            profile_map = {key: value for key, value in on_disk.items() if isinstance(value, dict)}
            log(f"mapped profile {profile} -> {project_root}")
            return profile


def profile_for_cwd(cwd: str) -> tuple[str, str | None]:
    policy = read_project_policy()
    project_root = registered_root_for_cwd(cwd, policy)
    if project_root is None:
        return CONTROL_PROFILE, None
    check_project_policy_aliases(project_root, policy)
    profile = allocate_profile_for_project_root(project_root)
    return profile, profile_map_project_root(profile) or project_root


def known_project_profiles() -> list[tuple[str, str | None]]:
    with state_lock:
        roots = {profile: profile_map_project_root(profile) for profile in sorted(profile_map)}
        for name, upstream in profiles.items():
            if upstream.project_root:
                roots.setdefault(name, upstream.project_root)
    policy = read_project_policy()
    return [(CONTROL_PROFILE, None)] + [
        (name, root) for name, root in roots.items()
        if name != CONTROL_PROFILE and (not root or project_policy_for(root, policy)["listEnabled"])
    ]


def remember_thread(profile: str, thread_id: Any) -> None:
    if not isinstance(thread_id, str) or not thread_id:
        return
    with state_lock:
        if thread_map.get(thread_id) != profile:
            thread_map[thread_id] = profile
            save_thread_map({thread_id: profile})
            log(f"mapped thread {thread_id} -> {profile}")


def extract_thread_ids_from_result(result: Any) -> list[str]:
    ids: list[str] = []
    if not isinstance(result, dict):
        return ids
    thread = result.get("thread")
    if isinstance(thread, dict) and isinstance(thread.get("id"), str):
        ids.append(thread["id"])
    for key in ("threadId", "reviewThreadId"):
        value = result.get(key)
        if isinstance(value, str):
            ids.append(value)
    return ids


def update_thread_mapping_from_message(profile: str, message: JSON, method_hint: str | None = None) -> None:
    method = method_hint or message.get("method")
    if method == "thread/list":
        result = message.get("result")
        if isinstance(result, dict) and isinstance(result.get("data"), list):
            remember_list_page(profile, [item for item in result["data"] if isinstance(item, dict)])
    if "result" in message:
        for thread_id in extract_thread_ids_from_result(message.get("result")):
            remember_thread(profile, thread_id)
    params = message.get("params")
    if isinstance(params, dict):
        thread = params.get("thread")
        if isinstance(thread, dict):
            remember_thread(profile, thread.get("id"))
        for key in ("threadId", "reviewThreadId"):
            remember_thread(profile, params.get(key))
    if method in {"thread/started", "thread/nameUpdated", "thread/statusChanged"}:
        params = message.get("params")
        if isinstance(params, dict) and isinstance(params.get("thread"), dict):
            remember_thread(profile, params["thread"].get("id"))


def next_internal_id(prefix: str) -> str:
    global internal_counter
    with state_lock:
        internal_counter += 1
        return f"__codex_router_{prefix}_{internal_counter}"


def append_log_bytes(path: Path, label: str, data: bytes | None) -> None:
    if not data:
        return
    with log_lock:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        rotate_log(path)
        with path.open("ab") as f:
            f.write(f"\n[codex-router] {label}\n".encode("utf-8"))
            f.write(data)
            if not data.endswith(b"\n"):
                f.write(b"\n")
        path.chmod(0o600)


def run_env_command(args: list[str], env: dict[str, str], stderr_path: Path) -> None:
    try:
        result = subprocess.run(
            args,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=ENV_TIMEOUT_SECS,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        append_log_bytes(stderr_path, "codex_env timeout", exc.output)
        raise RuntimeError(f"codex_env.sh timed out after {ENV_TIMEOUT_SECS:g}s") from exc
    append_log_bytes(stderr_path, "codex_env output", result.stdout)
    if result.returncode != 0:
        raise RuntimeError(f"codex_env.sh command failed with exit code {result.returncode}: {' '.join(args[2:])}")


def parse_export_line(line: str) -> tuple[str, str]:
    try:
        parts = shlex.split(line, posix=True)
    except ValueError as exc:
        raise RuntimeError(f"codex_env.sh print-env produced invalid export line: {line}") from exc
    if len(parts) != 2 or parts[0] != "export" or "=" not in parts[1]:
        raise RuntimeError(f"codex_env.sh print-env produced invalid export line: {line}")
    key, value = parts[1].split("=", 1)
    if key not in ENV_EXPORT_ALLOWLIST:
        raise RuntimeError(f"codex_env.sh print-env produced unsupported export key: {key}")
    return key, value


def capture_env_exports(args: list[str], env: dict[str, str], stderr_path: Path) -> dict[str, str]:
    try:
        result = subprocess.run(
            args,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=ENV_TIMEOUT_SECS,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        append_log_bytes(stderr_path, "codex_env print-env timeout stdout", exc.output)
        append_log_bytes(stderr_path, "codex_env print-env timeout stderr", exc.stderr)
        raise RuntimeError(f"codex_env.sh print-env timed out after {ENV_TIMEOUT_SECS:g}s") from exc
    append_log_bytes(stderr_path, "codex_env print-env stderr", result.stderr)
    if result.returncode != 0:
        append_log_bytes(stderr_path, "codex_env print-env stdout", result.stdout)
        raise RuntimeError(f"codex_env.sh print-env failed with exit code {result.returncode}")

    exports: dict[str, str] = {}
    text = result.stdout.decode("utf-8", errors="replace")
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        key, value = parse_export_line(line)
        exports[key] = value
    return exports


def apply_project_env(project_root: str, env: dict[str, str], stderr_path: Path) -> None:
    env_script = Path(project_root) / "codex_env.sh"
    if not env_script.exists() and not env_script.is_symlink():
        return
    if not project_policy_for(project_root)["allowEnvHook"]:
        raise RuntimeError(f"codex_env.sh is not authorized for project root: {project_root}")
    if not env_script.is_file():
        raise RuntimeError(f"codex_env.sh is not a regular file: {env_script}")
    with project_hook_lock(project_root):
        run_env_command(["sh", str(env_script), "check"], env, stderr_path)
        run_env_command(["sh", str(env_script), "prepare", "--no-update"], env, stderr_path)
        env.update(capture_env_exports(["sh", str(env_script), "print-env"], env, stderr_path))


class Upstream:
    def __init__(self, profile: str, project_root: str | None, app_args: list[str]):
        self.profile = profile
        self.project_root = project_root
        self.app_args = app_args
        self.profile_dir = RUNTIME_ROOT / profile
        self.home_dir = self.profile_dir / "home"
        self.sqlite_dir = self.profile_dir / "sqlite"
        self.router_dir = self.profile_dir / "router"
        self.proc: subprocess.Popen[bytes] | None = None
        self.reader: Any | None = None
        self.write_lock = threading.Lock()
        self.start_lock = threading.RLock()
        self.initialized = False
        self.selection: CodexSelection | None = None
        self.ever_started = False
        self.configured_mode = "legacy"
        self.applied_revision = -1
        self.applied_policy_token = ""
        self.applied_policy: dict[str, Any] | None = None
        self.switch_lock = threading.RLock()

    def ensure(self) -> None:
        if not ENSURE_PROFILE.is_file():
            raise RuntimeError(f"ensure-profile.sh not found: {ENSURE_PROFILE}")
        cmd = ["sh", str(ENSURE_PROFILE), self.profile]
        subprocess.run(cmd, stdin=subprocess.DEVNULL, check=True)
        self.router_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.router_dir.chmod(0o700)

    def child_args(self, selection: CodexSelection) -> list[str]:
        child_args = [selection.path]
        app_server_seen = False
        skip_next = False
        for arg in self.app_args:
            if skip_next:
                skip_next = False
                continue
            if arg == "app-server":
                if app_server_seen:
                    raise RuntimeError("duplicate app-server argument")
                app_server_seen = True
                child_args.append(arg)
                continue
            if arg == "--listen":
                skip_next = True
                continue
            if arg.startswith("--listen="):
                continue
            if arg == "--stdio":
                continue
            child_args.append(arg)
        if not app_server_seen:
            raise RuntimeError("app-server argument is missing")
        if skip_next:
            raise RuntimeError("--listen requires a value")
        return child_args

    def app_server_env(self, stderr_path: Path) -> dict[str, str]:
        env = os.environ.copy()
        env["CODEX_HOME"] = str(self.home_dir)
        env["CODEX_SQLITE_HOME"] = str(self.sqlite_dir)
        env["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"] = "Codex Desktop"

        if not self.project_root:
            return env
        apply_project_env(self.project_root, env, stderr_path)
        if (Path(self.project_root) / "codex_env.sh").exists():
            log(f"applied codex_env.sh for {self.profile} project_root={self.project_root}")
        return env

    def start(
        self,
        forced_selection: CodexSelection | None = None,
        forced_mode: str | None = None,
        forced_revision: int | None = None,
        forced_policy: dict[str, Any] | None = None,
    ) -> None:
        with self.start_lock:
            if self.proc and self.proc.poll() is None and self.reader is not None:
                if self.profile != CONTROL_PROFILE and not self.initialized:
                    self.initialize_if_needed()
                return
            restarting = self.ever_started
            self.initialized = False
            self.selection = None
            self.ensure()
            stderr_path = self.router_dir / "app-server.stderr.log"
            with log_lock:
                rotate_log(stderr_path)
            env = self.app_server_env(stderr_path)
            policy = complete_policy_snapshot(forced_policy or (
                project_policy_for(self.project_root) if self.project_root else {
                    "codexMode": "legacy",
                    "codexModeRevision": 0,
                }
            ))
            mode = forced_mode if forced_mode is not None else str(policy["codexMode"])
            revision = forced_revision if forced_revision is not None else int(policy["codexModeRevision"])
            selection = forced_selection or resolve_upstream_codex(self.project_root, env, policy)
            child_args = self.child_args(selection)

            with stderr_path.open("ab") as stderr:
                self.proc = subprocess.Popen(child_args, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr)
            stderr_path.chmod(0o600)
            if self.proc.stdin is None or self.proc.stdout is None:
                raise RuntimeError(f"failed to open stdio pipes for {self.profile}")
            self.selection = selection
            self.configured_mode = mode
            self.applied_revision = revision
            self.applied_policy_token = str(policy.get("policyToken", ""))
            self.applied_policy = dict(policy) if self.project_root else None
            self.ever_started = True
            remember_profile_selection(
                self.profile,
                selection,
                self.configured_mode,
                self.applied_revision,
                policy=policy if self.project_root else None,
            )
            self.reader = self.proc.stdout
            threading.Thread(target=self.reader_loop, daemon=True).start()
            log(
                f"started upstream {self.profile} pid={self.proc.pid} "
                f"codex_source={selection.source} codex_path={selection.path} "
                f"codex_version={selection.version!r} codex_channel={selection.channel} project_root={self.project_root or ''}"
            )
            if self.profile != CONTROL_PROFILE or restarting:
                try:
                    self.initialize_if_needed()
                except Exception:
                    self.stop()
                    raise

    def ensure_policy_current(self) -> None:
        if not self.project_root:
            return
        policy = complete_policy_snapshot(project_policy_for(self.project_root))
        mode = str(policy["codexMode"])
        revision = int(policy["codexModeRevision"])
        token = str(policy["policyToken"])
        if token == self.applied_policy_token:
            return
        if profile_has_pending_work(self.profile):
            remember_profile_switch_pending(self.profile, mode, revision, "profile-busy", policy)
            return
        with self.switch_lock:
            policy = complete_policy_snapshot(project_policy_for(self.project_root))
            mode = str(policy["codexMode"])
            revision = int(policy["codexModeRevision"])
            token = str(policy["policyToken"])
            if token == self.applied_policy_token:
                return
            if profile_has_pending_work(self.profile):
                remember_profile_switch_pending(self.profile, mode, revision, "profile-busy", policy)
                return
            old_selection = self.selection
            old_mode = self.configured_mode
            old_revision = self.applied_revision
            old_policy = dict(self.applied_policy) if self.applied_policy is not None else None
            stderr_path = self.router_dir / "app-server.stderr.log"
            env = self.app_server_env(stderr_path)
            target = resolve_upstream_codex(self.project_root, env, policy)
            if old_selection and target.path == old_selection.path and target.version == old_selection.version:
                self.selection = target
                self.configured_mode = mode
                self.applied_revision = revision
                self.applied_policy_token = token
                self.applied_policy = dict(policy)
                remember_profile_selection(self.profile, target, mode, revision, policy=policy)
                return
            try:
                self.stop()
                self.start(target, mode, revision, policy)
            except Exception as switch_error:
                restore_error = ""
                active_available = False
                self.configured_mode = old_mode
                self.applied_revision = old_revision
                if old_selection is not None:
                    try:
                        self.stop()
                        self.start(old_selection, old_mode, old_revision, old_policy)
                        active_available = True
                    except Exception as exc:
                        restore_error = f"; restore failed: {exc}"
                detail = f"Codex switch failed: {switch_error}{restore_error}"
                remember_profile_switch_failed(
                    self.profile,
                    mode,
                    revision,
                    detail,
                    old_selection,
                    old_mode,
                    old_revision,
                    active_available,
                    policy,
                    old_policy,
                )
                raise RuntimeError(detail) from switch_error

    def initialize_if_needed(self) -> None:
        global initial_initialize, initial_initialized
        if self.initialized:
            return
        if initial_initialize is None:
            raise RuntimeError(f"cannot initialize {self.profile}: Desktop initialize request was not captured")
        init = json.loads(json.dumps(initial_initialize))
        init_id = next_internal_id("init")
        init["id"] = init_id
        event = threading.Event()
        holder: dict[str, Any] = {}
        with state_lock:
            internal_waits[init_id] = (self.profile, event, holder)
        self.send(init)
        if not event.wait(REQUEST_TIMEOUT_SECS):
            with state_lock:
                internal_waits.pop(init_id, None)
            raise RuntimeError(f"initialize timed out for {self.profile}")
        response = holder.get("message", {})
        if "error" in response:
            raise RuntimeError(f"initialize failed for {self.profile}: {response['error']}")
        self.initialized = True
        if initial_initialized is not None:
            self.send(json.loads(json.dumps(initial_initialized)))

    def send(self, message: JSON) -> None:
        self.start() if self.proc is None or self.proc.poll() is not None else None
        data = encode_json_line(message)
        with self.write_lock:
            assert self.proc is not None and self.proc.stdin is not None
            self.proc.stdin.write(data)
            self.proc.stdin.flush()

    def request_sync(self, method: str, params: Any) -> JSON:
        req_id = next_internal_id("req")
        event = threading.Event()
        holder: dict[str, Any] = {}
        with state_lock:
            internal_waits[req_id] = (self.profile, event, holder)
        self.send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        if not event.wait(REQUEST_TIMEOUT_SECS):
            with state_lock:
                internal_waits.pop(req_id, None)
            return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32000, "message": f"router timeout from {self.profile}"}}
        return holder.get("message", {})

    def request_sync_with_timeout(self, method: str, params: Any, timeout: float) -> JSON:
        req_id = next_internal_id("req")
        event = threading.Event()
        holder: dict[str, Any] = {}
        with state_lock:
            internal_waits[req_id] = (self.profile, event, holder)
        self.send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        if not event.wait(max(0.001, timeout)):
            with state_lock:
                internal_waits.pop(req_id, None)
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32000, "message": f"router timeout from {self.profile}"},
            }
        return holder.get("message", {})

    def stop(self) -> None:
        proc = self.proc
        reader = self.reader
        self.proc = None
        self.reader = None
        self.initialized = False
        if proc is None:
            return
        try:
            if proc.stdin is not None:
                proc.stdin.close()
        except OSError:
            pass
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    log(f"upstream {self.profile} did not exit after kill pid={proc.pid}")
        if reader is not None:
            try:
                reader.close()
            except OSError:
                pass

    def reader_loop(self) -> None:
        assert self.reader is not None
        while True:
            try:
                message, _ = read_message(self.reader)
            except Exception as exc:
                log(f"upstream {self.profile} read error: {exc}")
                return
            if message is None:
                log(f"upstream {self.profile} closed")
                self.initialized = False
                return
            handle_upstream_message(self.profile, message)


def get_upstream(profile: str, project_root: str | None, app_args: list[str]) -> Upstream:
    with state_lock:
        if project_root:
            remember_profile_root(profile, project_root)
        upstream = profiles.get(profile)
        if upstream is None:
            upstream = Upstream(profile, project_root or profile_map_project_root(profile), app_args)
            profiles[profile] = upstream
        elif project_root and upstream.project_root is None:
            upstream.project_root = project_root
    upstream.start()
    return upstream


def require_existing_profile(profile: str) -> None:
    if profile != CONTROL_PROFILE:
        directory = RUNTIME_ROOT / profile
        if not (directory / "home").is_dir() or not (directory / "sqlite").is_dir():
            raise RuntimeError(f"history profile {profile} is missing from {directory}")


def route_from_cwd(cwd: str | None) -> tuple[str, str | None]:
    if not cwd:
        return CONTROL_PROFILE, None
    return profile_for_cwd(cwd)


def history_cwd_aliases(cwd: str) -> list[str]:
    normalized = normalize_dir(cwd)
    path = Path(normalized)
    aliases = {cwd: None, normalized: None}
    if not re.match(r"^/mnt/[a-z]/", normalized):
        return list(aliases)
    ancestors = {str(parent).casefold(): parent for parent in (path, *path.parents)}
    ancestor_names = {parent.name.casefold() for parent in ancestors.values()}
    with state_lock:
        candidates = {
            root for entry in profile_map.values()
            if isinstance(root := entry.get("projectRoot"), str)
        }
    for root in sorted(candidates):
        if root.replace("\\", "/").rstrip("/").rsplit("/", 1)[-1].casefold() not in ancestor_names:
            continue
        canonical = to_wsl_path(root)
        ancestor = ancestors.get(canonical.casefold())
        if ancestor is not None and same_project_root(str(ancestor), canonical):
            relative = path.relative_to(ancestor)
            aliases[str(Path(canonical) / relative)] = None
            if root != canonical:
                separator = "\\" if "\\" in root else "/"
                stored_alias = separator.join((root.rstrip("/\\"), *relative.parts))
                aliases[stored_alias] = None
    return list(aliases)


def normalize_history_cwds(threads: list[JSON]) -> list[JSON]:
    if DESKTOP_ENTRY != "wsl-login":
        return threads
    canonical: dict[str, str] = {}
    normalized = []
    for thread in threads:
        cwd = thread.get("cwd")
        if isinstance(cwd, str):
            if cwd not in canonical:
                canonical[cwd] = history_display_cwd(cwd)
            if canonical[cwd] != cwd:
                thread = {**thread, "cwd": canonical[cwd]}
        normalized.append(thread)
    return normalized


def history_display_cwd(cwd: str) -> str:
    aliases = history_cwd_aliases(cwd)
    if len(aliases) == 1:
        return cwd
    # The case difference can be in the project root above a shared subdirectory.
    paths = [Path(alias) for alias in aliases if alias.startswith("/mnt/")]
    if not paths:
        return cwd
    varying = [i for i, parts in enumerate(zip(*(path.parts for path in paths))) if len(set(parts)) > 1]
    for path in paths:
        try:
            if all(path.parts[i] in os.listdir(Path(*path.parts[:i])) for i in varying):
                return str(path)
        except OSError:
            continue
    return cwd


def route_for_message(message: JSON) -> tuple[str, str | None]:
    method = message.get("method")
    params = message.get("params") if isinstance(message.get("params"), dict) else {}
    if method == "initialize":
        return CONTROL_PROFILE, None
    if isinstance(params, dict):
        thread_id = params.get("threadId")
        if isinstance(thread_id, str):
            with state_lock:
                mapped = thread_map.get(thread_id)
                mapped_root = profile_map_project_root(mapped) if mapped else None
            if mapped:
                if mapped_root is None and mapped.startswith(PROJECT_PREFIX):
                    raise RuntimeError(f"profile {mapped} has no project root mapping")
                require_existing_profile(mapped)
                return mapped, mapped_root
        cwd = params.get("cwd")
        if isinstance(cwd, str) and cwd:
            return route_from_cwd(cwd)
        cwds = params.get("cwds")
        if isinstance(cwds, list) and len(cwds) == 1 and isinstance(cwds[0], str):
            return route_from_cwd(cwds[0])
    return CONTROL_PROFILE, None


def log_model_page(profile: str, message: JSON) -> None:
    owner = "control" if profile == CONTROL_PROFILE else "project"
    prefix = f"model/list owner={owner}"
    if "error" in message:
        log(f"{prefix} upstream_error")
        return
    result = message.get("result")
    if not isinstance(result, dict) or not isinstance(result.get("data"), list):
        log(f"{prefix} invalid_shape")
        return
    items = result["data"]
    flags = [item.get("hidden") for item in items if isinstance(item, dict)]
    visible = sum(flag is False for flag in flags)
    hidden = sum(flag is True for flag in flags)
    cursor = result.get("nextCursor")
    more = isinstance(cursor, str) and bool(cursor)
    log(f"{prefix} total={len(items)} visible={visible} hidden={hidden} "
        f"unknown={len(items) - visible - hidden} more={more}")


def handle_upstream_message(profile: str, message: JSON) -> None:
    if "id" in message and "method" not in message:
        key = id_key(message.get("id"))
        raw_id = message.get("id")
        with state_lock:
            wait = internal_waits.pop(str(raw_id), None) if isinstance(raw_id, str) else None
            pending = client_pending.pop(key, None)
        if wait:
            wait[2]["message"] = message
            wait[1].set()
            return
        if pending:
            _, method = pending
            if MODEL_DIAGNOSTICS and method == "model/list":
                log_model_page(profile, message)
            update_thread_mapping_from_message(profile, message, method)
            result = message.get("result")
            if method == "thread/list" and isinstance(result, dict) and isinstance(result.get("data"), list):
                result["data"] = normalize_history_cwds(result["data"])
            elif method in {"thread/read", "thread/resume"} and isinstance(result, dict):
                thread = result.get("thread")
                if isinstance(thread, dict):
                    result["thread"] = normalize_history_cwds([thread])[0]
        write_stdout(message)
        return

    if "id" in message and "method" in message:
        original_id = message.get("id")
        rewritten = base64.urlsafe_b64encode(json.dumps([profile, original_id], separators=(",", ":")).encode("utf-8")).decode("ascii")
        with state_lock:
            server_request_map[id_key(rewritten)] = (profile, original_id)
        forwarded = dict(message)
        forwarded["id"] = rewritten
        write_stdout(forwarded)
        return

    update_thread_mapping_from_message(profile, message)
    write_stdout(message)


def handle_client_response(message: JSON, app_args: list[str]) -> None:
    key = id_key(message.get("id"))
    with state_lock:
        target = server_request_map.pop(key, None)
    if not target:
        log(f"dropping unmatched client response id={message.get('id')!r}")
        return
    profile, original_id = target
    upstream = get_upstream(profile, profile_map_project_root(profile), app_args)
    forwarded = dict(message)
    forwarded["id"] = original_id
    upstream.send(forwarded)


def list_params_fingerprint(params: JSON) -> str:
    normalized = dict(params)
    normalized.pop("cursor", None)
    normalized.pop("limit", None)
    normalized["sortKey"] = normalized.get("sortKey") or "created_at"
    normalized["sortDirection"] = normalized.get("sortDirection") or "desc"
    encoded = json.dumps(normalized, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()


def prune_list_cursors(now: float) -> None:
    with state_lock:
        expired = [token for token, value in list_cursors.items() if value.get("expiresAt", 0) <= now]
        for token in expired:
            list_cursors.pop(token, None)
        if len(list_cursors) > 256:
            oldest = sorted(list_cursors, key=lambda token: list_cursors[token].get("expiresAt", 0))
            for token in oldest[: len(list_cursors) - 256]:
                list_cursors.pop(token, None)


def clone_list_state(value: JSON) -> JSON:
    profiles_value = value.get("profiles")
    if not isinstance(profiles_value, list):
        raise RuntimeError("thread/list cursor state is invalid")
    profiles_copy: list[JSON] = []
    for entry in profiles_value:
        if not isinstance(entry, dict) or not isinstance(entry.get("profile"), str):
            raise RuntimeError("thread/list cursor profile state is invalid")
        profiles_copy.append(
            {
                "profile": entry["profile"],
                "root": entry.get("root"),
                "buffer": list(entry.get("buffer", [])),
                "index": entry.get("index", 0),
                "nextCursor": entry.get("nextCursor"),
                "started": entry.get("started") is True,
                "exhausted": entry.get("exhausted") is True,
                "recencyFallback": entry.get("recencyFallback") is True,
                "seenCursors": set(entry.get("seenCursors", set())),
            }
        )
    return {"profiles": profiles_copy}


def make_list_cursor(cursor_state: JSON, fingerprint: str) -> str:
    token = "r1." + secrets.token_urlsafe(24)
    now = time.monotonic()
    prune_list_cursors(now)
    with state_lock:
        list_cursors[token] = {
            "state": clone_list_state(cursor_state),
            "fingerprint": fingerprint,
            "expiresAt": now + CURSOR_TTL_SECS,
        }
    return token


def list_state_from_cursor(cursor: str, params: JSON) -> JSON:
    now = time.monotonic()
    prune_list_cursors(now)
    with state_lock:
        value = list_cursors.get(cursor)
    if not isinstance(value, dict):
        raise RuntimeError("thread/list cursor is invalid or expired")
    fingerprint = list_params_fingerprint(params)
    if value.get("fingerprint") != fingerprint:
        raise RuntimeError("thread/list cursor does not match the requested filters or sort")
    state = value.get("state")
    if not isinstance(state, dict):
        raise RuntimeError("thread/list cursor state is invalid")
    return clone_list_state(state)


def fetch_profile_page(
    profile_state: JSON,
    params: JSON,
    app_args: list[str],
    deadline: float,
) -> tuple[list[dict[str, Any]], str | None]:
    profile = profile_state["profile"]
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise RuntimeError(f"thread/list overall deadline exceeded for {profile}")
    require_existing_profile(profile)
    upstream = get_upstream(profile, profile_state.get("root"), app_args)
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise RuntimeError(f"thread/list overall deadline exceeded for {profile}")
    response = request_profile_list_page(upstream, profile_state, params, remaining)
    if "error" in response:
        error = response["error"]
        if params.get("sortKey") == "recency_at" and not profile_state.get("recencyFallback") and is_recency_sort_unsupported(error):
            profile_state["recencyFallback"] = True
            log(f"thread/list recency_at unsupported for {profile}; retrying with updated_at")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise RuntimeError(f"thread/list overall deadline exceeded for {profile}")
            response = request_profile_list_page(upstream, profile_state, params, remaining)
        if "error" in response:
            raise RuntimeError(f"thread/list failed for {profile}: {response['error']}")
    response_result = response.get("result")
    if not isinstance(response_result, dict) or not isinstance(response_result.get("data"), list):
        raise RuntimeError(f"thread/list returned an invalid result for {profile}")
    data = [thread for thread in response_result["data"] if isinstance(thread, dict)]
    if params.get("sortKey") == "recency_at" and profile_state.get("recencyFallback"):
        data = normalize_recency_fallback_threads(data)
    data = normalize_history_cwds(data)
    next_cursor = response_result.get("nextCursor")
    if next_cursor is not None and (not isinstance(next_cursor, str) or not next_cursor):
        raise RuntimeError(f"thread/list returned an invalid cursor for {profile}")
    seen_cursors = profile_state.get("seenCursors")
    if next_cursor is not None and isinstance(seen_cursors, set) and next_cursor in seen_cursors:
        raise RuntimeError(f"thread/list returned a repeated cursor for {profile}")
    return data, next_cursor


def request_profile_list_page(upstream: Upstream, profile_state: JSON, params: JSON, remaining: float) -> JSON:
    upstream_params = dict(params)
    cwd_filter = upstream_params.get("cwd")
    paths = [cwd_filter] if isinstance(cwd_filter, str) else cwd_filter
    if isinstance(paths, list) and all(isinstance(path, str) for path in paths):
        aliases = list(dict.fromkeys(alias for path in paths for alias in history_cwd_aliases(path)))
        if aliases != paths:
            upstream_params["cwd"] = aliases
    if upstream_params.get("sortKey") == "recency_at" and profile_state.get("recencyFallback"):
        upstream_params["sortKey"] = "updated_at"
    upstream_params["cursor"] = profile_state.get("nextCursor") if profile_state.get("started") else None
    upstream_params["limit"] = LIST_PAGE_SIZE
    return upstream.request_sync_with_timeout("thread/list", upstream_params, min(remaining, REQUEST_TIMEOUT_SECS))


def is_recency_sort_unsupported(error: Any) -> bool:
    if not isinstance(error, dict):
        return False
    message = error.get("message")
    return isinstance(message, str) and "recency_at" in message and "unknown variant" in message


def normalize_recency_fallback_threads(data: list[dict[str, Any]]) -> list[dict[str, Any]]:
    normalized: list[dict[str, Any]] = []
    for thread in data:
        if isinstance(thread.get("recencyAt"), (int, float)):
            normalized.append(thread)
            continue
        copy = dict(thread)
        fallback = copy.get("updatedAt")
        if not isinstance(fallback, (int, float)):
            fallback = copy.get("createdAt")
        if isinstance(fallback, (int, float)):
            copy["recencyAt"] = fallback
        normalized.append(copy)
    return normalized


def thread_sort_value(thread: JSON, sort_key: str) -> tuple[int | float, str]:
    field = {"created_at": "createdAt", "updated_at": "updatedAt", "recency_at": "recencyAt"}[sort_key]
    value = thread.get(field)
    if not isinstance(value, (int, float)):
        value = 0
    thread_id = thread.get("id") if isinstance(thread.get("id"), str) else ""
    return value, thread_id


def initial_list_state(params: JSON) -> JSON:
    cwd_filter = params.get("cwd") if isinstance(params, dict) else None
    target_profiles: list[tuple[str, str | None]] = []
    if isinstance(cwd_filter, str) and cwd_filter:
        cwd_filter = [cwd_filter]
    if isinstance(cwd_filter, list) and cwd_filter:
        seen = set()
        for cwd in cwd_filter:
            if isinstance(cwd, str) and cwd:
                for profile, root in history_profiles_for_cwd(cwd):
                    if profile not in seen:
                        target_profiles.append((profile, root))
                        seen.add(profile)
    else:
        target_profiles = known_project_profiles()

    return {
        "profiles": [
            {
                "profile": profile,
                "root": root,
                "buffer": [],
                "index": 0,
                "nextCursor": None,
                "started": False,
                "exhausted": False,
                "recencyFallback": False,
                "seenCursors": set(),
            }
            for profile, root in target_profiles
        ]
    }


def history_profiles_for_cwd(cwd: str) -> list[tuple[str, str | None]]:
    normalized = normalize_dir(cwd)
    git_root = git_root_for(normalized)
    with state_lock:
        candidates = [
            (profile, project_root) for profile, entry in profile_map.items()
            if isinstance(project_root := entry.get("projectRoot"), str)
        ]
    path = Path(normalized)
    roots = [normalize_dir(git_root)] if git_root else [str(parent) for parent in (path, *path.parents)]
    for root in roots:
        matches = [(profile, candidate) for profile, candidate in candidates if same_project_root(root, candidate)]
        if matches:
            return sorted(matches)
    return [(CONTROL_PROFILE, None)]


def remember_list_page(profile: str, items: list[dict[str, Any]]) -> None:
    observed = {}
    with state_lock:
        for thread in items:
            thread_id = thread.get("id")
            if isinstance(thread_id, str) and thread_id and thread_id not in thread_map:
                thread_map[thread_id] = profile
                observed[thread_id] = profile
            elif isinstance(thread_id, str) and thread_map.get(thread_id) not in (None, profile):
                log(f"history ownership conflict id={thread_id!r} profile={profile} owner={thread_map[thread_id]}")
        if observed:
            save_thread_map(observed, preserve_existing=True)


def fill_list_heads(cursor_state: JSON, params: JSON, app_args: list[str], deadline: float) -> None:
    profiles_value = cursor_state["profiles"]
    while True:
        pending = [
            entry
            for entry in profiles_value
            if not entry["exhausted"] and entry["index"] >= len(entry["buffer"])
        ]
        if not pending:
            return
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            names = ",".join(sorted(entry["profile"] for entry in pending))
            raise RuntimeError(f"thread/list overall deadline exceeded; pending profiles: {names}")
        executor = concurrent.futures.ThreadPoolExecutor(max_workers=min(LIST_WORKERS, len(pending)))
        futures = {
            executor.submit(fetch_profile_page, entry, params, app_args, deadline): entry
            for entry in pending
        }
        try:
            for future in concurrent.futures.as_completed(futures, timeout=remaining):
                entry = futures[future]
                data, next_cursor = future.result()
                entry["buffer"] = data
                entry["index"] = 0
                entry["started"] = True
                entry["nextCursor"] = next_cursor
                if next_cursor is not None:
                    entry["seenCursors"].add(next_cursor)
                entry["exhausted"] = next_cursor is None
                remember_list_page(entry["profile"], data)
        except concurrent.futures.TimeoutError as exc:
            names = ",".join(sorted(futures[future]["profile"] for future in futures if not future.done()))
            raise RuntimeError(f"thread/list overall deadline exceeded; pending profiles: {names}") from exc
        finally:
            for future in futures:
                future.cancel()
            executor.shutdown(wait=False, cancel_futures=True)


def build_list_page(cursor_state: JSON, params: JSON, app_args: list[str], limit: int) -> tuple[list[dict[str, Any]], bool]:
    sort_key = params.get("sortKey") or "created_at"
    if sort_key not in {"created_at", "updated_at", "recency_at", "section_position"}:
        raise RuntimeError(f"unsupported thread/list sortKey: {sort_key}")
    sort_direction = params.get("sortDirection") or "desc"
    if sort_direction not in {"asc", "desc"}:
        raise RuntimeError(f"unsupported thread/list sortDirection: {sort_direction}")
    section_sort = sort_key == "section_position"
    if section_sort:
        section_id = params.get("sectionId")
        if not isinstance(section_id, str) or not section_id:
            raise RuntimeError("section-position sorting requires a non-empty sectionId")
    deadline = time.monotonic() + LIST_TIMEOUT_SECS
    page: list[dict[str, Any]] = []
    while len(page) < limit:
        fill_list_heads(cursor_state, params, app_args, deadline)
        candidates = [
            entry for entry in cursor_state["profiles"] if entry["index"] < len(entry["buffer"])
        ]
        if not candidates:
            break
        if section_sort:
            # Section positions are local to each profile; preserve each upstream order.
            key = lambda entry: entry["profile"]
        else:
            key = lambda entry: (*thread_sort_value(entry["buffer"][entry["index"]], sort_key), entry["profile"])
        selected = max(candidates, key=key) if sort_direction == "desc" else min(candidates, key=key)
        page.append(selected["buffer"][selected["index"]])
        selected["index"] += 1
    has_more = any(
        entry["index"] < len(entry["buffer"]) or not entry["exhausted"]
        for entry in cursor_state["profiles"]
    )
    return page, has_more


def handle_thread_list(message: JSON, app_args: list[str]) -> None:
    msg_id = message.get("id")
    params = message.get("params") if isinstance(message.get("params"), dict) else {}
    limit = params.get("limit", LIST_PAGE_SIZE)
    if not isinstance(limit, int) or isinstance(limit, bool) or limit <= 0:
        raise RuntimeError("thread/list limit must be a positive integer")
    if limit > LIST_MAX_LIMIT:
        raise RuntimeError(f"thread/list limit exceeds router maximum: {LIST_MAX_LIMIT}")
    cursor = params.get("cursor")
    if cursor is not None:
        if not isinstance(cursor, str) or not cursor.startswith("r1."):
            raise RuntimeError("thread/list cursor is invalid")
        cursor_state = list_state_from_cursor(cursor, params)
    else:
        cursor_state = initial_list_state(params)
    page, has_more = build_list_page(cursor_state, params, app_args, limit)
    fingerprint = list_params_fingerprint(params)
    next_cursor = make_list_cursor(cursor_state, fingerprint) if has_more else None
    write_stdout(
        {
            "jsonrpc": "2.0",
            "id": msg_id,
            "result": {"data": page, "nextCursor": next_cursor, "backwardsCursor": None},
        }
    )


def forward_client_message(message: JSON, app_args: list[str]) -> None:
    global initial_initialize, initial_initialized
    if "id" in message and "method" not in message:
        handle_client_response(message, app_args)
        return

    method = message.get("method")
    if method == "initialize":
        initial_initialize = json.loads(json.dumps(message))
    elif method == "initialized":
        initial_initialized = json.loads(json.dumps(message))

    if method == "thread/list" and "id" in message:
        params = message.get("params")
        params = params if isinstance(params, dict) else {}
        cwd = params.get("cwd")
        if isinstance(cwd, list) and len(cwd) == 1:
            cwd = cwd[0]
        cursor = params.get("cursor")
        if (isinstance(cursor, str) and cursor.startswith("r1.")) or not (isinstance(cwd, str) and cwd):
            handle_thread_list(message, app_args)
            return
        sources = history_profiles_for_cwd(cwd)
        if cursor is None and len(sources) > 1:
            handle_thread_list(message, app_args)
            return
        profile, project_root = sources[0]
        require_existing_profile(profile)
    else:
        profile, project_root = route_for_message(message)
    upstream = get_upstream(profile, project_root, app_args)
    upstream.ensure_policy_current()
    if "id" in message:
        with state_lock:
            client_pending[id_key(message.get("id"))] = (profile, str(method))
    upstream.send(message)


def shutdown_upstreams(reason: str) -> None:
    global shutdown_started
    with state_lock:
        if shutdown_started:
            return
        shutdown_started = True
        active = list(profiles.values())
        waits = list(internal_waits.values())
        internal_waits.clear()
    log(f"router shutdown reason={reason} upstreams={len(active)}")
    for _profile, event, holder in waits:
        holder["message"] = {
            "jsonrpc": "2.0",
            "error": {"code": -32000, "message": f"router shutting down: {reason}"},
        }
        event.set()
    for upstream in active:
        try:
            upstream.stop()
        except Exception as exc:
            log(f"failed to stop upstream {upstream.profile}: {exc}")


def run_cli_mode(argv: list[str]) -> int:
    if len(argv) < 2 or argv[0] != "--cli-cwd":
        raise RuntimeError("invalid internal CLI resolver invocation")
    cwd = argv[1]
    command_args = argv[2:]
    if command_args and command_args[0] == "--":
        command_args = command_args[1:]
    project_root = project_root_for_cwd(cwd)
    env = os.environ.copy()
    stderr_path = STATE_DIR / "wrapper.stderr.log"
    apply_project_env(project_root, env, stderr_path)
    selection = resolve_upstream_codex(project_root, env)
    log(
        f"resolved direct CLI project_root={project_root} codex_source={selection.source} "
        f"codex_path={selection.path} codex_version={selection.version!r}"
    )
    os.execve(selection.path, [selection.path, *command_args], env)
    return 127


def run_startup_config_mode(argv: list[str]) -> int:
    env = os.environ.copy()
    selection = resolve_app_wsl_codex(env)
    log(
        f"startup config passthrough codex_source={selection.source} "
        f"codex_path={selection.path} codex_version={selection.version!r}"
    )
    os.execve(selection.path, [selection.path, *argv], env)
    return 127


def run_probe_mode(argv: list[str]) -> int:
    if len(argv) != 3 or argv[0] != "--probe-codex-mode":
        raise RuntimeError("invalid internal Codex mode probe invocation")
    project_root = project_root_for_cwd(argv[1])
    mode = argv[2]
    if mode not in {"legacy", "project-local", "app-wsl", "auto"}:
        raise RuntimeError(f"unsupported Codex mode: {mode}")
    policy = project_policy_for(project_root)
    policy = dict(policy)
    policy["codexMode"] = mode
    env = os.environ.copy()
    stderr_path = STATE_DIR / "probe.stderr.log"
    apply_project_env(project_root, env, stderr_path)
    selection = resolve_upstream_codex(project_root, env, policy)
    print(
        f"probe_result=ok project_root={project_root} mode={mode} "
        f"codex_source={selection.source} codex_path={selection.path} codex_version={selection.version}"
    )
    return 0


def run_global_probe_mode(argv: list[str]) -> int:
    if len(argv) != 2 or argv[0] != "--probe-global-mode" or argv[1] != "app-wsl":
        raise RuntimeError("invalid global Codex mode probe invocation")
    selection = resolve_app_wsl_codex(os.environ.copy())
    print(
        "probe_result=ok scope=global mode=app-wsl "
        f"codex_source={selection.source} codex_path={selection.path} codex_version={selection.version}"
    )
    return 0


def report_public_selection() -> None:
    report = {}
    for name, source in (("public", "public-control"), ("managed", "app-wsl")):
        try:
            selection = select_public_candidate(
                os.environ.copy(), source, managed_only=name == "managed", quiet=True
            )
            report[name] = {"ok": True, **asdict(selection)}
        except SelectionError as exc:
            report[name] = {"ok": False, "reason": exc.reason}
        except (OSError, RuntimeError):
            report[name] = {"ok": False, "reason": "invalid"}
    print(json.dumps(report))


def main() -> int:
    if sys.argv[1:2] == ["--canonical-project-root"]:
        if len(sys.argv) != 3 or not Path(to_wsl_path(sys.argv[2])).expanduser().is_absolute():
            print("project root must be an absolute Windows or WSL path", file=sys.stderr)
            return 2
        print(canonical_workspace_root(sys.argv[2]))
        return 0
    os.umask(0o077)
    if sys.argv[1:] == ["--probe-public-selection"]:
        report_public_selection()
        return 0
    if sys.argv[1:] == ["--desktop-probe-version"]:
        try:
            selection = resolve_app_wsl_codex(os.environ.copy())
            if not re.fullmatch(r"codex-cli [0-9][0-9A-Za-z.+-]*", selection.version):
                raise RuntimeError("App managed WSL Codex returned an invalid version")
            print(selection.version)
            return 0
        except (OSError, RuntimeError) as exc:
            print(f"Codex Desktop WSL bridge version probe failed: {exc}", file=sys.stderr)
            return 1
    if len(sys.argv) >= 2 and sys.argv[1] == "--cli-cwd":
        try:
            return run_cli_mode(sys.argv[1:])
        except Exception as exc:
            log(f"direct CLI resolver failed: {exc}")
            print(f"Codex router error: {exc}", file=sys.stderr)
            return 1
    if len(sys.argv) >= 2 and sys.argv[1] == "--probe-codex-mode":
        try:
            return run_probe_mode(sys.argv[1:])
        except Exception as exc:
            log(f"Codex mode probe failed: {exc}")
            print(f"Codex router probe error: {exc}", file=sys.stderr)
            return 1
    if len(sys.argv) >= 2 and sys.argv[1] == "--probe-global-mode":
        try:
            return run_global_probe_mode(sys.argv[1:])
        except Exception as exc:
            log(f"global Codex mode probe failed: {exc}")
            print(f"Codex router global probe error: {exc}", file=sys.stderr)
            return 1
    app_args = sys.argv[1:] or ["app-server"]
    if "app-server" in app_args and "--print-startup-config" in app_args:
        try:
            return run_startup_config_mode(app_args)
        except Exception as exc:
            log(f"startup config passthrough failed: {exc}")
            print(f"Codex router startup config error: {exc}", file=sys.stderr)
            return 1
    STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    STATE_DIR.chmod(0o700)
    load_thread_map()
    load_profile_map()
    log(f"router start entry={DESKTOP_ENTRY}")
    def handle_signal(signum: int, _frame: Any) -> None:
        raise KeyboardInterrupt(f"signal {signum}")

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)
    exit_code = 0
    reason = "stdin-eof"
    try:
        while True:
            try:
                message, framing = read_message(sys.stdin.buffer)
            except InvalidFrame as exc:
                log(f"stdin skipped invalid frame: {exc}")
                continue
            except Exception as exc:
                log(f"stdin read error: {exc}")
                exit_code = 1
                reason = "stdin-error"
                break
            if message is None:
                log("stdin closed")
                break
            global client_framing
            client_framing = framing
            try:
                forward_client_message(message, app_args)
            except Exception as exc:
                log(f"failed to handle message {message.get('method')}: {exc}")
                if "id" in message:
                    write_stdout({"jsonrpc": "2.0", "id": message.get("id"), "error": {"code": -32000, "message": str(exc)}})
    except KeyboardInterrupt as exc:
        reason = str(exc) or "signal"
        exit_code = 130
    except Exception as exc:
        reason = f"fatal-error:{exc}"
        log(reason)
        exit_code = 1
    finally:
        shutdown_upstreams(reason)
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
