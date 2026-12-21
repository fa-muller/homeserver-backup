#!/usr/bin/env bash
# Builds a folder on the drive that shows the backup as it was at a given date.
# It consists of hard links to files already on the drive and takes almost no space.
#
# Usage: sudo ./time-machine.sh [--config FILE] BACKUP_DIR DATE
#   BACKUP_DIR  the backup folder on the mounted drive, e.g. /mnt/backup-drive/server-backups
#   DATE        2026-12-21 (end of that day), "2026-12-21 14:30", or the name of a dated folder

set -uo pipefail
export LC_ALL=C

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly SCRIPT_DIR
readonly REQUIRED_SETTINGS=(LATEST_DIR_NAME LOGS_DIR_NAME TIME_MACHINE_DIR_NAME MARKER_FILE_NAME
  DAMAGED_DIR_SUFFIX TIMESTAMP_FORMAT WORK_DIR LOCK_FILE)
readonly DATE_PATTERN='^([0-9]{4}-[0-9]{2}-[0-9]{2})([ _]([0-9]{2}):?([0-9]{2})(:?([0-9]{2}))?)?$'
readonly DIR_NAME_PATTERN='^[A-Za-z0-9._-]+$'
readonly RUN_ID_PATTERN='^[0-9][0-9A-Za-z._-]*$'
readonly COPYING_PATTERN='^[0-9-]+ [0-9:]+ copying [^ ]+: '
readonly RESULT_OK_PATTERN='^[0-9-]+ [0-9:]+ RESULT: OK'
readonly ABSENT=-

# Prints the files a run added. They are recorded only in its log.
# shellcheck disable=SC2016
readonly AWK_ADDED='
$0 ~ copying { sub(/^.*\//, ""); folder = $0; next }
/^>f\+\+\+\+\+\+\+\+\+ / { print absent "\t" folder "/" substr($0, 13) }'

# The first mention of a path after the wanted date tells where its content is now.
# shellcheck disable=SC2016
readonly AWK_LOCATE='
{
  tab = index($0, "\t")
  origin = substr($0, 1, tab - 1)
  path = substr($0, tab + 1)
  if (path in seen) next
  seen[path] = 1
  if (origin == absent) next
  if (origin != current) {
    if (current != "" && close(out "/" current) != 0) exit 1
    current = origin
  }
  print path > (out "/" origin)
}
END { if (current != "" && close(out "/" current) != 0) exit 1 }'

config_file=$SCRIPT_DIR/backup.conf
backup=''
work_dir=''
run=''
later_runs=()

usage() {
  printf 'Usage: %s [--config FILE] BACKUP_DIR DATE\n' "${0##*/}" >&2
  exit 2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  [[ -z $work_dir ]] || rm -rf -- "${work_dir:?}"
}

load_config() {
  local setting
  [[ -r $config_file ]] || die "cannot read settings file: $config_file"
  # shellcheck source=backup.conf.example
  source "$config_file" || die "settings file has errors: $config_file"
  for setting in "${REQUIRED_SETTINGS[@]}"; do
    [[ -n ${!setting:-} ]] || die "setting $setting is missing in $config_file"
  done
  [[ $TIME_MACHINE_DIR_NAME =~ $DIR_NAME_PATTERN && $TIME_MACHINE_DIR_NAME != . && $TIME_MACHINE_DIR_NAME != .. &&
    $TIME_MACHINE_DIR_NAME != "$LATEST_DIR_NAME" && $TIME_MACHINE_DIR_NAME != "$LOGS_DIR_NAME" ]] ||
    die "setting TIME_MACHINE_DIR_NAME must be a plain folder name of its own"
}

# Sets REPLY to the given date in the form used for run names.
parse_date() {
  [[ $1 =~ $DATE_PATTERN ]] || die "cannot read the date '$1'; write it like 2026-12-21 or \"2026-12-21 14:30\""
  REPLY=$(date -d "${BASH_REMATCH[1]} ${BASH_REMATCH[3]:-23}:${BASH_REMATCH[4]:-59}:${BASH_REMATCH[6]:-59}" \
    +"$TIMESTAMP_FORMAT") || die "there is no such date: $1"
}

# Sets run to the last run up to $1 and later_runs to those after it, oldest first.
find_runs() {
  local cutoff=$1 entry id
  for entry in "$backup/$LOGS_DIR_NAME"/*.log; do
    id=${entry##*/}
    id=${id%.log}
    [[ $id =~ $RUN_ID_PATTERN ]] || continue
    # Runs that stopped before copying changed nothing.
    grep -qE -- "$COPYING_PATTERN" "$entry" || continue
    if [[ $id > $cutoff ]]; then later_runs+=("$id"); else run=$id; fi
  done
  [[ -n $run ]] || die "there was no backup yet at that date; the first one is ${later_runs[0]:-still to be made}"

  for entry in "$backup"/[0-9]*/; do
    id=${entry%/}
    id=${id##*/}
    [[ $id > $run && $id != *"$DAMAGED_DIR_SUFFIX" && -d $entry ]] || continue
    [[ " ${later_runs[*]} " == *" $id "* ]] ||
      die "the log of run $id is missing or incomplete; without it, files added later cannot be told apart"
  done
}

# Prints "origin<TAB>path" for every change after the wanted run, then for latest/.
# Names on the drive cannot contain tabs or line breaks.
list_origins() {
  local id
  for id in "${later_runs[@]}"; do
    if [[ -d $backup/$id ]]; then
      find "$backup/$id" -type f -printf "$id\t%P\n" || return 1
    fi
    awk -v copying="$COPYING_PATTERN" -v absent="$ABSENT" "$AWK_ADDED" "$backup/$LOGS_DIR_NAME/$id.log" || return 1
  done
  find "$backup/$LATEST_DIR_NAME" -type f -printf "$LATEST_DIR_NAME\t%P\n"
}

link_files() {
  local target=$1 list origin
  for list in "$work_dir/origins"/*; do
    origin=${list##*/}
    printf 'linking %d files from %s\n' "$(wc -l <"$list")" "$origin"
    tr '\n' '\0' <"$list" |
      (cd -- "$backup/$origin" && xargs -0 cp --link --parents --target-directory="$target" --) || return 1
  done
}

main() {
  local target partial expected linked
  while (($# > 0)) && [[ $1 == --* ]]; do
    if [[ $1 != --config ]] || (($# < 2)); then
      usage
    fi
    config_file=$2
    shift 2
  done
  (($# == 2)) || usage
  backup=${1%/}

  ((EUID == 0)) || die "run as root (sudo)"
  load_config
  [[ -f $backup/$MARKER_FILE_NAME ]] || die "$backup is not a backup folder ($MARKER_FILE_NAME is missing)"
  backup=$(cd -- "$backup" && pwd -P) || die "cannot open $1"
  parse_date "$2"

  exec {lock_fd}>>"$LOCK_FILE" || die "cannot open lock file $LOCK_FILE"
  flock --nonblock "$lock_fd" || die "a backup is running; try again when it has finished"
  find_runs "$REPLY"

  target=$backup/$TIME_MACHINE_DIR_NAME/$run
  partial=$target.partial
  if [[ -e $target ]]; then
    printf 'already there: %s\n' "$target"
    return 0
  fi
  grep -qE -- "$RESULT_OK_PATTERN" "$backup/$LOGS_DIR_NAME/$run.log" ||
    printf 'WARNING: run %s did not end with RESULT: OK; the folder shows what it left on the drive\n' "$run" >&2

  trap cleanup EXIT
  trap 'exit 130' INT TERM HUP
  work_dir=$(mktemp -d "$WORK_DIR/homeserver-backup.XXXXXX") || die "cannot create a work folder in $WORK_DIR"
  mkdir -- "$work_dir/origins" || die "cannot create a folder in $work_dir"
  list_origins >"$work_dir/list" || die "cannot list the files on the drive"
  awk -v out="$work_dir/origins" -v absent="$ABSENT" "$AWK_LOCATE" "$work_dir/list" ||
    die "cannot evaluate the files on the drive"
  expected=$(cat -- "$work_dir/origins"/* | wc -l)
  ((expected > 0)) || die "run $run left no files on the drive"

  # Left by an attempt that was stopped. Its files are extra names for files kept elsewhere.
  rm -rf -- "${backup:?}/${TIME_MACHINE_DIR_NAME:?}/${run:?}.partial" || die "cannot remove $partial"
  mkdir -p -- "$partial" || die "cannot create $partial"
  link_files "$partial" || die "could not link every file; start again"
  linked=$(find "$partial" -type f | wc -l)
  ((linked == expected)) || die "$linked of $expected files were linked; start again"
  mv --no-target-directory -- "$partial" "$target" || die "cannot rename $partial"
  sync --file-system -- "$target"
  printf 'the backup as of run %s: %s\n' "$run" "$target"
}

main "$@"
