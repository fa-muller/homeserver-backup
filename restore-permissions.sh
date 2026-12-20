#!/usr/bin/env bash
# Re-applies owners, modes and symlinks from a permissions list to a restored copy.
# Usage: sudo ./restore-permissions.sh LIST TARGET_DIR

set -uo pipefail

usage() {
  printf 'Usage: %s LIST TARGET_DIR\n' "${0##*/}" >&2
  exit 2
}

next_field() {
  field=${record%%$'\t'*}
  record=${record#*$'\t'}
}

main() {
  (($# == 2)) || usage
  local list=$1 target=${2%/}
  local record field link type mode owner path applied=0 linked=0 skipped=0 failed=0
  [[ -r $list && -d $target ]] || usage

  while IFS= read -r -d '' record && IFS= read -r -d '' link; do
    next_field && type=$field
    next_field && mode=$field
    next_field && owner=$field
    next_field && owner+=:$field
    path=$target/$record
    if [[ -z $record || /$record/ == */../* ]]; then
      skipped=$((skipped + 1))
    elif [[ $type == l && ! -e $path && ! -L $path && -d ${path%/*} ]]; then
      if ln -s -- "$link" "$path" && chown -h "$owner" -- "$path"; then
        linked=$((linked + 1))
      else
        failed=$((failed + 1))
      fi
    elif [[ ($type == d || $type == f) && -e $path && ! -L $path ]]; then
      if chown "$owner" -- "$path" && chmod "$mode" -- "$path"; then
        applied=$((applied + 1))
      else
        failed=$((failed + 1))
      fi
    else
      skipped=$((skipped + 1))
    fi
  done <"$list"

  printf 'owners and modes applied: %d, symlinks created: %d, skipped: %d, failed: %d\n' \
    "$applied" "$linked" "$skipped" "$failed"
  ((failed == 0))
}

main "$@"
