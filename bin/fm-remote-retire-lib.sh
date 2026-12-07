#!/usr/bin/env bash
# Shared forced remote secondmate retirement helper.
#
# Single owner of the symlink-safe writable-tree preparation run inside a
# validated remote secondmate home before recursive deletion so read-only
# entries (such as mode 0500 directories or 0400 files) do not stop removal
# halfway.
#
# No side effects on source. Safe under set -eu and stock Bash 3.2.

# Prepare a validated directory tree for recursive removal by restoring owner
# permissions on read-only directories and files inside it without following
# symlinks. Bounded to 8 passes so nested unreadable (0000) directories unlock
# level-by-level on both GNU and BSD find, while normal or 0500 trees finish in
# one pass.
fm_remote_retire_make_tree_writable() {  # <abs-dir>
  local dir=$1 pass=0
  case "$dir" in
    /*) ;;
    *) return 1 ;;
  esac
  [ "$dir" != "/" ] || return 1
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  while [ "$pass" -lt 8 ]; do
    if find -P "$dir" -type d ! -perm -0700 -exec chmod u+rwx -- {} \; 2>/dev/null; then
      break
    fi
    pass=$((pass + 1))
  done
  find -P "$dir" -type f ! -perm -0200 -exec chmod u+w -- {} + 2>/dev/null || true
}
