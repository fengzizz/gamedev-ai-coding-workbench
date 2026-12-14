#!/usr/bin/env python3
"""Exercise the startup CLI process contract without touching real credentials."""
from __future__ import annotations

import base64
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest

ROUTER_PATH = Path(__file__).resolve().parents[1] / "scripts" / "runtime" / "codex-desktop-router.py"
STARTUP_ARGS = ["-c", "features.code_mode_host=true", "app-server",
                "--analytics-default-enabled", "--print-startup-config"]
STARTUP_JSON = b'{"appServerVersion":"test","configRequirements":{"requirements":null}}\n'

HARNESS = r"""
import importlib.util
import json
import os
from pathlib import Path
import sys

router_path, mode = sys.argv[1:]
spec = importlib.util.spec_from_file_location("startup_router_test", router_path)
router = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = router
spec.loader.exec_module(router)
router.STATE_DIR = Path(os.environ["STARTUP_TEST_STATE"])
router.LOG_FILE = router.STATE_DIR / "router.log"
router.THREAD_MAP_FILE = router.STATE_DIR / "thread-map.json"
router.PROFILE_MAP_FILE = router.STATE_DIR / "profile-map.json"
sys.argv = [router_path, *json.loads(os.environ["STARTUP_TEST_ARGS"])]

def forbidden(*args, **kwargs):
    raise AssertionError("Unexpected session, project, or fallback operation")

router.resolve_upstream_codex = forbidden
router.resolve_public_codex = forbidden
router.apply_project_env = forbidden
router.Upstream = forbidden

def select(env):
    if os.environ.get("STARTUP_TEST_SELECTION_FAILURE") == "1":
        raise RuntimeError("Managed CLI unavailable")
    return router.CodexSelection(os.environ["STARTUP_TEST_BACKEND"],
                                 "app-wsl", "codex-cli 1.2.3")

router.resolve_app_wsl_codex = select
router.load_thread_map = forbidden
router.load_profile_map = forbidden
router.forward_client_message = forbidden
events = []

if mode == "probe":
    def probe(env, source, *, managed_only, quiet):
        assert quiet
        if managed_only:
            raise router.SelectionError("invalid", "private-detail")
        return router.CodexSelection("/example/codex", source, "codex-cli 2.0.0", "manual-stable")
    router.select_public_candidate = probe
elif mode == "routing":
    router.resolve_app_wsl_codex = forbidden
    router.load_thread_map = lambda: events.append("thread-map")
    router.load_profile_map = lambda: events.append("profile-map")
    real_read_message = router.read_message
    incoming = iter([({"id": 1, "method": "initialize"}, "jsonl"),
                     (None, "jsonl")])
    router.read_message = lambda stream: next(incoming)
    if os.environ.get("STARTUP_TEST_REAL_FRAMING") == "1":
        router.read_message = real_read_message
    router.forward_client_message = lambda message, args: events.append(
        {"message": message, "args": args})
    router.shutdown_upstreams = lambda reason: events.append(reason)
elif mode == "internal":
    router.resolve_app_wsl_codex = forbidden
    def internal(args):
        events.append(args)
        return 23
    router.run_cli_mode = internal
    router.run_probe_mode = internal
    router.run_global_probe_mode = internal

code = router.main()
if mode not in ("startup", "probe"):
    print(json.dumps(events))
raise SystemExit(code)
"""

BACKEND = r"""#!/usr/bin/env python3
import base64
import json
import os
import signal
import sys

mode = os.environ.get("STARTUP_TEST_BACKEND_MODE", "output")
if mode == "report":
    data = {
        "args": sys.argv[1:],
        "cwd": os.getcwd(),
        "sentinel": os.environ["STARTUP_TEST_SENTINEL"],
        "CODEX_HOME": os.environ["CODEX_HOME"],
        "CODEX_SQLITE_HOME": os.environ["CODEX_SQLITE_HOME"],
        "stdin": base64.b64encode(sys.stdin.buffer.read()).decode("ascii"),
    }
    sys.stdout.buffer.write(json.dumps(data, ensure_ascii=False).encode("utf-8"))
elif mode == "signal":
    os.kill(os.getpid(), signal.SIGTERM)
else:
    sys.stdout.buffer.write(base64.b64decode(os.environ["STARTUP_TEST_STDOUT"]))
    sys.stderr.buffer.write(base64.b64decode(os.environ["STARTUP_TEST_STDERR"]))
raise SystemExit(int(os.environ.get("STARTUP_TEST_EXIT", "0")))
"""


class StartupConfigTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="codex-startup-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.cwd = self.root / "project with spaces"
        self.cwd.mkdir()
        self.backend = self.root / "managed backend"
        self.backend.write_text(BACKEND, encoding="utf-8")
        self.backend.chmod(0o700)
        self.state = self.root / "router-state"
        self.env = os.environ.copy()
        self.env.update({
            "STARTUP_TEST_STATE": str(self.state),
            "STARTUP_TEST_BACKEND": str(self.backend),
            "STARTUP_TEST_STDOUT": base64.b64encode(STARTUP_JSON).decode(),
            "STARTUP_TEST_STDERR": "",
            "STARTUP_TEST_SENTINEL": "inherited-environment",
            "CODEX_HOME": str(self.root / "caller-home"),
            "CODEX_SQLITE_HOME": str(self.root / "caller-sqlite"),
            "PYTHONDONTWRITEBYTECODE": "1",
        })

    def invoke(self, args=None, *, mode="startup", overrides=None, stdin=b""):
        env = self.env.copy()
        env["STARTUP_TEST_ARGS"] = json.dumps(STARTUP_ARGS if args is None else args)
        env.update(overrides or {})
        return subprocess.run(
            [sys.executable, "-B", "-c", HARNESS, str(ROUTER_PATH), mode],
            input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            cwd=self.cwd, env=env, timeout=10, check=False)

    def test_success_json_is_byte_exact_and_does_not_create_session_state(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, STARTUP_JSON)
        self.assertEqual(result.stderr, b"")
        self.assertFalse((self.state / "thread-map.json").exists())
        self.assertFalse((self.state / "profile-map.json").exists())
        self.assertFalse(Path(self.env["CODEX_HOME"]).exists())
        self.assertFalse(Path(self.env["CODEX_SQLITE_HOME"]).exists())

    def test_backend_exit_and_both_output_streams_are_preserved(self):
        output, error = b"backend diagnostic\n", b"backend failure\x00\n"
        result = self.invoke(overrides={
            "STARTUP_TEST_STDOUT": base64.b64encode(output).decode(),
            "STARTUP_TEST_STDERR": base64.b64encode(error).decode(),
            "STARTUP_TEST_EXIT": "7",
        })
        self.assertEqual(result.returncode, 7)
        self.assertEqual(result.stdout, output)
        self.assertEqual(result.stderr, error)

    def test_arguments_environment_cwd_and_stdin_are_preserved(self):
        info = json.dumps({"name": "codex_desktop", "title": "测试 Desktop"},
                          ensure_ascii=False)
        args = [*STARTUP_ARGS, "--startup-client-info", info, "--startup-sign-out"]
        payload = b"unchanged input\x00\n"
        result = self.invoke(args, overrides={"STARTUP_TEST_BACKEND_MODE": "report"},
                             stdin=payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data["args"], args)
        self.assertEqual(data["cwd"], str(self.cwd))
        self.assertEqual(data["sentinel"], self.env["STARTUP_TEST_SENTINEL"])
        for key in ["CODEX_HOME", "CODEX_SQLITE_HOME"]:
            self.assertEqual(data[key], self.env[key])
        self.assertEqual(base64.b64decode(data["stdin"]), payload)
        self.assertEqual(result.stderr, b"")

    def test_project_cli_is_not_selected_and_launch_failures_are_not_success(self):
        (self.cwd / "codex").write_text("project CLI must not run\n")
        success = self.invoke()
        self.assertEqual(success.returncode, 0, success.stderr)
        self.assertEqual(success.stdout, STARTUP_JSON)
        for overrides in [
            {"STARTUP_TEST_SELECTION_FAILURE": "1"},
            {"STARTUP_TEST_BACKEND": str(self.root / "missing backend")},
        ]:
            with self.subTest(overrides=overrides):
                result = self.invoke(overrides=overrides)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, b"")
                self.assertIn(b"Codex router startup config error:", result.stderr)
                self.assertNotIn(b"Unexpected", result.stderr)

    def test_normal_default_and_embedded_flag_use_existing_message_loop(self):
        for args in [
            ["app-server"],
            [],
            ["app-server", "--startup-client-info",
             '{"name":"--print-startup-config"}'],
        ]:
            with self.subTest(args=args):
                result = self.invoke(args, mode="routing")
                self.assertEqual(result.returncode, 0, result.stderr)
                events = json.loads(result.stdout)
                self.assertEqual(events[:2], ["thread-map", "profile-map"])
                self.assertEqual(events[2], {
                    "message": {"id": 1, "method": "initialize"},
                    "args": args or ["app-server"],
                })
                self.assertEqual(events[3], "stdin-eof")
                self.assertEqual(result.stderr, b"")

    def test_invalid_complete_input_does_not_interrupt_the_next_request(self):
        message = {"id": 7, "method": "model/list"}
        valid = json.dumps(message).encode() + b"\n"
        result = self.invoke(["app-server"], mode="routing", stdin=b'{"a" invalid}\n' + valid,
                             overrides={"STARTUP_TEST_REAL_FRAMING": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)[2:], [
            {"message": message, "args": ["app-server"]},
            "stdin-eof",
        ])

    def test_cli_probes_do_not_create_session_state(self):
        version = self.invoke(["--desktop-probe-version"])
        self.assertEqual(version.returncode, 0, version.stderr)
        self.assertEqual(version.stdout, b"codex-cli 1.2.3\n")
        result = self.invoke(["--probe-public-selection"], mode="probe")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(result.stdout.splitlines()), 1)
        report = json.loads(result.stdout)
        self.assertEqual(report["public"]["channel"], "manual-stable")
        self.assertEqual(report["managed"], {"ok": False, "reason": "invalid"})
        self.assertFalse(self.state.exists())

    def test_existing_internal_modes_keep_priority_and_arguments(self):
        for args in [
            ["--cli-cwd", "/tmp/project", "--", "app-server",
             "--print-startup-config"],
            ["--probe-codex-mode", "/tmp/project", "app-wsl"],
            ["--probe-global-mode", "app-wsl"],
        ]:
            with self.subTest(args=args):
                result = self.invoke(args, mode="internal")
                self.assertEqual(result.returncode, 23, result.stderr)
                self.assertEqual(json.loads(result.stdout), [args])
                self.assertEqual(result.stderr, b"")
                self.assertFalse(self.state.exists())

    def test_backend_signal_terminates_the_replaced_process(self):
        result = self.invoke(overrides={"STARTUP_TEST_BACKEND_MODE": "signal"})
        self.assertEqual(result.returncode, -signal.SIGTERM)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, b"")


if __name__ == "__main__":
    unittest.main(verbosity=2)
