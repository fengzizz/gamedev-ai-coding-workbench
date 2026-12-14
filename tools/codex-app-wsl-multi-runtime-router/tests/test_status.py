#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


PACKAGE_ROOT = Path(__file__).resolve().parent.parent


class StatusToolTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.temp_dir = tempfile.TemporaryDirectory()
        cls.root = Path(cls.temp_dir.name)
        cls.runtime = cls.root / "runtime"
        cls.project = cls.root / "project"
        cls.project.mkdir()
        subprocess.run(
            [
                "sh",
                str(PACKAGE_ROOT / "scripts/manage/install-runtime.sh"),
                "--runtime-root",
                str(cls.runtime),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        cls.run_program(cls.runtime / "ensure-profile.sh", "desktop-control")

    @classmethod
    def tearDownClass(cls) -> None:
        cls.temp_dir.cleanup()

    @classmethod
    def run_program(cls, program: Path, *args: str, strict: bool = False) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env.update(
            CODEX_RUNTIME_ROOT=str(cls.runtime),
            CODEX_ROUTER_STATUS_SKIP_WINDOWS="1",
            CODEX_CLI_PATH="SENTINEL_ENV_VALUE",
            WSLENV="SENTINEL_WSLENV_VALUE",
        )
        command = [str(program), *args]
        if strict:
            command.append("--strict")
        return subprocess.run(command, env=env, capture_output=True, text=True, check=False)

    def write_fixture(
        self,
        *,
        schema: int,
        mode: str = "legacy",
        revision: int = 0,
        global_mode: str = "project-policy",
        global_revision: int = 0,
        profile: dict[str, object] | None = None,
    ) -> None:
        entry: dict[str, object] = {
            "allowLocalCodex": True,
            "allowEnvHook": False,
            "listEnabled": True,
        }
        if schema in {2, 3}:
            entry.update(codexMode=mode, codexModeRevision=revision)
        policy = {"schemaVersion": schema, "projects": {str(self.project): entry}}
        if schema == 3:
            policy.update(globalCodexMode=global_mode, globalCodexModeRevision=global_revision)
        profiles = {} if profile is None else {"desktop-fixture": profile | {"projectRoot": str(self.project)}}
        self.write_private_json("project-policy.json", policy)
        self.write_private_json("profile-map.json", profiles)

    def write_private_json(self, name: str, value: object) -> None:
        path = self.runtime / "router-state" / name
        path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
        path.chmod(0o600)

    def status(self, *, strict: bool = True) -> subprocess.CompletedProcess[str]:
        return self.run_program(self.runtime / "desktop-router-status.sh", strict=strict)

    def assert_no_sentinels(self, output: str) -> None:
        self.assertNotIn("SENTINEL_ENV_VALUE", output)
        self.assertNotIn("SENTINEL_WSLENV_VALUE", output)
        self.assertNotIn("SENTINEL_TOKEN", output)
        self.assertNotIn("SENTINEL_REQUEST_BODY", output)

    def test_optional_cli_probe_and_version_drift(self):
        self.write_fixture(schema=3)
        script = self.runtime / "codex-desktop-router.py"
        manifest = self.runtime / "router-state/runtime-manifest.json"
        self.addCleanup(script.write_bytes, script.read_bytes())
        self.addCleanup(manifest.write_bytes, manifest.read_bytes())
        spy = self.root / "calls"
        candidate = {"ok": True, "source": "public-control", "version": "codex-cli 1.0.0",
                     "path": "/example/new/codex", "channel": "manual-stable"}
        response = {"public": candidate, "managed": {"ok": False, "reason": "invalid"}}
        script.write_text(f"""#!/bin/sh
test "$1" = --probe-public-selection || exit 2
echo called >> '{spy}'
echo SENTINEL_TOKEN >&2
echo '{json.dumps(response)}'
""")
        metadata = json.loads(manifest.read_text())
        metadata["files"][script.name]["sha256"] = hashlib.sha256(script.read_bytes()).hexdigest()
        manifest.write_text(json.dumps(metadata))
        self.assertEqual(self.status().returncode, 0)
        self.assertFalse(spy.exists())
        status = self.runtime / "desktop-router-status.sh"
        for args, path, channel, changed in (
            (["--strict", "--probe-cli"], "/example/old/codex", "manual-stable", "true"),
            (["--probe-cli", "--strict"], candidate["path"], "manual-stable", "false"),
            (["--probe-cli"], candidate["path"], None, "unknown"),
        ):
            control = {"codexPath": path, "codexSource": "public-control", "codexVersion": candidate["version"]}
            if channel:
                control["codexChannel"] = channel
            self.write_private_json("profile-map.json", {"desktop-control": control})
            result = self.run_program(status, *args)
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("cli_probe_status=managed ok=false", result.stdout)
            self.assertIn("selection_changed=" + changed, result.stdout)
            self.assert_no_sentinels(result.stdout + result.stderr)
        for args in (["--probe-cli", "--probe-cli"], ["--bad-flag"]):
            self.assertNotEqual(self.run_program(status, *args).returncode, 0)
        self.assertEqual(len(spy.read_text().splitlines()), 3)

    def test_schema_v1_and_v2_not_started(self) -> None:
        cases = ((1, "legacy", 0), (2, "app-wsl", 1))
        for schema, mode, revision in cases:
            with self.subTest(schema=schema):
                self.write_fixture(schema=schema, mode=mode, revision=revision)
                result = self.status()
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertIn(f"mode={mode} desired_revision={revision}", result.stdout)
                self.assertIn("switch_status=not-started", result.stdout)
                self.assertIn("runtime_status=ok", result.stdout)
                self.assert_no_sentinels(result.stdout + result.stderr)

    def test_applied_pending_and_drift_are_not_strict_errors(self) -> None:
        fixtures = (
            (
                "applied",
                "app-wsl",
                2,
                {"configuredCodexMode": "app-wsl", "appliedRevision": 2, "switchStatus": "applied", "codexSource": "app-wsl", "codexVersion": "0.150.0"},
            ),
            (
                "pending",
                "app-wsl",
                3,
                {"configuredCodexMode": "legacy", "appliedRevision": 2, "switchStatus": "pending", "pendingReason": "SENTINEL_REQUEST_BODY", "codexSource": "project-local", "codexVersion": "0.148.0"},
            ),
            (
                "drift",
                "auto",
                4,
                {"configuredCodexMode": "app-wsl", "appliedRevision": 3, "switchStatus": "applied", "codexSource": "app-wsl", "codexVersion": "0.150.0"},
            ),
        )
        for label, mode, revision, profile in fixtures:
            with self.subTest(label=label):
                self.write_fixture(schema=2, mode=mode, revision=revision, profile=profile)
                result = self.status()
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertIn(f"switch_status={profile['switchStatus']}", result.stdout)
                self.assertIn("runtime_status=ok", result.stdout)
                if label == "pending":
                    self.assertIn("reason=profile-busy", result.stdout)
                if label == "drift":
                    self.assertIn("Codex mode revision drift", result.stdout)
                self.assert_no_sentinels(result.stdout + result.stderr)

    def test_failed_is_strict_error_and_free_text_is_redacted(self) -> None:
        self.write_fixture(
            schema=2,
            mode="app-wsl",
            revision=5,
            profile={
                "configuredCodexMode": "legacy",
                "appliedRevision": 4,
                "switchStatus": "failed",
                "lastSwitchError": "SENTINEL_TOKEN SENTINEL_REQUEST_BODY",
                "codexSource": "project-local",
                "codexVersion": "0.148.0",
            },
        )
        strict_result = self.status()
        self.assertEqual(1, strict_result.returncode)
        self.assertIn("reason=upstream-switch-failed", strict_result.stdout)
        self.assertIn("runtime_status=error", strict_result.stdout)
        self.assert_no_sentinels(strict_result.stdout + strict_result.stderr)

        nonstrict_result = self.status(strict=False)
        self.assertEqual(0, nonstrict_result.returncode)
        self.assertIn("runtime_status=error", nonstrict_result.stdout)
        self.assert_no_sentinels(nonstrict_result.stdout + nonstrict_result.stderr)

    def test_schema_v3_failed_global_override_reports_distinct_modes_without_free_text(self) -> None:
        self.write_fixture(
            schema=3,
            mode="project-local",
            revision=7,
            global_mode="app-wsl",
            global_revision=1,
            profile={
                "configuredCodexMode": "project-local",
                "configuredGlobalCodexMode": "app-wsl",
                "configuredProjectCodexMode": "project-local",
                "effectiveCodexMode": "app-wsl",
                "desiredGlobalRevision": 1,
                "appliedGlobalRevision": 0,
                "desiredPolicyToken": "SENTINEL_TOKEN",
                "appliedPolicyToken": "old-token",
                "appliedRevision": 7,
                "switchStatus": "failed",
                "lastSwitchError": "SENTINEL_REQUEST_BODY",
                "activeAvailable": False,
                "codexSource": "project-local",
                "codexVersion": "0.148.0",
            },
        )
        result = self.status()
        self.assertEqual(1, result.returncode)
        self.assertIn("global_codex_status=mode=app-wsl revision=1", result.stdout)
        self.assertIn("global_mode=app-wsl", result.stdout)
        self.assertIn("project_mode=project-local", result.stdout)
        self.assertIn("effective_mode=app-wsl", result.stdout)
        self.assertIn("switch_status=failed", result.stdout)
        self.assertIn("reason=upstream-switch-failed", result.stdout)
        self.assertIn("runtime_status=error", result.stdout)
        self.assert_no_sentinels(result.stdout + result.stderr)

    def test_invalid_schema_is_strict_error(self) -> None:
        self.write_private_json("project-policy.json", {"schemaVersion": 4, "projects": {}})
        self.write_private_json("profile-map.json", {})
        result = self.status()
        self.assertEqual(1, result.returncode)
        self.assertIn("project policy is invalid", result.stdout)
        self.assertIn("runtime_status=error", result.stdout)
        self.assert_no_sentinels(result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
