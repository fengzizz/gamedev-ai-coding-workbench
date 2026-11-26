"""Smoke test the Desktop shell command and the reversible login entry."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

runtime = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(runtime))
import desktop_router_login as entry

with tempfile.TemporaryDirectory() as scratch:
    home = Path(scratch)
    profile = home / ".profile"
    profile.write_text("# Existing user setup\n")
    before = profile.read_bytes()
    with patch.object(Path, "home", return_value=home), patch.object(entry, "windows_state", return_value={}):
        entry.enable(runtime)
        entry.enable(runtime)
        assert entry.inspect(runtime, check_windows=False) == ("wsl-login", "enabled")

        stock = home / "stock"
        stock.mkdir()
        exe = stock / "codex"
        exe.write_text('#!/bin/sh\nprintf "stock:%s\\n" "$*"\n')
        exe.chmod(0o700)
        wrapper = runtime / "codex-desktop-wrapper.sh"
        contents = wrapper.read_bytes()
        try:
            wrapper.write_text('#!/bin/sh\nprintf "%s:%s\\n" "$CODEX_ROUTER_DESKTOP_ENTRY" "$*"\n')
            command = (
                'PATH="$HOME/.local/share/codex/desktop-cli/public/current:'
                '${CODEX_INSTALL_DIR:-$HOME/.local/bin}:$PATH"; export PATH; '
                'if ! command -v codex >/dev/null; then exit 127; fi; exec codex'
            )
            env = {**os.environ, "HOME": str(home), "CODEX_INSTALL_DIR": str(stock)}
            env["PATH"] = str(stock) + ":" + env["PATH"]
            assert subprocess.check_output(["bash", "-lc", command + " --version"], env=env, text=True).strip() == "stock:--version"
            args = " -c features.code_mode_host=true app-server --analytics-default-enabled"
            assert subprocess.check_output(["bash", "-lc", command + args], env=env, text=True).strip() == "wsl-login:" + args.strip()
            assert subprocess.check_output(["bash", "-lc", "exec " + str(exe) + " app-server"], env=env, text=True).strip() == "stock:app-server"
        finally:
            wrapper.write_bytes(contents)
            entry.disable(runtime)
        assert profile.read_bytes() == before
