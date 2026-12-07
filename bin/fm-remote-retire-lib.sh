#!/usr/bin/env bash
# Shared forced remote secondmate retirement-resume marker and safe
# read-only-tree preparation helpers.
#
# Single owner of:
# - the fm-remote-retire.v1 retirement-in-progress record written outside a
#   remote secondmate home immediately before forced home deletion begins;
# - its canonical path derivation and fail-closed validation;
# - the symlink-safe writable-tree preparation run inside a validated remote
#   secondmate home before recursive deletion so read-only entries (such as
#   mode 0500 directories or 0400 files) do not stop removal halfway.
#
# Record path:
#   <canonical-parent-of-home>/.fm-remote-retire.<sha256(canonical-home)>
# Record schema (mode 0600, regular non-symlink file, no NUL bytes, each field
# present exactly once, no unexpected lines):
#   schema=fm-remote-retire.v1
#   id=<secondmate-id>
#   home=<canonical-home-path>
#   remote_root=<canonical-remote-root-path>
#
# No side effects on source. Safe under set -eu and stock Bash 3.2.

fm_remote_retire_sha256() {  # <text>
  local hash=''
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$1" | shasum -a 256 | awk '{print $1}') || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$1" | sha256sum | awk '{print $1}') || return 1
  else
    return 1
  fi
  case "$hash" in
    ''|*[!0-9a-fA-F]*) return 1 ;;
  esac
  [ "${#hash}" -eq 64 ] || return 1
  printf '%s\n' "$hash"
}

fm_remote_retire_canonical_target_path() {  # <abs-target-home>
  local target=$1 parent base parent_real
  case "$target" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$target" in
    *$'\n'*|*$'\r'*) return 1 ;;
  esac
  case "/$target/" in
    */../*|*/./*) return 1 ;;
  esac
  while [ "$target" != "/" ] && [ "${target%/}" != "$target" ]; do
    target=${target%/}
  done
  [ "$target" != "/" ] || return 1
  parent=${target%/*}
  [ -n "$parent" ] || parent=/
  base=${target##*/}
  [ -n "$base" ] && [ "$base" != "." ] && [ "$base" != ".." ] || return 1
  parent_real=$(CDPATH='' cd -- "$parent" 2>/dev/null && pwd -P) || return 1
  if [ "$parent_real" = "/" ]; then
    printf '/%s\n' "$base"
  else
    printf '%s/%s\n' "$parent_real" "$base"
  fi
}

fm_remote_retire_marker_path() {  # <abs-target-home>
  local canonical parent_real hash
  canonical=$(fm_remote_retire_canonical_target_path "$1") || return 1
  parent_real=${canonical%/*}
  [ -n "$parent_real" ] || parent_real=/
  hash=$(fm_remote_retire_sha256 "$canonical") || return 1
  if [ "$parent_real" = "/" ]; then
    printf '/.fm-remote-retire.%s\n' "$hash"
  else
    printf '%s/.fm-remote-retire.%s\n' "$parent_real" "$hash"
  fi
}

fm_remote_retire_marker_write() {  # <id> <canonical-home> <canonical-root>
  local id=$1 home=$2 root=$3 marker tmp
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$home" in /*) ;; *) return 1 ;; esac
  case "$root" in /*) ;; *) return 1 ;; esac
  case "$home$root" in *$'\n'*|*$'\r'*) return 1 ;; esac
  marker=$(fm_remote_retire_marker_path "$home") || return 1
  if [ -L "$marker" ] || { [ -e "$marker" ] && [ ! -f "$marker" ]; }; then
    return 1
  fi
  tmp=$(umask 077; mktemp "${marker}.tmp.XXXXXX") || return 1
  if ! {
    printf 'schema=fm-remote-retire.v1\n'
    printf 'id=%s\n' "$id"
    printf 'home=%s\n' "$home"
    printf 'remote_root=%s\n' "$root"
  } > "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
  printf '%s\n' "$marker"
}

fm_remote_retire_marker_matches() {  # <marker-file> <expected-id> <expected-home> <expected-root>
  local file=$1 expected_id=$2 expected_home=$3 expected_root=$4
  local line schema='' rec_id='' rec_home='' rec_root=''
  local schema_count=0 id_count=0 home_count=0 root_count=0
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  [ "$(wc -c < "$file")" -eq "$(LC_ALL=C tr -d '\0' < "$file" | wc -c)" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      schema=*)
        schema_count=$((schema_count + 1))
        schema=${line#schema=}
        ;;
      id=*)
        id_count=$((id_count + 1))
        rec_id=${line#id=}
        ;;
      home=*)
        home_count=$((home_count + 1))
        rec_home=${line#home=}
        ;;
      remote_root=*)
        root_count=$((root_count + 1))
        rec_root=${line#remote_root=}
        ;;
      *)
        return 1
        ;;
    esac
  done < "$file"
  [ "$schema_count" -eq 1 ] || return 1
  [ "$id_count" -eq 1 ] || return 1
  [ "$home_count" -eq 1 ] || return 1
  [ "$root_count" -eq 1 ] || return 1
  [ "$schema" = fm-remote-retire.v1 ] || return 1
  [ "$rec_id" = "$expected_id" ] || return 1
  [ "$rec_home" = "$expected_home" ] || return 1
  [ "$rec_root" = "$expected_root" ] || return 1
}

fm_remote_retire_marker_remove_if_matches() {  # <expected-id> <target-home> <remote-root>
  local id=$1 target=$2 root=$3 canonical_home canonical_root marker
  canonical_home=$(fm_remote_retire_canonical_target_path "$target") || return 0
  canonical_root=$(CDPATH='' cd -- "$root" 2>/dev/null && pwd -P) || return 0
  marker=$(fm_remote_retire_marker_path "$canonical_home") || return 0
  if fm_remote_retire_marker_matches "$marker" "$id" "$canonical_home" "$canonical_root"; then
    rm -f -- "$marker"
  fi
}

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
