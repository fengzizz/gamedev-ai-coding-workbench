#!/usr/bin/env sh
set -eu

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
router="${CODEX_DESKTOP_ROUTER:-$runtime_root/codex-desktop-router.py}"

contains_app_server=0
for arg in "$@"; do
  if [ "$arg" = "app-server" ]; then
    contains_app_server=1
    break
  fi
done

if [ "$contains_app_server" -eq 1 ]; then
  if [ ! -f "$router" ]; then
    echo "Codex Desktop router not found: $router" >&2
    exit 1
  fi
  exec python3 "$router" "$@"
fi

if [ ! -f "$router" ]; then
  echo "Codex Desktop router not found: $router" >&2
  exit 1
fi
exec python3 "$router" --cli-cwd "$PWD" -- "$@"
