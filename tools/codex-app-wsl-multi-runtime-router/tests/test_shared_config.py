#!/usr/bin/env python3
from __future__ import annotations

import os
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path


PACKAGE_ROOT = Path(__file__).resolve().parents[1]
MIGRATE = PACKAGE_ROOT / "scripts" / "manage" / "migrate-shared-config.sh"
ENSURE = PACKAGE_ROOT / "scripts" / "runtime" / "ensure-profile.sh"


class SharedConfigTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.runtime = Path(self.temp.name) / "runtime"
        self.runtime.mkdir(mode=0o700)
        self.env = dict(os.environ)
        self.env["CODEX_RUNTIME_ROOT"] = str(self.runtime)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_script(self, script: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["sh", str(script), *args],
            env=self.env,
            text=True,
            capture_output=True,
            check=check,
        )

    def write_profile(self, profile: str, text: str) -> Path:
        config = self.runtime / profile / "home" / "config.toml"
        config.parent.mkdir(parents=True, mode=0o700)
        config.write_text(text, encoding="utf-8")
        return config

    def test_new_profiles_share_config_but_keep_separate_sqlite_directories(self) -> None:
        self.run_script(ENSURE, "desktop-control")
        self.run_script(ENSURE, "desktop-project-demo")
        shared = self.runtime / "shared" / "config.toml"
        control = self.runtime / "desktop-control" / "home" / "config.toml"
        project = self.runtime / "desktop-project-demo" / "home" / "config.toml"
        self.assertTrue(control.is_symlink())
        self.assertTrue(project.is_symlink())
        self.assertEqual(control.resolve(), shared.resolve())
        self.assertEqual(project.resolve(), shared.resolve())
        self.assertNotEqual(
            self.runtime / "desktop-control" / "sqlite",
            self.runtime / "desktop-project-demo" / "sqlite",
        )
        self.assertNotIn("sqlite_home", tomllib.loads(shared.read_text(encoding="utf-8")))

    def test_migration_preserves_control_settings_and_merges_project_trust(self) -> None:
        control = self.write_profile(
            "desktop-control",
            'sqlite_home = "/old/control"\nmodel = "gpt-test"\nmodel_reasoning_effort = "high"\n',
        )
        project = self.write_profile(
            "desktop-project-demo",
            'sqlite_home = "/old/project"\n\n[desktop]\nrunCodexInWindowsSubsystemForLinux = true\n\n'
            '[projects."/workspace/demo"]\ntrust_level = "trusted"\n',
        )
        result = self.run_script(MIGRATE, "--apply")
        self.assertIn("migration_result=migrated", result.stdout)
        shared = self.runtime / "shared" / "config.toml"
        value = tomllib.loads(shared.read_text(encoding="utf-8"))
        self.assertEqual(value["model"], "gpt-test")
        self.assertEqual(value["model_reasoning_effort"], "high")
        self.assertEqual(value["projects"]["/workspace/demo"]["trust_level"], "trusted")
        self.assertNotIn("sqlite_home", value)
        self.assertTrue(control.is_symlink())
        self.assertTrue(project.is_symlink())
        self.run_script(MIGRATE, "--check")
        unchanged = self.run_script(MIGRATE, "--apply")
        self.assertIn("migration_result=unchanged", unchanged.stdout)

    def test_private_control_wins_over_minimal_shared_config_created_during_upgrade(self) -> None:
        shared = self.runtime / "shared" / "config.toml"
        shared.parent.mkdir(parents=True, mode=0o700)
        shared.write_text('[desktop]\nrunCodexInWindowsSubsystemForLinux = true\n', encoding="utf-8")
        self.write_profile(
            "desktop-control",
            'sqlite_home = "/old/control"\nmodel = "gpt-control"\nmodel_reasoning_effort = "high"\n',
        )
        self.run_script(MIGRATE, "--apply")
        value = tomllib.loads(shared.read_text(encoding="utf-8"))
        self.assertEqual(value["model"], "gpt-control")
        self.assertEqual(value["model_reasoning_effort"], "high")
        self.assertNotIn("sqlite_home", value)

    def test_legacy_desktop_profile_is_also_migrated(self) -> None:
        self.write_profile("desktop-control", 'model = "gpt-control"\n')
        legacy = self.write_profile(
            "desktop",
            'sqlite_home = "/old/legacy"\n\n[desktop]\nrunCodexInWindowsSubsystemForLinux = true\n',
        )
        self.run_script(MIGRATE, "--apply")
        self.assertTrue(legacy.is_symlink())
        self.run_script(MIGRATE, "--check")

    def test_migration_refuses_to_discard_profile_only_setting(self) -> None:
        control = self.write_profile("desktop-control", 'model = "gpt-test"\n')
        project = self.write_profile("desktop-project-demo", 'model = "different"\n')
        result = self.run_script(MIGRATE, "--apply", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("settings not preserved", result.stderr)
        self.assertFalse((self.runtime / "shared" / "config.toml").exists())
        self.assertFalse(control.is_symlink())
        self.assertFalse(project.is_symlink())

    def test_migration_backup_can_restore_private_configs(self) -> None:
        original = 'sqlite_home = "/old/control"\nmodel = "gpt-test"\n'
        control = self.write_profile("desktop-control", original)
        result = self.run_script(MIGRATE, "--apply")
        backup_line = next(line for line in result.stdout.splitlines() if line.startswith("backup_dir="))
        backup_dir = backup_line.partition("=")[2]
        self.run_script(MIGRATE, "--rollback", backup_dir)
        self.assertFalse(control.is_symlink())
        self.assertEqual(control.read_text(encoding="utf-8"), original)
        self.assertFalse((self.runtime / "shared" / "config.toml").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
