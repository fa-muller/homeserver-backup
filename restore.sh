#!/usr/bin/env bash
# Copies one backed-up source back onto a Linux disk and puts back the original
# names, owners, modes and symlinks. The backup itself is only read.
#
# Usage: sudo ./restore.sh [--overwrite] [--config FILE] BACKUP_DIR SOURCE TARGET_DIR
#   BACKUP_DIR  the backup folder on the mounted drive, e.g. /mnt/backup-drive/server-backups
#   SOURCE      a source name from backup.conf, e.g. data
#   TARGET_DIR  where the files go, e.g. /mnt/data

set -uo pipefail
export LC_ALL=C

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly SCRIPT_DIR
readonly RSYNC_OPTIONS=(--recursive --times --8-bit-output)
readonly FOREIGN_FILESYSTEMS='^(vfat|msdos|exfat|ntfs|ntfs3|fuseblk)$'
readonly REQUIRED_SETTINGS=(LATEST_DIR_NAME INTERNAL_DIR_NAME PERMISSIONS_DIR_NAME RENAMED_DIR_NAME
  MARKER_FILE_NAME)

config_file=$SCRIPT_DIR/backup.conf
overwrite=0

usage() {
  printf 'Usage: %s [--overwrite] [--config FILE] BACKUP_DIR SOURCE TARGET_DIR\n' "${0##*/}" >&2
  exit 2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

# Gives entries their original names back, deepest first so that the paths in
# the list stay valid while folders above are still under their saved names.
restore_names() {
  local map=$1 target=$2 safe original parent index slashes restored=0 skipped=0
  local -a safes=() originals=()
  [[ -f $map ]] || return 0
  while IFS= read -r -d '' safe && IFS= read -r -d '' original; do
    safes+=("$safe")
    originals+=("$original")
  done <"$map"

  while read -r _ index; do
    safe=${safes[index]}
    original=${originals[index]}
    parent=$target
    [[ $safe != */* ]] || parent=$target/${safe%/*}
    if [[ -z $original || $original == */* || $original == . || $original == .. || /$safe/ == */../* ]]; then
      skipped=$((skipped + 1))
    elif [[ ! -e $target/$safe && ! -L $target/$safe ]]; then
      skipped=$((skipped + 1))
    elif [[ -e $parent/$original || -L $parent/$original ]] &&
      ! { ((overwrite)) && [[ -f $target/$safe && -f $parent/$original && ! -L $parent/$original ]]; }; then
      skipped=$((skipped + 1))
    elif mv -f -- "$target/$safe" "$parent/$original"; then
      restored=$((restored + 1))
    else
      skipped=$((skipped + 1))
    fi
  done < <(
    for index in "${!safes[@]}"; do
      slashes=${safes[index]//[!\/]/}
      printf '%s %s\n' "${#slashes}" "$index"
    done | sort -k1,1nr
  )
  printf 'original names put back: %d, left as saved: %d\n' "$restored" "$skipped"
  ((skipped == 0))
}

main() {
  local backup source target from internal first fstype setting different status=0
  while (($# > 0)) && [[ $1 == --* ]]; do
    case $1 in
      --overwrite) overwrite=1 ;;
      --config)
        (($# >= 2)) || usage
        config_file=$2
        shift
        ;;
      *) usage ;;
    esac
    shift
  done
  (($# == 3)) || usage
  backup=${1%/}
  source=$2
  target=${3%/}

  ((EUID == 0)) || die "run as root (sudo), to set owners and modes"
  [[ -r $config_file ]] || die "cannot read settings file: $config_file"
  # shellcheck source=backup.conf.example
  source "$config_file" || die "settings file has errors: $config_file"
  for setting in "${REQUIRED_SETTINGS[@]}"; do
    declare -p "$setting" &>/dev/null || die "setting $setting is missing in $config_file"
  done

  [[ -f $backup/$MARKER_FILE_NAME ]] || die "$backup is not a backup folder ($MARKER_FILE_NAME is missing)"
  from=$backup/$LATEST_DIR_NAME/$source
  internal=$backup/$LATEST_DIR_NAME/$INTERNAL_DIR_NAME
  [[ -d $from ]] || die "no source named $source in $backup/$LATEST_DIR_NAME"
  [[ -d $target ]] || die "target folder does not exist: $target"
  first=$(find "$target" -mindepth 1 -maxdepth 1 -not -name lost+found -print -quit) || die "cannot read $target"
  [[ -z $first ]] || ((overwrite)) ||
    die "$target is not empty; use --overwrite to replace files in it with the backed-up versions"
  fstype=$(findmnt --noheadings --output FSTYPE --target "$target") || fstype=''
  if [[ $fstype =~ $FOREIGN_FILESYSTEMS ]]; then
    printf 'WARNING: %s is %s, which cannot hold Linux owners, modes or symlinks.\n' "$target" "$fstype" >&2
  fi

  printf 'copying %s -> %s\n' "$from" "$target"
  rsync "${RSYNC_OPTIONS[@]}" --info=progress2 -- "$from/" "$target/" || die "copying failed; nothing was renamed yet, start again"
  different=$(rsync "${RSYNC_OPTIONS[@]}" --dry-run --out-format='%i %n' -- "$from/" "$target/" | grep -c '^>f')
  ((different == 0)) || die "$different files differ from the backup after copying; start again"

  restore_names "$internal/$RENAMED_DIR_NAME/$source.list" "$target" || status=1
  if [[ -f $internal/$PERMISSIONS_DIR_NAME/$source.list ]]; then
    bash "$SCRIPT_DIR/restore-permissions.sh" "$internal/$PERMISSIONS_DIR_NAME/$source.list" "$target" || status=1
  else
    printf 'WARNING: no permissions list for %s; owners and modes were not restored\n' "$source" >&2
    status=1
  fi
  if ((status == 0)); then
    printf 'restore of %s finished\n' "$source"
  else
    printf 'restore of %s finished with problems, see above\n' "$source" >&2
  fi
  return "$status"
}

main "$@"
