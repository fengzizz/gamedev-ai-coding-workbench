#!/usr/bin/env bash
# Sourced by the managed Bash login entry.
case ${BASH_EXECUTION_STRING-} in
    'PATH="$HOME/.local/share/codex/desktop-cli/public/current:${CODEX_INSTALL_DIR:-$HOME/.local/bin}'*'; export PATH; if ! command -v '*'; fi; exec '*)
        ;;
    *) return 0 ;;
esac

_codex_desktop_wsl_wrapper="$(dirname -- "${BASH_SOURCE[0]}")/codex-desktop-wrapper.sh"
exec() {
    if [ "$#" -gt 1 ] && [ "$1" = codex ]; then
        local argument
        for argument in "${@:2}"; do
            if [ "$argument" = app-server ]; then
                if [ ! -x "$_codex_desktop_wsl_wrapper" ]; then
                    printf '%s\n' "Codex Desktop WSL Router is not installed: $_codex_desktop_wsl_wrapper" >&2
                    exit 126
                fi
                shift
                CODEX_RUNTIME_ROOT="$(dirname -- "$_codex_desktop_wsl_wrapper")"
                CODEX_ROUTER_DESKTOP_ENTRY=wsl-login
                export CODEX_RUNTIME_ROOT CODEX_ROUTER_DESKTOP_ENTRY
                unset CODEX_DESKTOP_ROUTER
                builtin exec "$_codex_desktop_wsl_wrapper" "$@"
            fi
        done
    fi
    builtin exec "$@"
}
