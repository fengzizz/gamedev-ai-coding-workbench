#!/usr/bin/env python3
from __future__ import annotations

import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

PACKAGE_ROOT = Path(__file__).resolve().parents[1]
ROUTER_PATH = PACKAGE_ROOT / "scripts" / "runtime" / "codex-desktop-router.py"
WRAPPER_PATH = PACKAGE_ROOT / "scripts" / "runtime" / "codex-desktop-wrapper.sh"
SPEC = importlib.util.spec_from_file_location("codex_desktop_router", ROUTER_PATH)
assert SPEC is not None and SPEC.loader is not None
router = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = router
SPEC.loader.exec_module(router)


class RouterTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        runtime = Path(self.temp.name) / "runtime"
        router.RUNTIME_ROOT = runtime
        router.STATE_DIR = runtime / "router-state"
        router.LOG_FILE = router.STATE_DIR / "router.log"
        router.THREAD_MAP_FILE = router.STATE_DIR / "thread-map.json"
        router.PROFILE_MAP_FILE = router.STATE_DIR / "profile-map.json"
        router.STATE_LOCK_FILE = router.STATE_DIR / "state.lock"
        router.PROJECT_POLICY_FILE = router.STATE_DIR / "project-policy.json"
        router.ENSURE_PROFILE = runtime / "ensure-profile.sh"
        router.profiles.clear()
        router.profile_map.clear()
        router.thread_map.clear()
        router.client_pending.clear()
        router.server_request_map.clear()
        router.internal_waits.clear()
        router.list_cursors.clear()
        router.public_codex_cache = None
        router.app_wsl_codex_cache = None
        router.initial_initialize = None
        router.initial_initialized = None
        router.shutdown_started = False

    def tearDown(self) -> None:
        self.temp.cleanup()

    def project(self, name: str = "project") -> Path:
        path = Path(self.temp.name) / name
        path.mkdir(parents=True)
        return path.resolve()

    def authorize(
        self,
        root: Path,
        *,
        local: bool = True,
        hook: bool = False,
        listed: bool = True,
        mode: str = "legacy",
        revision: int = 0,
    ) -> None:
        router.STATE_DIR.mkdir(parents=True, exist_ok=True)
        router.PROJECT_POLICY_FILE.write_text(
            json.dumps(
                {
                    "schemaVersion": 1 if mode == "legacy" and revision == 0 else 2,
                    "projects": {
                        str(root): {
                            "allowLocalCodex": local,
                            "allowEnvHook": hook,
                            "listEnabled": listed,
                            "codexMode": mode,
                            "codexModeRevision": revision,
                        }
                    },
                }
            ),
            encoding="utf-8",
        )


class SelectionTests(RouterTestCase):
    def test_windows_profile_probe_never_inherits_the_rpc_stream(self) -> None:
        with (
            mock.patch.dict(os.environ, {}, clear=True),
            mock.patch.object(router.shutil, "which", return_value="/windows/powershell.exe"),
            mock.patch.object(router.subprocess, "run", return_value=subprocess.CompletedProcess(
                args=[], returncode=0, stdout="/mnt/c/Users/test\n"
            )) as command,
        ):
            roots = router.candidate_wsl_bin_roots()
        self.assertIn(Path("/mnt/c/Users/test/.codex/bin/wsl"), roots)
        self.assertEqual(command.call_args.kwargs["stdin"], subprocess.DEVNULL)


    def test_windows_user_profile_is_discovered_when_not_exported(self) -> None:
        completed = subprocess.CompletedProcess([], 0, stdout="C:\\Users\\Tester\r\n", stderr="")
        with mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(router.shutil, "which", return_value="powershell.exe"), mock.patch.object(
            router.subprocess, "run", return_value=completed
        ), mock.patch.object(router, "to_wsl_path", return_value="/mnt/c/Users/Tester"):
            roots = router.candidate_wsl_bin_roots()
        self.assertIn(Path("/mnt/c/Users/Tester/.codex/bin/wsl"), roots)

    def test_project_without_local_codex_falls_back_to_public(self) -> None:
        expected = router.CodexSelection("/public/codex", "public-fallback", "codex 1.0")
        root = self.project()
        with mock.patch.object(router, "resolve_public_codex", return_value=expected) as resolver:
            actual = router.resolve_upstream_codex(str(root), {})
        self.assertEqual(actual, expected)
        resolver.assert_called_once_with({}, "public-fallback")

    def test_unknown_project_local_codex_is_rejected(self) -> None:
        root = self.project()
        (root / "codex").touch()
        with self.assertRaisesRegex(RuntimeError, "not authorized"):
            router.resolve_upstream_codex(str(root), {})

    def test_authorized_project_codex_is_selected(self) -> None:
        root = self.project()
        (root / "codex").touch()
        self.authorize(root)
        expected = router.CodexSelection(str(root / "codex"), "project-local", "codex 2.0")
        with mock.patch.object(router, "probe_codex", return_value=expected) as probe:
            actual = router.resolve_upstream_codex(str(root), {})
        self.assertEqual(actual, expected)
        self.assertEqual(probe.call_args.args[1], "project-local")

    def test_invalid_authorized_project_codex_does_not_fall_back(self) -> None:
        root = self.project()
        candidate = root / "codex"
        candidate.write_text("not an ELF", encoding="utf-8")
        candidate.chmod(0o755)
        self.authorize(root)
        with self.assertRaisesRegex(RuntimeError, "Linux ELF"):
            router.resolve_upstream_codex(str(root), {})

    def test_public_root_priority_wins_over_newer_later_root(self) -> None:
        first = self.project("first-bin")
        second = self.project("second-bin")
        first_codex = first / "v1" / "codex"
        second_codex = second / "v2" / "codex"
        first_codex.parent.mkdir()
        second_codex.parent.mkdir()
        first_codex.touch()
        second_codex.touch()
        first_codex.chmod(0o755)
        second_codex.chmod(0o755)
        os.utime(first_codex, (1, 1))
        os.utime(second_codex, (2, 2))

        def probe(path: str, source: str, _env: object) -> router.CodexSelection:
            return router.CodexSelection(path, source, Path(path).parent.name)

        with mock.patch.object(router, "candidate_wsl_bin_roots", return_value=[first, second]), mock.patch.object(
            router, "probe_codex", side_effect=probe
        ):
            selected = router.resolve_public_codex({})
        self.assertEqual(Path(selected.path).resolve(), first_codex.resolve())

    def test_bad_candidate_in_same_root_does_not_hide_next_candidate(self) -> None:
        root = self.project("public-bin")
        bad = root / "new" / "codex"
        good = root / "old" / "codex"
        bad.parent.mkdir()
        good.parent.mkdir()
        bad.touch()
        good.touch()
        bad.chmod(0o755)
        good.chmod(0o755)
        os.utime(bad, (2, 2))
        os.utime(good, (1, 1))

        def probe(path: str, source: str, _env: object) -> router.CodexSelection:
            if Path(path).resolve() == bad.resolve():
                raise RuntimeError("bad candidate")
            return router.CodexSelection(path, source, "good")

        with mock.patch.object(router, "candidate_wsl_bin_roots", return_value=[root]), mock.patch.object(
            router, "probe_codex", side_effect=probe
        ):
            selected = router.resolve_public_codex({})
        self.assertEqual(Path(selected.path).resolve(), good.resolve())

    def test_app_wsl_mode_ignores_project_local_codex(self) -> None:
        root = self.project()
        (root / "codex").touch()
        self.authorize(root, mode="app-wsl", revision=1)
        expected = router.CodexSelection("/app/codex", "app-wsl", "codex 3.0")
        with mock.patch.object(router, "resolve_app_wsl_codex", return_value=expected) as resolver, mock.patch.object(
            router, "probe_codex"
        ) as local_probe:
            actual = router.resolve_upstream_codex(str(root), {})
        self.assertEqual(actual, expected)
        resolver.assert_called_once_with({})
        local_probe.assert_not_called()

    def test_project_local_mode_requires_the_file(self) -> None:
        root = self.project()
        self.authorize(root, mode="project-local", revision=1)
        with self.assertRaisesRegex(RuntimeError, "does not exist"):
            router.resolve_upstream_codex(str(root), {})

    def test_auto_prefers_app_wsl(self) -> None:
        root = self.project()
        (root / "codex").touch()
        self.authorize(root, mode="auto", revision=1)
        expected = router.CodexSelection("/app/codex", "app-wsl", "codex 3.0")
        with mock.patch.object(router, "resolve_app_wsl_codex", return_value=expected), mock.patch.object(
            router, "probe_codex"
        ) as local_probe:
            actual = router.resolve_upstream_codex(str(root), {})
        self.assertEqual(actual, expected)
        local_probe.assert_not_called()

    def test_auto_falls_back_to_authorized_project_local(self) -> None:
        root = self.project()
        (root / "codex").touch()
        self.authorize(root, mode="auto", revision=1)
        expected = router.CodexSelection(str(root / "codex"), "project-local", "codex 2.0")
        with mock.patch.object(router, "resolve_app_wsl_codex", side_effect=RuntimeError("missing")), mock.patch.object(
            router, "probe_codex", return_value=expected
        ):
            actual = router.resolve_upstream_codex(str(root), {})
        self.assertEqual(actual, expected)

    def test_legacy_remains_the_default_for_v1_policy(self) -> None:
        root = self.project()
        (root / "codex").touch()
        self.authorize(root)
        expected = router.CodexSelection(str(root / "codex"), "project-local", "codex 2.0")
        with mock.patch.object(router, "probe_codex", return_value=expected), mock.patch.object(
            router, "resolve_app_wsl_codex"
        ) as app_resolver:
            actual = router.resolve_upstream_codex(str(root), {})
        self.assertEqual(actual, expected)
        app_resolver.assert_not_called()


class ProfileAndLifecycleTests(RouterTestCase):
    def write_fake_app_server(self, path: Path, behavior: str) -> None:
        path.write_text(
            """#!/usr/bin/env python3
import json
import os
import sys

BEHAVIOR = %r
for line in sys.stdin:
    message = json.loads(line)
    if message.get("method") != "initialize" or "id" not in message:
        continue
    if BEHAVIOR == "delete-old-and-fail":
        os.unlink(os.environ["FAKE_OLD_CODEX"])
    response = {"jsonrpc": "2.0", "id": message["id"]}
    if BEHAVIOR in {"fail", "delete-old-and-fail"}:
        response["error"] = {"code": -32001, "message": "injected initialize failure"}
    else:
        response["result"] = {"userAgent": "fake-upstream"}
    print(json.dumps(response), flush=True)
"""
            % behavior,
            encoding="utf-8",
        )
        path.chmod(0o700)

    def start_fake_upstream(self, target_behavior: str = "fail") -> tuple[router.Upstream, router.CodexSelection, router.CodexSelection, dict[str, str]]:
        root = self.project()
        old_path = Path(self.temp.name) / "old-codex"
        target_path = Path(self.temp.name) / "target-codex"
        self.write_fake_app_server(old_path, "success")
        self.write_fake_app_server(target_path, target_behavior)
        old = router.CodexSelection(str(old_path), "project-local", "codex old")
        target = router.CodexSelection(str(target_path), "app-wsl", "codex target")
        env = dict(os.environ)
        env["FAKE_OLD_CODEX"] = str(old_path)
        router.initial_initialize = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}
        router.initial_initialized = {"jsonrpc": "2.0", "method": "initialized", "params": {}}
        upstream = router.Upstream("desktop-project-project", str(root), ["app-server"])
        upstream.router_dir.mkdir(parents=True)
        old_policy = router.complete_policy_snapshot(
            {
                "globalCodexMode": "project-policy",
                "globalCodexModeRevision": 0,
                "projectCodexMode": "legacy",
                "projectCodexModeRevision": 7,
                "codexMode": "legacy",
                "codexModeRevision": 7,
            }
        )
        with mock.patch.object(upstream, "ensure"), mock.patch.object(upstream, "app_server_env", return_value=env):
            upstream.start(old, "legacy", 7, old_policy)
        self.addCleanup(upstream.stop)
        return upstream, old, target, env

    def test_registered_workspace_reuses_profile_for_windows_path_spellings(self) -> None:
        root = self.project("Project")
        unknown = self.project("Scratch")
        router.STATE_DIR.mkdir(parents=True, exist_ok=True)
        router.PROJECT_POLICY_FILE.write_text(json.dumps({
            "schemaVersion": 3, "registeredProjectRoots": [str(root)], "projects": {},
        }), encoding="utf-8")
        original_run = subprocess.run

        def resolve(args, **kwargs):
            if Path(args[0]).name == "wslpath":
                translated = str(root).lower() if args[-1].endswith("project") else str(root)
                return subprocess.CompletedProcess(args, 0, stdout=translated + "\n")
            return original_run(args, **kwargs)

        with mock.patch.object(router.subprocess, "run", side_effect=resolve), mock.patch.object(
            router.os.path, "samefile", return_value=True
        ):
            for spelling in (r"E:\work\project", "E:/work/Project", str(root)):
                with self.subTest(spelling=spelling):
                    self.assertEqual(router.route_from_cwd(spelling), ("desktop-project-project", str(root)))
        self.assertEqual(router.route_from_cwd(str(unknown)), (router.CONTROL_PROFILE, None))
        self.assertEqual(set(router.load_json_map(router.PROFILE_MAP_FILE)), {"desktop-project-project"})

    def test_history_lookup_does_not_allocate_a_registered_workspace(self) -> None:
        root = self.project("Fresh")
        router.STATE_DIR.mkdir(parents=True, exist_ok=True)
        router.PROJECT_POLICY_FILE.write_text(json.dumps({
            "schemaVersion": 3, "registeredProjectRoots": [str(root)], "projects": {},
        }), encoding="utf-8")

        self.assertEqual(router.history_profiles_for_cwd(str(root)), [(router.CONTROL_PROFILE, None)])
        self.assertFalse(router.PROFILE_MAP_FILE.exists())
        self.assertFalse((router.RUNTIME_ROOT / "desktop-project-fresh").exists())

    def test_registered_workspace_keeps_an_existing_thread_on_its_original_profile(self) -> None:
        root = self.project("Project")
        router.STATE_DIR.mkdir(parents=True, exist_ok=True)
        router.PROJECT_POLICY_FILE.write_text(json.dumps({
            "schemaVersion": 3, "registeredProjectRoots": [str(root)], "projects": {},
        }), encoding="utf-8")
        for name in ("desktop-project-alias", "desktop-project-project"):
            for subdir in ("home", "sqlite"):
                (router.RUNTIME_ROOT / name / subdir).mkdir(parents=True)
        router.write_json_atomic(router.PROFILE_MAP_FILE, {
            "desktop-project-project": {"projectRoot": str(root)},
            "desktop-project-alias": {"projectRoot": str(root)},
        })
        router.write_json_atomic(router.THREAD_MAP_FILE, {"old-thread": "desktop-project-project"})
        router.load_thread_map()

        self.assertEqual(router.route_from_cwd(str(root)), ("desktop-project-alias", str(root)))
        router.remember_list_page("desktop-project-alias", [{"id": "old-thread"}])
        request = {"method": "thread/resume", "params": {"threadId": "old-thread", "cwd": str(root)}}
        self.assertEqual(router.route_for_message(request), ("desktop-project-project", str(root)))
        self.assertEqual(router.load_json_map(router.THREAD_MAP_FILE), {"old-thread": "desktop-project-project"})

    def test_registered_subdirectory_starts_and_continues_in_project(self):
        root = self.project("Project")
        subdir = root / "src"
        subdir.mkdir()
        router.STATE_DIR.mkdir(parents=True, exist_ok=True)
        router.PROJECT_POLICY_FILE.write_text(json.dumps({
            "schemaVersion": 3, "registeredProjectRoots": [str(root)], "projects": {},
        }))
        profile = "desktop-project-project"
        for name in ("home", "sqlite"):
            (router.RUNTIME_ROOT / profile / name).mkdir(parents=True)
        with mock.patch.object(router, "get_upstream") as upstream, mock.patch.object(router, "write_stdout"):
            for method in ("config/read", "permissionProfile/list", "thread/start"):
                request = {"id": method, "method": method, "params": {"cwd": str(subdir)}}
                router.forward_client_message(request, [])
                upstream.assert_called_with(profile, str(root), [])
                upstream.return_value.send.assert_called_with(request)
            router.handle_upstream_message(profile, {"id": "thread/start", "result": {"thread": {"id": "new"}}})
            turn = {"id": 2, "method": "turn/start", "params": {"threadId": "new"}}
            router.forward_client_message(turn, [])
            upstream.assert_called_with(profile, str(root), [])
            upstream.return_value.send.assert_called_with(turn)

    def test_normal_input_accepts_both_framings(self) -> None:
        message = {"id": 1, "method": "model/list", "params": {}}
        stream = io.BytesIO(router.encode_json_line(message) + router.encode_content_length(message))
        self.assertEqual(router.read_message(stream), (message, "line"))
        self.assertEqual(router.read_message(stream), (message, "content-length"))
        self.assertIsNone(router.read_message(stream)[0])

    def test_same_basename_profiles_are_allocated_without_collision(self) -> None:
        roots = []
        for index in range(12):
            root = Path(self.temp.name) / str(index) / "demo"
            root.mkdir(parents=True)
            roots.append(str(root.resolve()))
        results: list[str] = []
        failures: list[BaseException] = []

        def allocate(root: str) -> None:
            try:
                results.append(router.allocate_profile_for_project_root(root))
            except BaseException as exc:
                failures.append(exc)

        threads = [threading.Thread(target=allocate, args=(root,)) for root in roots]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(failures, [])
        self.assertEqual(len(set(results)), len(roots))
        persisted = json.loads(router.PROFILE_MAP_FILE.read_text(encoding="utf-8"))
        self.assertEqual({entry["projectRoot"] for entry in persisted.values()}, set(roots))

    def test_profile_allocation_is_atomic_across_processes(self) -> None:
        roots = []
        for index in range(6):
            root = Path(self.temp.name) / "processes" / str(index) / "demo"
            root.mkdir(parents=True)
            roots.append(str(root.resolve()))
        alias = Path(roots[0]).with_name("Demo")
        alias.symlink_to(roots[0], target_is_directory=True)
        distinct = Path(roots[1]).with_name("Demo")
        distinct.mkdir()
        requests = [*roots, str(alias), str(distinct)]
        script = """
import importlib.util
import sys
spec = importlib.util.spec_from_file_location('router_child', sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
print(module.allocate_profile_for_project_root(sys.argv[2]))
"""
        env = dict(os.environ)
        env["CODEX_RUNTIME_ROOT"] = str(router.RUNTIME_ROOT)
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        processes = [
            subprocess.Popen(
                [sys.executable, "-c", script, str(ROUTER_PATH), root],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            for root in requests
        ]
        names = []
        for process in processes:
            stdout, stderr = process.communicate(timeout=15)
            self.assertEqual(process.returncode, 0, stderr)
            names.append(stdout.strip())
        self.assertEqual(names[0], names[-2])
        self.assertNotEqual(names[1], names[-1])
        self.assertEqual(len(set(names)), len(roots) + 1)
        persisted = json.loads(router.PROFILE_MAP_FILE.read_text(encoding="utf-8"))
        self.assertEqual({Path(entry["projectRoot"]).resolve() for entry in persisted.values()},
                         {Path(root) for root in roots} | {distinct})

    def test_sync_timeout_cleans_wait_table(self) -> None:
        upstream = router.Upstream("desktop-control", None, ["app-server"])
        with mock.patch.object(upstream, "send", return_value=None):
            response = upstream.request_sync_with_timeout("thread/list", {}, 0.001)
        self.assertIn("error", response)
        self.assertEqual(router.internal_waits, {})

    def test_reader_eof_clears_initialized_state(self) -> None:
        upstream = router.Upstream("desktop-control", None, ["app-server"])
        upstream.reader = io.BytesIO(b"")
        upstream.initialized = True
        upstream.reader_loop()
        self.assertFalse(upstream.initialized)

    def test_each_upstream_generation_replays_initialize(self) -> None:
        router.initial_initialize = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}
        router.initial_initialized = {"jsonrpc": "2.0", "method": "initialized", "params": {}}
        upstream = router.Upstream("desktop-project-demo", "/demo", ["app-server"])
        sent: list[dict[str, object]] = []

        def send(message: dict[str, object]) -> None:
            sent.append(message)
            if "id" in message:
                router.handle_upstream_message(
                    upstream.profile,
                    {"jsonrpc": "2.0", "id": message["id"], "result": {"userAgent": "test"}},
                )

        with mock.patch.object(upstream, "send", side_effect=send):
            upstream.initialize_if_needed()
            upstream.initialized = False
            upstream.initialize_if_needed()
        initialize_messages = [message for message in sent if message.get("method") == "initialize"]
        initialized_messages = [message for message in sent if message.get("method") == "initialized"]
        self.assertEqual(len(initialize_messages), 2)
        self.assertEqual(len(initialized_messages), 2)

    def test_control_replays_initialize_only_after_its_first_generation(self) -> None:
        upstream = router.Upstream(router.CONTROL_PROFILE, None, ["app-server"])
        upstream.router_dir.mkdir(parents=True)
        selection = router.CodexSelection("/public/codex", "public-control", "codex 1.0")
        first = mock.Mock(pid=101)
        first.poll.return_value = None
        first.stdin = io.BytesIO()
        first.stdout = io.BytesIO()
        second = mock.Mock(pid=102)
        second.poll.return_value = None
        second.stdin = io.BytesIO()
        second.stdout = io.BytesIO()
        with mock.patch.object(upstream, "ensure"), mock.patch.object(upstream, "app_server_env", return_value={}), mock.patch.object(
            router, "resolve_upstream_codex", return_value=selection
        ), mock.patch.object(router.subprocess, "Popen", side_effect=[first, second]), mock.patch.object(
            router.threading, "Thread"
        ), mock.patch.object(router, "remember_profile_selection"), mock.patch.object(upstream, "initialize_if_needed") as initialize:
            upstream.start()
            initialize.assert_not_called()
            first.poll.return_value = 1
            upstream.start()
            initialize.assert_called_once_with()

    def test_shutdown_stops_all_upstreams(self) -> None:
        one = mock.Mock(profile="one")
        two = mock.Mock(profile="two")
        router.profiles.update({"one": one, "two": two})
        router.shutdown_upstreams("test")
        one.stop.assert_called_once_with()
        two.stop.assert_called_once_with()

    def test_child_arguments_preserve_options_and_strip_transport(self) -> None:
        upstream = router.Upstream(
            "desktop-project-demo",
            "/workspace/demo",
            ["-c", "features.code_mode_host=true", "app-server", "--listen", "127.0.0.1:1", "--stdio"],
        )
        selection = router.CodexSelection("/workspace/demo/codex", "project-local", "codex 2.0")
        self.assertEqual(
            upstream.child_args(selection),
            ["/workspace/demo/codex", "-c", "features.code_mode_host=true", "app-server"],
        )

    def test_existing_unauthorized_env_hook_is_rejected(self) -> None:
        root = self.project()
        (root / "codex_env.sh").touch()
        upstream = router.Upstream("desktop-project-project", str(root), ["app-server"])
        with self.assertRaisesRegex(RuntimeError, "not authorized"):
            upstream.app_server_env(Path(self.temp.name) / "stderr.log")

    def test_authorized_env_hook_uses_the_bounded_contract(self) -> None:
        root = self.project()
        (root / "codex_env.sh").touch()
        self.authorize(root, local=False, hook=True)
        env = {"PATH": os.environ.get("PATH", "")}
        with mock.patch.object(router, "run_env_command") as run, mock.patch.object(
            router, "capture_env_exports", return_value={"HTTPS_PROXY": "http://proxy"}
        ) as capture:
            router.apply_project_env(str(root), env, Path(self.temp.name) / "stderr.log")
        self.assertEqual(Path(run.call_args_list[0].args[0][1]).name, "codex_env.sh")
        self.assertEqual(run.call_args_list[0].args[0][2:], ["check"])
        self.assertEqual(run.call_args_list[1].args[0][2:], ["prepare", "--no-update"])
        self.assertEqual(Path(capture.call_args.args[0][1]).name, "codex_env.sh")
        self.assertEqual(capture.call_args.args[0][2:], ["print-env"])
        self.assertEqual(env["HTTPS_PROXY"], "http://proxy")

    def test_each_upstream_gets_profile_scoped_home_and_sqlite_environment(self) -> None:
        upstream = router.Upstream("desktop-project-demo", None, ["app-server"])
        env = upstream.app_server_env(Path(self.temp.name) / "stderr.log")
        self.assertEqual(env["CODEX_HOME"], str(upstream.home_dir))
        self.assertEqual(env["CODEX_SQLITE_HOME"], str(upstream.sqlite_dir))

    def test_log_rotation_keeps_the_configured_number_of_backups(self) -> None:
        router.STATE_DIR.mkdir(parents=True)
        router.LOG_FILE.write_text("x" * 64, encoding="utf-8")
        with mock.patch.object(router, "LOG_MAX_BYTES", 32), mock.patch.object(router, "LOG_BACKUPS", 2):
            router.log("first")
            router.LOG_FILE.write_text("y" * 64, encoding="utf-8")
            router.log("second")
        self.assertTrue(router.LOG_FILE.with_name("router.log.1").is_file())
        self.assertTrue(router.LOG_FILE.with_name("router.log.2").is_file())
        self.assertFalse(router.LOG_FILE.with_name("router.log.3").exists())


class ThreadListTests(RouterTestCase):
    def setUp(self) -> None:
        super().setUp()
        existing = mock.patch.object(router, "require_existing_profile")
        existing.start()
        self.addCleanup(existing.stop)

    def test_auth_status_routes_to_control_after_global_history(self) -> None:
        control = mock.Mock()
        fetch = mock.Mock(return_value=([self.item("history-item", 1)], None))
        with (
            mock.patch.object(router, "known_project_profiles", return_value=[("one", "/one")]),
            mock.patch.object(router, "fetch_profile_page", fetch),
            mock.patch.object(router, "get_upstream", return_value=control) as get_upstream,
            mock.patch.object(router, "write_stdout") as write_stdout,
        ):
            router.forward_client_message({"id": 1, "method": "thread/list"}, [])
            router.forward_client_message({"id": 2, "method": "getAuthStatus"}, [])
            router.handle_upstream_message(router.CONTROL_PROFILE, {"id": 2, "result": {}})

        get_upstream.assert_called_once_with(router.CONTROL_PROFILE, None, [])
        control.send.assert_called_once_with({"id": 2, "method": "getAuthStatus"})
        self.assertEqual([call.args[0]["id"] for call in write_stdout.call_args_list], [1, 2])

    @staticmethod
    def item(thread_id: str, created: int, updated: int | None = None, recency: int | None = None) -> dict[str, object]:
        return {
            "id": thread_id,
            "createdAt": created,
            "updatedAt": updated if updated is not None else created,
            "recencyAt": recency,
        }

    def test_wsl_history_uses_verified_case_aliases_for_lookup_and_display(self) -> None:
        current = "/mnt/e/work/MyProject"
        legacy = "/mnt/e/work/myproject"
        mapped = {"current": {"projectRoot": current}, "legacy": {"projectRoot": legacy}}
        thread = {"id": "old-thread", "cwd": legacy}
        upstream = mock.Mock()
        upstream.request_sync_with_timeout.return_value = {"result": {"data": [thread], "nextCursor": None}}
        with (
            mock.patch.object(router, "DESKTOP_ENTRY", "wsl-login"),
            mock.patch.object(router, "profile_map", mapped),
            mock.patch.object(router, "get_upstream", return_value=upstream),
            mock.patch.object(router.os.path, "samefile", return_value=True) as samefile,
            mock.patch.object(router.os, "listdir", return_value=["MyProject"]),
        ):
            state = router.initial_list_state({"cwd": current})
            self.assertEqual([entry["profile"] for entry in state["profiles"]], ["current", "legacy"])
            items, _ = router.fetch_profile_page(state["profiles"][0], {"cwd": current}, [], float("inf"))
            self.assertEqual(upstream.request_sync_with_timeout.call_args.args[1]["cwd"], [current, legacy])
            self.assertEqual(items, [{"id": "old-thread", "cwd": current}])
            self.assertEqual(thread["cwd"], legacy)
            samefile.return_value = False
            self.assertEqual(router.history_cwd_aliases(current), [current])

    def test_two_profiles_are_sorted_globally_with_official_default(self) -> None:
        values = {
            "one": [self.item("c", 3), self.item("a", 1)],
            "two": [self.item("d", 4), self.item("b", 2)],
        }

        def fetch(entry: dict[str, object], _params: object, _args: object, _deadline: float):
            return values[str(entry["profile"])], None

        with mock.patch.object(router, "known_project_profiles", return_value=[("one", "/one"), ("two", "/two")]), mock.patch.object(
            router, "fetch_profile_page", side_effect=fetch
        ):
            state = router.initial_list_state({})
            result, has_more = router.build_list_page(state, {}, ["app-server"], 10)
        self.assertEqual([item["id"] for item in result], ["d", "c", "b", "a"])
        self.assertFalse(has_more)
        self.assertEqual(router.thread_map, {"a": "one", "c": "one", "b": "two", "d": "two"})

    def test_profile_failure_closes_the_whole_aggregation(self) -> None:
        def fetch(entry: dict[str, object], _params: object, _args: object, _deadline: float):
            if entry["profile"] == "two":
                raise RuntimeError("profile failed")
            return [], None

        with mock.patch.object(router, "known_project_profiles", return_value=[("one", "/one"), ("two", "/two")]), mock.patch.object(
            router, "fetch_profile_page", side_effect=fetch
        ):
            state = router.initial_list_state({})
            with self.assertRaisesRegex(RuntimeError, "profile failed"):
                router.build_list_page(state, {}, ["app-server"], 10)

    def test_profile_fetch_follows_upstream_cursor_to_second_page(self) -> None:
        first = {"result": {"data": [self.item("a", 2)], "nextCursor": "next"}}
        second = {"result": {"data": [self.item("b", 1)], "nextCursor": None}}
        upstream = mock.Mock()
        upstream.request_sync_with_timeout.side_effect = [first, second]
        state = router.initial_list_state({"cwd": "/one"})
        state["profiles"] = [
            {
                "profile": "one",
                "root": "/one",
                "buffer": [],
                "index": 0,
                "nextCursor": None,
                "started": False,
                "exhausted": False,
                "recencyFallback": False,
                "seenCursors": set(),
            }
        ]
        with mock.patch.object(router, "get_upstream", return_value=upstream):
            first_page, first_more = router.build_list_page(state, {"sortKey": "created_at"}, ["app-server"], 1)
            second_page, second_more = router.build_list_page(state, {"sortKey": "created_at"}, ["app-server"], 1)
        self.assertEqual([item["id"] for item in first_page + second_page], ["a", "b"])
        self.assertTrue(first_more)
        self.assertFalse(second_more)
        cursors = [call.args[1]["cursor"] for call in upstream.request_sync_with_timeout.call_args_list]
        self.assertEqual(cursors, [None, "next"])

    def test_router_cursor_continues_lazy_interleaved_pages(self) -> None:
        pages = {
            "one": [([self.item("0", 10), self.item("2", 8)], "one-next"), ([self.item("4", 6)], None)],
            "two": [([self.item("1", 9), self.item("3", 7)], "two-next"), ([self.item("5", 5)], None)],
        }

        def fetch(entry: dict[str, object], _params: object, _args: object, _deadline: float):
            return pages[str(entry["profile"])].pop(0)

        responses: list[dict[str, object]] = []
        with mock.patch.object(router, "known_project_profiles", return_value=[("one", "/one"), ("two", "/two")]), mock.patch.object(
            router, "fetch_profile_page", side_effect=fetch
        ), mock.patch.object(router, "write_stdout", side_effect=responses.append):
            router.handle_thread_list({"id": 1, "params": {"limit": 2}}, ["app-server"])
            first = responses[-1]["result"]
            assert isinstance(first, dict)
            router.handle_thread_list(
                {"id": 2, "params": {"limit": 2, "cursor": first["nextCursor"]}}, ["app-server"]
            )
            second = responses[-1]["result"]
            assert isinstance(second, dict)
            router.handle_thread_list(
                {"id": 3, "params": {"limit": 2, "cursor": second["nextCursor"]}}, ["app-server"]
            )
            third = responses[-1]["result"]
        self.assertEqual([item["id"] for item in first["data"]], ["0", "1"])
        self.assertEqual([item["id"] for item in second["data"]], ["2", "3"])
        self.assertEqual([item["id"] for item in third["data"]], ["4", "5"])
        self.assertIsNotNone(second["nextCursor"])
        self.assertIsNone(third["nextCursor"])

    def test_cursor_is_bound_to_filter_and_sort(self) -> None:
        token = router.make_list_cursor({"profiles": []}, router.list_params_fingerprint({}))
        with self.assertRaisesRegex(RuntimeError, "does not match"):
            router.list_state_from_cursor(token, {"sortDirection": "asc"})

    def test_invalid_cursor_is_rejected(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "invalid or expired"):
            router.list_state_from_cursor("r1.missing", {})

    def test_recency_sort_handles_null_values(self) -> None:
        values = [self.item("none", 100), self.item("recent", 1, recency=20)]
        values.sort(key=lambda item: router.thread_sort_value(item, "recency_at"), reverse=True)
        self.assertEqual([item["id"] for item in values], ["recent", "none"])

    def test_recency_sort_falls_back_for_older_upstream(self) -> None:
        error = {"error": {"code": -32600, "message": "Invalid request: unknown variant `recency_at`"}}
        success = {"result": {"data": [self.item("old", 10, updated=30)], "nextCursor": None}}
        upstream = mock.Mock()
        upstream.request_sync_with_timeout.side_effect = [error, success]
        state = router.initial_list_state({"cwd": "/old"})
        state["profiles"] = [
            {
                "profile": "old",
                "root": "/old",
                "buffer": [],
                "index": 0,
                "nextCursor": None,
                "started": False,
                "exhausted": False,
                "recencyFallback": False,
                "seenCursors": set(),
            }
        ]
        with mock.patch.object(router, "get_upstream", return_value=upstream):
            page, has_more = router.build_list_page(state, {"sortKey": "recency_at"}, ["app-server"], 1)
        requested_sort_keys = [call.args[1]["sortKey"] for call in upstream.request_sync_with_timeout.call_args_list]
        self.assertEqual(requested_sort_keys, ["recency_at", "updated_at"])
        self.assertEqual(page[0]["recencyAt"], 30)
        self.assertFalse(has_more)

    def test_live_project_upstream_initializes_before_reuse(self) -> None:
        upstream = router.Upstream("desktop-project-demo", "/demo", ["app-server"])
        upstream.proc = mock.Mock()
        upstream.proc.poll.return_value = None
        upstream.reader = io.BytesIO()
        upstream.initialized = False
        with mock.patch.object(upstream, "initialize_if_needed") as initialize:
            upstream.start()
        initialize.assert_called_once_with()


class SwitchFailureTests(RouterTestCase):
    write_fake_app_server = ProfileAndLifecycleTests.write_fake_app_server
    start_fake_upstream = ProfileAndLifecycleTests.start_fake_upstream

    def test_switch_probe_failure_keeps_the_live_old_process(self) -> None:
        upstream, old, _target, env = self.start_fake_upstream()
        old_pid = upstream.proc.pid
        policy = {"codexMode": "app-wsl", "codexModeRevision": 8}
        with mock.patch.object(upstream, "ensure"), mock.patch.object(
            upstream, "app_server_env", return_value=env
        ), mock.patch.object(router, "project_policy_for", return_value=policy), mock.patch.object(
            router, "profile_has_pending_work", return_value=False
        ), mock.patch.object(router, "resolve_upstream_codex", side_effect=RuntimeError("injected probe failure")):
            with self.assertRaisesRegex(RuntimeError, "injected probe failure"):
                upstream.ensure_policy_current()
        self.assertEqual(upstream.selection, old)
        self.assertEqual(upstream.applied_revision, 7)
        self.assertEqual(upstream.proc.pid, old_pid)
        self.assertIsNone(upstream.proc.poll())

    def test_switch_initialize_failure_restores_exact_old_selection(self) -> None:
        upstream, old, target, env = self.start_fake_upstream()
        old_pid = upstream.proc.pid
        policy = router.complete_policy_snapshot(
            {
                "globalCodexMode": "app-wsl",
                "globalCodexModeRevision": 1,
                "projectCodexMode": "legacy",
                "projectCodexModeRevision": 7,
                "codexMode": "app-wsl",
                "codexModeRevision": 7,
            }
        )
        with mock.patch.object(upstream, "ensure"), mock.patch.object(
            upstream, "app_server_env", return_value=env
        ), mock.patch.object(router, "project_policy_for", return_value=policy), mock.patch.object(
            router, "profile_has_pending_work", return_value=False
        ), mock.patch.object(router, "resolve_upstream_codex", return_value=target):
            with self.assertRaisesRegex(RuntimeError, "injected initialize failure"):
                upstream.ensure_policy_current()
        self.assertEqual(upstream.selection, old)
        self.assertEqual(upstream.applied_revision, 7)
        self.assertNotEqual(upstream.proc.pid, old_pid)
        self.assertIsNone(upstream.proc.poll())
        state = router.profile_map[upstream.profile]
        self.assertEqual(state["switchStatus"], "failed")
        self.assertEqual(state["configuredCodexMode"], "legacy")
        self.assertEqual(state["desiredCodexMode"], "app-wsl")
        self.assertEqual(state["configuredGlobalCodexMode"], "app-wsl")
        self.assertEqual(state["configuredProjectCodexMode"], "legacy")
        self.assertEqual(state["effectiveCodexMode"], "app-wsl")
        self.assertEqual(state["desiredGlobalRevision"], 1)
        self.assertEqual(state["appliedGlobalRevision"], 0)
        self.assertEqual(state["desiredPolicyToken"], policy["policyToken"])
        self.assertEqual(state["appliedPolicyToken"], upstream.applied_policy_token)
        self.assertNotEqual(state["desiredPolicyToken"], state["appliedPolicyToken"])
        self.assertEqual(state["desiredRevision"], 7)
        self.assertEqual(state["appliedRevision"], 7)
        self.assertTrue(state["activeAvailable"])

    def test_switch_double_failure_preserves_old_snapshot_and_marks_inactive(self) -> None:
        upstream, old, target, env = self.start_fake_upstream("delete-old-and-fail")
        old_token = upstream.applied_policy_token
        policy = router.complete_policy_snapshot(
            {
                "globalCodexMode": "app-wsl",
                "globalCodexModeRevision": 1,
                "projectCodexMode": "legacy",
                "projectCodexModeRevision": 7,
                "codexMode": "app-wsl",
                "codexModeRevision": 7,
            }
        )
        with mock.patch.object(upstream, "ensure"), mock.patch.object(
            upstream, "app_server_env", return_value=env
        ), mock.patch.object(router, "project_policy_for", return_value=policy), mock.patch.object(
            router, "profile_has_pending_work", return_value=False
        ), mock.patch.object(router, "resolve_upstream_codex", return_value=target):
            with self.assertRaises(RuntimeError) as raised:
                upstream.ensure_policy_current()
        self.assertIsNone(upstream.proc)
        self.assertEqual(upstream.applied_revision, 7)
        state = router.profile_map[upstream.profile]
        self.assertEqual(state["codexPath"], old.path)
        self.assertEqual(state["codexSource"], old.source)
        self.assertEqual(state["codexVersion"], old.version)
        self.assertEqual(state["configuredCodexMode"], "legacy")
        self.assertEqual(state["desiredCodexMode"], "app-wsl")
        self.assertEqual(state["configuredGlobalCodexMode"], "app-wsl")
        self.assertEqual(state["configuredProjectCodexMode"], "legacy")
        self.assertEqual(state["effectiveCodexMode"], "app-wsl")
        self.assertEqual(state["desiredGlobalRevision"], 1)
        self.assertEqual(state["appliedGlobalRevision"], 0)
        self.assertEqual(state["desiredPolicyToken"], policy["policyToken"])
        self.assertEqual(state["appliedPolicyToken"], old_token)
        self.assertNotEqual(state["desiredPolicyToken"], state["appliedPolicyToken"])
        self.assertEqual(state["desiredRevision"], 7)
        self.assertEqual(state["appliedRevision"], 7)
        self.assertEqual(state["switchStatus"], "failed")
        self.assertFalse(state["activeAvailable"])
        self.assertIn("injected initialize failure", state["lastSwitchError"])
        self.assertIn("restore failed", state["lastSwitchError"])
        self.assertIn("No such file or directory", str(raised.exception))

    def test_list_disabled_profile_is_excluded_from_global_list(self) -> None:
        root = self.project()
        self.authorize(root, local=False, listed=False)
        router.profile_map["desktop-project-project"] = {"projectRoot": str(root)}
        self.assertEqual(router.known_project_profiles(), [(router.CONTROL_PROFILE, None)])


class WrapperTests(unittest.TestCase):
    def run_wrapper(self, arguments: list[str]) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as temp_dir:
            fake_router = Path(temp_dir) / "router.py"
            fake_router.write_text("import json, sys\nprint(json.dumps(sys.argv[1:]))\n", encoding="utf-8")
            env = dict(os.environ)
            env["CODEX_DESKTOP_ROUTER"] = str(fake_router)
            return subprocess.run(
                ["sh", str(WRAPPER_PATH), *arguments],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
            )

    def test_app_server_is_detected_when_not_first_argument(self) -> None:
        result = self.run_wrapper(["-c", "features.code_mode_host=true", "app-server", "--analytics-default-enabled"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads(result.stdout),
            ["-c", "features.code_mode_host=true", "app-server", "--analytics-default-enabled"],
        )

    def test_non_app_server_uses_the_same_router_resolver(self) -> None:
        result = self.run_wrapper(["--version"])
        self.assertEqual(result.returncode, 0, result.stderr)
        arguments = json.loads(result.stdout)
        self.assertEqual(arguments[0], "--cli-cwd")
        self.assertEqual(arguments[-2:], ["--", "--version"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
