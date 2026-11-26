#!/bin/sh
hook_bin="$HOME/.git-hook/bin"
new_path="$hook_bin"
old_path=${PATH-}
path_more=1
while [ "$path_more" -eq 1 ]; do
  case "$old_path" in
    *:*)
      path_item=${old_path%%:*}
      old_path=${old_path#*:}
      ;;
    *)
      path_item=$old_path
      path_more=0
      ;;
  esac
  [ "$path_item" = "$hook_bin" ] && continue
  new_path="$new_path:$path_item"
done
PATH=$new_path
export PATH
unset hook_bin new_path old_path path_item path_more
