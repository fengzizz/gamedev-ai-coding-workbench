#!/usr/bin/env sh
set -eu

profile="${1:-}"

case "$profile" in
  ""|/*|*/*|*".."*)
    echo "usage: ensure-profile.sh <profile-name>" >&2
    exit 2
    ;;
esac
if [ "$#" -ne 1 ]; then
  echo "usage: ensure-profile.sh <profile-name>" >&2
  exit 2
fi

runtime_root="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
shared_dir="$runtime_root/shared"
profile_dir="$runtime_root/$profile"
home_dir="$profile_dir/home"
sqlite_dir="$profile_dir/sqlite"
config_file="$home_dir/config.toml"
shared_config="$shared_dir/config.toml"

link_shared_source_if_missing() {
  source_path="$1"
  target_path="$2"
  label="$3"

  [ -e "$source_path" ] || return 0

  if [ -L "$target_path" ] || [ ! -e "$target_path" ]; then
    ln -sfn "$source_path" "$target_path"
    return 0
  fi

  echo "warning: $target_path exists and is not a symlink; leaving existing shared $label unchanged" >&2
}

link_shared_file() {
  source_path="$1"
  target_path="$2"
  label="$3"

  [ -e "$source_path" ] || return 0

  if [ -L "$target_path" ] || [ ! -e "$target_path" ]; then
    ln -sfn "$source_path" "$target_path"
    return 0
  fi

  echo "warning: $target_path exists and is not a symlink; leaving existing $label unchanged" >&2
}

write_shared_config_if_missing() {
  [ ! -e "$shared_config" ] || return 0
  tmp_file="$shared_config.tmp.$$"
  umask 077
  cat > "$tmp_file" <<EOF_CONFIG
[desktop]
runCodexInWindowsSubsystemForLinux = true
EOF_CONFIG
  mv "$tmp_file" "$shared_config"
  chmod 600 "$shared_config"
}

link_shared_config() {
  if [ -e "$config_file" ] && [ ! -L "$config_file" ]; then
    echo "error: $config_file is a private config; run migrate-shared-config.sh --apply before starting Codex Desktop" >&2
    exit 1
  fi
  ln -sfn ../../shared/config.toml "$config_file"
}

umask 077
mkdir -p "$shared_dir" "$home_dir" "$sqlite_dir"
chmod 700 "$runtime_root" "$shared_dir" "$profile_dir" "$home_dir" "$sqlite_dir"

link_shared_source_if_missing "$HOME/.codex/auth.json" "$shared_dir/auth.json" "auth.json"
link_shared_source_if_missing "$HOME/.codex/skills" "$shared_dir/skills" "skills"
write_shared_config_if_missing
link_shared_config
link_shared_file "$shared_dir/auth.json" "$home_dir/auth.json" "auth.json"
link_shared_file "$shared_dir/skills" "$home_dir/skills" "skills"

exit 0
