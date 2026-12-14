#!/usr/bin/env python3
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


PACKAGE_ROOT = Path(__file__).resolve().parents[1]
POLICY_COMMAND = PACKAGE_ROOT / "scripts/manage/project-policy.sh"
ROUTER_PATH = PACKAGE_ROOT / "scripts/runtime/codex-desktop-router.py"


def load_router():
    spec = importlib.util.spec_from_file_location("codex_desktop_router_policy_test", ROUTER_PATH)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


class ProjectPolicyMigrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.runtime_root = Path(self.temp.name) / "runtime"
        self.project_root = Path(self.temp.name) / "project"
        self.state_dir = self.runtime_root / "router-state"
        self.state_dir.mkdir(parents=True)
        self.project_root.mkdir()
        self.policy_file = self.state_dir / "project-policy.json"
        self.v1_policy = {
            "schemaVersion": 1,
            "projects": {
                str(self.project_root): {
                    "allowLocalCodex": True,
                    "allowEnvHook": False,
                    "listEnabled": False,
                }
            },
        }
        self.policy_file.write_text(json.dumps(self.v1_policy, indent=2) + "\n", encoding="utf-8")
        self.original_bytes = self.policy_file.read_bytes()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_policy(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        env["CODEX_RUNTIME_ROOT"] = str(self.runtime_root)
        return subprocess.run(
            [str(POLICY_COMMAND), *arguments],
            env=env,
            text=True,
            capture_output=True,
            check=True,
        )

    def test_workspace_registration_keeps_execution_policy(self) -> None:
        root = str(self.project_root)
        args = ("--project-root", root)
        before = json.loads(self.run_policy("show").stdout)["projects"]
        self.run_policy("register-workspace", *args)
        saved = self.policy_file.read_bytes()
        self.run_policy("register-workspace", *args)
        self.assertEqual(saved, self.policy_file.read_bytes())
        shown = json.loads(self.run_policy("show", *args).stdout)
        self.assertEqual(shown["registeredProjectRoots"], [root])
        self.assertEqual(shown["projects"], before)
        self.run_policy("unregister-workspace", *args)
        shown = json.loads(self.run_policy("show").stdout)
        self.assertEqual(shown["registeredProjectRoots"], [])
        self.assertEqual(shown["projects"], before)

    def test_show_normalizes_v1_without_writing(self) -> None:
        first = self.run_policy("show", "--project-root", str(self.project_root))
        second = self.run_policy("show", "--project-root", str(self.project_root))
        shown = json.loads(first.stdout)
        entry = shown["projects"][str(self.project_root)]
        self.assertEqual(3, shown["schemaVersion"])
        self.assertEqual("project-policy", shown["globalCodexMode"])
        self.assertEqual(0, shown["globalCodexModeRevision"])
        self.assertEqual("legacy", entry["codexMode"])
        self.assertEqual(1, entry["codexModeRevision"])
        self.assertEqual((True, False, False), (
            entry["allowLocalCodex"], entry["allowEnvHook"], entry["listEnabled"]
        ))
        self.assertEqual(first.stdout, second.stdout)
        self.assertEqual(self.original_bytes, self.policy_file.read_bytes())

    def test_first_mutation_persists_v3_and_repeat_is_idempotent(self) -> None:
        arguments = (
            "set", "--project-root", str(self.project_root),
            "--local-codex", "allow", "--env-hook", "deny", "--global-list", "disable",
        )
        self.run_policy(*arguments)
        first = json.loads(self.policy_file.read_text(encoding="utf-8"))
        self.run_policy(*arguments)
        second = json.loads(self.policy_file.read_text(encoding="utf-8"))
        first_entry = first["projects"][str(self.project_root)]
        second_entry = second["projects"][str(self.project_root)]
        self.assertEqual(3, first["schemaVersion"])
        self.assertEqual("project-policy", first["globalCodexMode"])
        self.assertEqual(0, first["globalCodexModeRevision"])
        self.assertEqual("legacy", first_entry["codexMode"])
        self.assertEqual(1, first_entry["codexModeRevision"])
        self.assertEqual((True, False, False), (
            first_entry["allowLocalCodex"], first_entry["allowEnvHook"], first_entry["listEnabled"]
        ))
        first_entry.pop("updatedAt")
        second_entry.pop("updatedAt")
        self.assertEqual(first_entry, second_entry)

    def test_router_reads_v1_as_legacy_revision_one(self) -> None:
        router = load_router()
        router.PROJECT_POLICY_FILE = self.policy_file
        policy = router.project_policy_for(str(self.project_root))
        self.assertEqual("legacy", policy["codexMode"])
        self.assertEqual(1, policy["codexModeRevision"])
        self.assertTrue(policy["allowLocalCodex"])
        self.assertFalse(policy["allowEnvHook"])
        self.assertFalse(policy["listEnabled"])
        self.assertEqual("project-policy", policy["globalCodexMode"])
        self.assertEqual("legacy", policy["projectCodexMode"])
        self.assertEqual("legacy", policy["codexMode"])
        self.assertTrue(policy["policyToken"])

    def test_v2_normalizes_to_project_policy_without_changing_project_mode(self) -> None:
        self.policy_file.write_text(json.dumps({
            "schemaVersion": 2,
            "projects": {
                str(self.project_root): {
                    "allowLocalCodex": True,
                    "allowEnvHook": False,
                    "listEnabled": True,
                    "codexMode": "project-local",
                    "codexModeRevision": 4,
                }
            },
        }) + "\n", encoding="utf-8")
        shown = json.loads(self.run_policy("show").stdout)
        self.assertEqual(3, shown["schemaVersion"])
        self.assertEqual("project-policy", shown["globalCodexMode"])
        self.assertEqual("project-local", shown["projects"][str(self.project_root)]["codexMode"])
        self.assertEqual(4, shown["projects"][str(self.project_root)]["codexModeRevision"])

    def test_rejected_preflight_preserves_policy(self):
        router_script = self.runtime_root / "codex-desktop-router.py"
        router_script.write_text("#!/bin/sh\necho rejected >&2\nexit 1\n")
        router_script.chmod(0o700)
        for args in (("switch-global",), ("switch-codex", "--project-root", str(self.project_root))):
            with self.subTest(args=args), self.assertRaises(subprocess.CalledProcessError) as error:
                self.run_policy(*args, "--mode", "app-wsl")
            self.assertIn("rejected", error.exception.stderr)
            self.assertEqual(self.policy_file.read_bytes(), self.original_bytes)

    def test_global_switch_is_atomic_idempotent_and_overrides_effective_mode(self) -> None:
        router_script = self.runtime_root / "codex-desktop-router.py"
        router_script.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        router_script.chmod(0o700)
        self.run_policy("switch-global", "--mode", "app-wsl")
        first = json.loads(self.policy_file.read_text(encoding="utf-8"))
        self.run_policy("switch-global", "--mode", "app-wsl")
        second = json.loads(self.policy_file.read_text(encoding="utf-8"))
        self.assertEqual("app-wsl", first["globalCodexMode"])
        self.assertEqual(1, first["globalCodexModeRevision"])
        self.assertEqual(1, second["globalCodexModeRevision"])
        router = load_router()
        router.PROJECT_POLICY_FILE = self.policy_file
        effective = router.project_policy_for(str(self.project_root))
        self.assertEqual("legacy", effective["projectCodexMode"])
        self.assertEqual("app-wsl", effective["codexMode"])
        app_token = effective["policyToken"]
        self.run_policy("switch-global", "--mode", "project-policy")
        restored = router.project_policy_for(str(self.project_root))
        self.assertEqual("legacy", restored["codexMode"])
        self.assertNotEqual(app_token, restored["policyToken"])


if __name__ == "__main__":
    unittest.main()
