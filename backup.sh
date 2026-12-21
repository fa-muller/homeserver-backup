#!/usr/bin/env bash
# Incremental backup of local folders to an external drive. See README.md.
#
# Functions report their own failures; errexit is only a backstop.
# shellcheck disable=SC2310,SC2311

set -euo pipefail
export LC_ALL=C

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly SCRIPT_DIR
readonly RSYNC_BASE_OPTIONS=(--recursive --times --8-bit-output --no-human-readable)
# rsync prints %i as a fixed-width field; the name starts two columns after it.
readonly ITEMIZE_FORMAT='%i %n'
readonly ITEMIZE_WIDTH=11
readonly RSYNC_INTERRUPTED=20
readonly RSYNC_PARTIAL=23
readonly RSYNC_VANISHED=24
readonly RSYNC_DELETE_LIMIT=25
readonly OUTPUT_FAILED=98
readonly RSYNC_DELETE_LIMIT_MESSAGE='Deletions stopped due to --max-delete limit'
readonly WORK_DIR_PREFIX=homeserver-backup
readonly RENAMED_JOB_SUFFIX=.renamed
readonly DROP_CACHES_FILE=/proc/sys/vm/drop_caches
readonly NAME_PATTERN='^[a-z][a-z0-9_]*$'
readonly DIR_NAME_PATTERN='^[A-Za-z0-9._-]+$'
readonly RUN_ID_PATTERN='^[0-9][0-9A-Za-z._-]*[0-9A-Za-z_-]$'
readonly REQUIRED_SETTINGS=(SOURCES REQUIRED_MOUNTS DATABASES DRIVE_UUID DRIVE_LABEL MOUNT_POINT
  MOUNT_FSTYPE MOUNT_OPTIONS UNMOUNT_WHEN_DONE UNMOUNT_ATTEMPTS BACKUP_DIR_NAME LATEST_DIR_NAME
  LOGS_DIR_NAME INTERNAL_DIR_NAME DATABASES_DIR_NAME PERMISSIONS_DIR_NAME MARKER_FILE_NAME
  DAMAGED_DIR_SUFFIX TIMESTAMP_FORMAT VERIFY MAX_DELETIONS MIN_FREE_GB WORK_DIR LOCK_FILE
  LOG_SAMPLE_LINES RENAME_UNSUPPORTED RENAME_REPLACEMENT RENAMED_DIR_NAME)
readonly REQUIRED_TOOLS=(rsync find awk tee tr sort sed grep wc df date stat cp mv ln sha1sum flock blkid
  findmnt mountpoint mount umount mktemp sync tail sleep)

# A name Windows cannot store: the NTFS driver refuses it (windows_names).
# shellcheck disable=SC2016
readonly AWK_UNSUPPORTED='
function unsupported(path,   parts, count, i, part, stem) {
  count = split(path, parts, "/")
  for (i = 1; i <= count; i++) {
    part = parts[i]
    if (part == "" || part == ".") continue
    if (part ~ /[<>:"|?*\\]/ || part ~ /[\001-\037]/ || part ~ /[ .]$/) return 1
    stem = toupper(part)
    sub(/\..*$/, "", stem)
    if (stem ~ /^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$/) return 1
  }
  return 0
}'

# Sorts the lines of a dry-run comparison into one file per kind of finding.
# shellcheck disable=SC2016
readonly AWK_CLASSIFY='
{
  flags = substr($0, 1, width)
  path = substr($0, width + 2)
  sub(/^\.\//, "", path)
  if (flags ~ /^\*deleting/) kind = "extra"
  else if (flags ~ /^>f/ || flags ~ /^c/) {
    if (unsupported(path)) kind = "unsupported"
    else if (flags ~ /^>fc\.\./) kind = "corrupt"
    else kind = "missing"
  } else next
  file = out "." kind
  print path >> file
  used[file] = 1
}
END {
  for (file in used) if (close(file) != 0) exit 1
}'

# shellcheck disable=SC2016
readonly AWK_REFUSED='
/^(>f|cd)/ {
  path = substr($0, width + 2)
  if (unsupported(path)) print path
}'

# Prints each entry whose own name the drive refuses and whose folders above it are fine.
# shellcheck disable=SC2016
readonly AWK_REFUSED_ROOTS='
/^(>f|cd)/ {
  path = substr($0, width + 2)
  sub(/\/$/, "", path)
  count = split(path, parts, "/")
  prefix = ""
  for (i = 1; i <= count; i++) {
    prefix = (i == 1) ? parts[1] : prefix "/" parts[i]
    if (unsupported(parts[i])) {
      if (!(prefix in seen)) { seen[prefix] = 1; print prefix }
      break
    }
  }
}'

# shellcheck disable=SC2016
readonly AWK_COPIED='
/^>f/ {
  path = substr($0, width + 2)
  sub(/^\.\//, "", path)
  if (!unsupported(path)) print path
}'

config_file=$SCRIPT_DIR/backup.conf
dry_run=0
allow_deletions=0
log_file=''
log_broken=0
pending_log=''
work_dir=''
staging_dir=''
backup_root=''
latest_dir=''
logs_dir=''
run_id=''
run_dir=''
drive_ready=0
drive_absent=0
started=0
warnings=0
errors=0
copy_start=0
plan_deletions=0
plan_bytes=0
job_failures=0
source_names=()
source_paths=()
job_names=()
job_paths=()
internal_excludes=()
job_options=()
declare -A planned_deletions=()
declare -A copy_recorded=()
declare -A job_dest=()

usage() {
  cat <<EOF
Usage: ${0##*/} [--dry-run] [--allow-deletions] [--config FILE]

  --dry-run          show what a run would copy and move to history; write nothing to the drive.
                     Without the drive, show what a first backup would copy
  --allow-deletions  continue even if more than MAX_DELETIONS items would move to history
  --config FILE      settings file (default: backup.conf next to this script)
EOF
}

# Never fails: a lost terminal or a full drive must not stop the cleanup.
log() {
  local line
  line="$(date '+%F %T') $*"
  if [[ -n $log_file ]]; then
    printf '%s\n' "$line" >>"$log_file" || log_broken=1
  else
    pending_log+="$line"$'\n'
  fi
  printf '%s\n' "$line" || true
}

warn() {
  warnings=$((warnings + 1))
  log "WARNING: $*"
}

fail() {
  errors=$((errors + 1))
  log "ERROR: $*"
}

die() {
  fail "$*"
  exit 1
}

count_lines() {
  if [[ -f $1 ]]; then
    sort -u -- "$1" | wc -l
  else
    printf '0\n'
  fi
}

# Full list goes to the log file, the first LOG_SAMPLE_LINES lines to the terminal.
log_list() {
  local file=$1 line shown=0
  sort -u -- "$file" | sed 's/^/    /' >>"$log_file" || log_broken=1
  while IFS= read -r line && ((shown < LOG_SAMPLE_LINES)); do
    printf '    %s\n' "$line" || true
    shown=$((shown + 1))
  done < <(sort -u -- "$file")
  printf '    (full list in the log)\n' || true
}

parse_args() {
  while (($# > 0)); do
    case $1 in
      --dry-run) dry_run=1 ;;
      --allow-deletions) allow_deletions=1 ;;
      --config)
        (($# >= 2)) || {
          usage >&2
          exit 2
        }
        config_file=$2
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        exit 2
        ;;
    esac
    shift
  done
}

load_config() {
  local setting
  [[ -r $config_file ]] || die "cannot read settings file: $config_file"
  # shellcheck source=backup.conf.example
  source "$config_file" || die "settings file has errors: $config_file"
  for setting in "${REQUIRED_SETTINGS[@]}"; do
    declare -p "$setting" &>/dev/null || die "setting $setting is missing in $config_file"
  done
}

# True if path $1 is $2 or lies below it.
is_inside() {
  [[ $1/ == "$2"/* ]]
}

validate_config() {
  local setting entry name path
  for setting in MOUNT_POINT MOUNT_FSTYPE WORK_DIR LOCK_FILE TIMESTAMP_FORMAT; do
    [[ -n ${!setting} ]] || die "setting $setting is empty"
  done
  for setting in BACKUP_DIR_NAME LATEST_DIR_NAME LOGS_DIR_NAME INTERNAL_DIR_NAME \
    DATABASES_DIR_NAME PERMISSIONS_DIR_NAME RENAMED_DIR_NAME MARKER_FILE_NAME DAMAGED_DIR_SUFFIX; do
    [[ ${!setting} =~ $DIR_NAME_PATTERN && ${!setting} != . && ${!setting} != .. ]] ||
      die "setting $setting must be a plain file name, got '${!setting}'"
  done
  for setting in MAX_DELETIONS MIN_FREE_GB LOG_SAMPLE_LINES UNMOUNT_ATTEMPTS; do
    [[ ${!setting} =~ ^[0-9]+$ ]] || die "setting $setting must be a whole number"
  done
  ((UNMOUNT_ATTEMPTS >= 1)) || die "setting UNMOUNT_ATTEMPTS must be at least 1"
  [[ -n $DRIVE_UUID || -n $DRIVE_LABEL ]] || die "set DRIVE_UUID or DRIVE_LABEL"
  [[ $MOUNT_POINT == /?* && $WORK_DIR == /?* ]] || die "MOUNT_POINT and WORK_DIR must be absolute paths"
  [[ $VERIFY == changed || $VERIFY == full || $VERIFY == off ]] || die "VERIFY must be changed, full or off"
  [[ $UNMOUNT_WHEN_DONE == yes || $UNMOUNT_WHEN_DONE == no ]] || die "UNMOUNT_WHEN_DONE must be yes or no"
  [[ $RENAME_UNSUPPORTED == yes || $RENAME_UNSUPPORTED == no ]] || die "RENAME_UNSUPPORTED must be yes or no"
  [[ $RENAME_REPLACEMENT =~ ^[A-Za-z0-9_-]+$ ]] || die "RENAME_REPLACEMENT must consist of letters, digits, _ or -"
  [[ $INTERNAL_DIR_NAME != *"$RENAMED_JOB_SUFFIX" ]] || die "INTERNAL_DIR_NAME must not end in $RENAMED_JOB_SUFFIX"

  ((${#SOURCES[@]} > 0)) || die "SOURCES is empty"
  for entry in "${SOURCES[@]}"; do
    name=${entry%%=*}
    path=${entry#*=}
    path=${path%/}
    [[ $entry == *=* && $name =~ $NAME_PATTERN ]] || die "bad SOURCES entry '$entry' (want name=/path)"
    [[ $path == /?* ]] || die "source $name needs an absolute path below /"
    [[ " ${source_names[*]} " != *" $name "* ]] || die "source name $name is used twice"
    [[ $name != "$INTERNAL_DIR_NAME" ]] || die "source name $name collides with INTERNAL_DIR_NAME"
    ! is_inside "$MOUNT_POINT" "$path" || die "MOUNT_POINT must not be inside source $name"
    ! is_inside "$path" "$MOUNT_POINT" || die "source $name must not be inside MOUNT_POINT"
    ! is_inside "$WORK_DIR" "$path" || die "WORK_DIR must not be inside source $name"
    source_names+=("$name")
    source_paths+=("$path")
  done
  for entry in "${DATABASES[@]}"; do
    name=${entry%%=*}
    [[ $entry == *=?* && $name =~ $NAME_PATTERN ]] || die "bad DATABASES entry '$entry' (want name=container)"
  done
}

check_environment() {
  local tool
  ((EUID == 0)) || die "run as root (sudo), to read every file and mount the drive"
  for tool in "${REQUIRED_TOOLS[@]}"; do
    command -v "$tool" >/dev/null || die "required program not found: $tool"
  done
  if ((${#DATABASES[@]} > 0)); then
    command -v docker >/dev/null || die "DATABASES is set but docker was not found"
  fi
}

acquire_lock() {
  exec {lock_fd}>>"$LOCK_FILE" || die "cannot open lock file $LOCK_FILE"
  flock --nonblock "$lock_fd" || die "another backup is already running"
}

# Left behind by a run that was killed; may hold a database dump. Safe to remove
# while the lock is held.
remove_stale_work_dirs() {
  find "$WORK_DIR" -mindepth 1 -maxdepth 1 -type d -name "$WORK_DIR_PREFIX.??????" -exec rm -rf -- {} + ||
    warn "could not remove an old work folder in $WORK_DIR"
}

# An unmounted or empty source would look like "everything was deleted".
folder_ready() {
  local name=$1 path=$2 mount first
  for mount in "${REQUIRED_MOUNTS[@]}"; do
    mountpoint --quiet -- "$mount" || {
      fail "$mount is not mounted; refusing to treat it as empty"
      return 1
    }
  done
  [[ -d $path ]] || {
    fail "source $name is not a folder: $path"
    return 1
  }
  first=$(find "$path" -mindepth 1 -maxdepth 1 -print -quit) && [[ -n $first ]] || {
    fail "source $name is empty or unreadable: $path"
    return 1
  }
}

check_sources() {
  local index
  for index in "${!source_names[@]}"; do
    folder_ready "${source_names[index]}" "${source_paths[index]}" || exit 1
  done
}

mount_drive() {
  local token device mounted_at options first
  if [[ -n $DRIVE_UUID ]]; then token="UUID=$DRIVE_UUID"; else token="LABEL=$DRIVE_LABEL"; fi
  device=$(blkid --cache-file /dev/null --match-token "$token" --output device) || {
    ((dry_run)) || die "backup drive not found ($token); is it plugged in?"
    drive_absent=1
    log "the backup drive is not plugged in: showing what a first backup would copy"
    return 0
  }
  [[ $device != *$'\n'* ]] || die "more than one drive matches $token; set DRIVE_UUID"

  mounted_at=$(findmnt --noheadings --output TARGET --source "$device" || true)
  if [[ $mounted_at == "$MOUNT_POINT" ]]; then
    # Mounted again so that MOUNT_OPTIONS are certain to apply.
    umount -- "$MOUNT_POINT" || die "$MOUNT_POINT is in use; close whatever uses the drive and start again"
  elif [[ -n $mounted_at ]]; then
    die "$device is already mounted at ${mounted_at//$'\n'/, }; unmount it first"
  fi
  mkdir -p -- "$MOUNT_POINT" || die "cannot create $MOUNT_POINT"
  first=$(find "$MOUNT_POINT" -mindepth 1 -maxdepth 1 -print -quit) || die "cannot read $MOUNT_POINT"
  [[ -z $first ]] || die "$MOUNT_POINT is not empty; refusing to mount over it"
  # The lock is closed for mount: a FUSE driver would keep it for as long as the drive is mounted.
  mount -t "$MOUNT_FSTYPE" ${MOUNT_OPTIONS:+-o "$MOUNT_OPTIONS"} -- "$device" "$MOUNT_POINT" {lock_fd}>&- ||
    die "could not mount $device; if Windows did not eject it cleanly, run chkdsk there"
  drive_ready=1

  mountpoint --quiet -- "$MOUNT_POINT" || die "$MOUNT_POINT is not a mount point"
  options=$(findmnt --noheadings --output OPTIONS --target "$MOUNT_POINT") || die "cannot inspect $MOUNT_POINT"
  [[ ,$options, == *,rw,* ]] ||
    die "the drive is mounted read-only; run chkdsk on Windows and eject it properly"
  log "drive $device mounted at $MOUNT_POINT"
}

prepare_work_dir() {
  work_dir=$(mktemp -d "$WORK_DIR/$WORK_DIR_PREFIX.XXXXXX") || die "cannot create a work folder in $WORK_DIR"
  staging_dir=$work_dir/staging
  mkdir -- "$staging_dir" "$work_dir/empty" || die "cannot create folders in $work_dir"
  local name
  job_names=("${source_names[@]}")
  job_paths=("${source_paths[@]}")
  for name in "${source_names[@]}"; do
    job_dest[$name]=$name
  done
  job_dest[$INTERNAL_DIR_NAME]=$INTERNAL_DIR_NAME
}

open_log() {
  local new_log=$1
  printf '%s' "$pending_log" >"$new_log" || die "cannot write the log file $new_log"
  log_file=$new_log
  pending_log=''
}

prepare_target() {
  local rsync_version=''
  backup_root=$MOUNT_POINT/$BACKUP_DIR_NAME
  latest_dir=$backup_root/$LATEST_DIR_NAME
  logs_dir=$backup_root/$LOGS_DIR_NAME
  if [[ -e $backup_root && ! -f $backup_root/$MARKER_FILE_NAME ]]; then
    die "$backup_root exists but was not created by this tool ($MARKER_FILE_NAME is missing)"
  fi
  run_id=$(date +"$TIMESTAMP_FORMAT") || die "TIMESTAMP_FORMAT is not valid"
  [[ $run_id =~ $RUN_ID_PATTERN ]] || die "TIMESTAMP_FORMAT gives an unusable folder name: '$run_id'"

  if ((dry_run)); then
    open_log "$work_dir/dry-run.log"
  else
    if [[ ! -e $backup_root ]]; then
      mkdir -- "$backup_root" || die "cannot create $backup_root"
      printf 'Backup target of homeserver-backup. Do not remove.\n' >"$backup_root/$MARKER_FILE_NAME" ||
        die "cannot write to $backup_root"
    fi
    mkdir -p -- "$latest_dir" "$logs_dir" || die "cannot create folders in $backup_root"
    [[ ! -e $backup_root/$run_id && ! -e $logs_dir/$run_id.log ]] ||
      die "a run named $run_id already exists; start again in a moment"
    run_dir=$backup_root/$run_id
    open_log "$logs_dir/$run_id.log"
    log "log file: $log_file"
  fi
  read -r rsync_version < <(rsync --version) || true
  log "settings: $config_file, verify: $VERIFY, $rsync_version"
  log "sources: ${SOURCES[*]}"
}

dump_database() {
  local container=$1 target=$2 ending
  # shellcheck disable=SC2016  # expanded by the shell inside the container
  docker exec "$container" sh -c 'exec pg_dumpall --clean --if-exists -U "$POSTGRES_USER"' \
    </dev/null >"$target" 2>>"$log_file" || return 1
  ending=$(tail -n 5 -- "$target") || return 1
  [[ $ending == *'dump complete'* ]]
}

dump_databases() {
  local entry name container target
  ((${#DATABASES[@]} > 0)) || return 0
  mkdir -- "$staging_dir/$DATABASES_DIR_NAME" || die "cannot create the dump folder"
  for entry in "${DATABASES[@]}"; do
    name=${entry%%=*}
    container=${entry#*=}
    target=$staging_dir/$DATABASES_DIR_NAME/$name.sql
    log "dumping database $name from container $container"
    if dump_database "$container" "$target"; then
      log "database $name dumped: $(wc -c <"$target") bytes"
    else
      fail "database dump of $name failed; the previous dump stays in $LATEST_DIR_NAME/"
      rm -f -- "$target"
      internal_excludes+=("--exclude=/$DATABASES_DIR_NAME/$name.sql")
    fi
  done
}

# Owner, group, mode and symlink target of every entry: NTFS keeps none of them.
write_permissions() {
  local index name target
  mkdir -- "$staging_dir/$PERMISSIONS_DIR_NAME" || die "cannot create the permissions folder"
  for index in "${!source_names[@]}"; do
    name=${source_names[index]}
    target=$staging_dir/$PERMISSIONS_DIR_NAME/$name.list
    log "recording owners and modes of $name"
    find "${source_paths[index]}" -mindepth 1 -printf '%y\t%m\t%U\t%G\t%P\0%l\0' >"$target" 2>>"$log_file" ||
      warn "some entries of $name could not be read for the permissions list"
  done
}

set_job_options() {
  local name=$1 source=${1%"$RENAMED_JOB_SUFFIX"} pattern list
  job_options=()
  if [[ $name == "$INTERNAL_DIR_NAME" ]]; then
    # Dumps and lists are rewritten every run; compare content so unchanged ones stay put.
    job_options=(--checksum "${internal_excludes[@]}")
    return 0
  fi
  list=EXCLUDE_$source
  if declare -p "$list" &>/dev/null; then
    local -n patterns=$list
    for pattern in "${patterns[@]}"; do
      job_options+=("--exclude=$pattern")
    done
  fi
  if [[ $name == *"$RENAMED_JOB_SUFFIX" ]]; then
    local -n rules=renamed_rules_$source
    job_options+=(--copy-links "${rules[@]}")
  elif declare -p "rename_excludes_$source" &>/dev/null; then
    local -n excludes=rename_excludes_$source
    job_options+=("${excludes[@]}")
  fi
}

# rsync prints control characters in names as \#ooo. Sets REPLY to the real name.
decode_rsync_name() {
  local rest=$1 out='' before char
  while [[ $rest == *'\#'[0-7][0-7][0-7]* ]]; do
    before=${rest%%'\#'[0-7][0-7][0-7]*}
    rest=${rest:${#before}+2}
    printf -v char '%b' "\\0${rest:0:3}"
    out+=$before$char
    rest=${rest:3}
  done
  REPLY=$out$rest
}

# Sets REPLY to $1 quoted for an rsync pattern that contains wildcards.
escape_pattern() {
  REPLY=${1//\\/\\\\}
  REPLY=${REPLY//\*/\\*}
  REPLY=${REPLY//\?/\\?}
  REPLY=${REPLY//\[/\\[}
}

# Sets REPLY to an rsync pattern matching exactly $1. Without wildcard
# characters rsync compares literally and a backslash must stay as it is.
exact_pattern() {
  if [[ $1 == *['*?[']* ]]; then
    escape_pattern "$1"
  else
    REPLY=$1
  fi
}

# Sets REPLY to a name the drive accepts, derived from $1; unchanged if $1 is fine.
safe_name() {
  local name=$1 stem
  name=${name//[<>:\"|?*\\]/$RENAME_REPLACEMENT}
  name=${name//[$'\001'-$'\037']/$RENAME_REPLACEMENT}
  while [[ $name == *[\ .] ]]; do
    name=${name%?}
  done
  [[ -n $name ]] || name=$RENAME_REPLACEMENT
  stem=${name%%.*}
  if [[ ${stem^^} =~ ^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$ ]]; then
    name=$RENAME_REPLACEMENT$name
  fi
  REPLY=$name
}

# Sets REPLY to the name $1 gets on the drive. $2 is the folder of the link
# tree it goes into, $3 the server folder it comes from; a name already taken
# in either gets a short hash of the original name appended.
assign_name() {
  local base=$1 link_parent=$2 server_parent=$3 hash stem extension=''
  safe_name "$base"
  [[ $REPLY != "$base" ]] || return 0
  if [[ -e $link_parent/$REPLY || -L $link_parent/$REPLY || -e $server_parent/$REPLY || -L $server_parent/$REPLY ]]; then
    hash=$(printf '%s' "$base" | sha1sum) || return 1
    stem=$REPLY
    if [[ $REPLY == ?*.* ]]; then
      extension=.${REPLY##*.}
      stem=${REPLY%.*}
    fi
    REPLY=$stem~${hash:0:6}$extension
  fi
}

# Builds a tree of links that shows the entries of one source whose names the
# drive refuses under names it accepts. Records the original names in $4 and
# fills the rsync rules that keep the two copies of that source apart.
build_renamed_tree() {
  local name=$1 path=$2 tree=$3 map=$4
  local root type inner entry parent base safe_parent safe_entry root_safe root_type prefix part
  local -a parts
  local -A safe_dir=()
  local -n excludes=rename_excludes_$name rules=renamed_rules_$name
  while IFS= read -r root; do
    decode_rsync_name "$root"
    root=$REPLY
    root_safe=''
    root_type=''
    parent=''
    [[ $root != */* ]] || parent=${root%/*}
    mkdir -p -- "$tree/$parent" || return 1
    while IFS= read -r -d '' type && IFS= read -r -d '' inner; do
      entry=$root${inner:+/$inner}
      parent=''
      [[ $entry != */* ]] || parent=${entry%/*}
      base=${entry##*/}
      safe_parent=$parent
      [[ -z $parent || -z ${safe_dir[k$parent]+set} ]] || safe_parent=${safe_dir[k$parent]}
      [[ $type == d || $type == f ]] || continue
      assign_name "$base" "$tree/$safe_parent" "$path/$parent" || return 1
      safe_entry=${safe_parent:+$safe_parent/}$REPLY
      if [[ $type == d ]]; then
        mkdir -- "$tree/$safe_entry" || return 1
        safe_dir[k$entry]=$safe_entry
      else
        ln -s -- "$path/$entry" "$tree/$safe_entry" || return 1
      fi
      if [[ -z $inner ]]; then
        root_safe=$safe_entry
        root_type=$type
      fi
      if [[ $REPLY != "$base" ]]; then
        printf '%s\0%s\0' "$safe_entry" "$base" >>"$map" || return 1
        printf '%s  <-  %s\n' "$safe_entry" "${entry@Q}" >>"$work_dir/renamed.$name.txt" || return 1
      fi
    done < <(find "$path/$root" -printf '%y\0%P\0')
    [[ -n $root_safe ]] || continue

    exact_pattern "$root"
    excludes+=("--exclude=/$REPLY")
    exact_pattern "$root_safe"
    excludes+=("--exclude=/$REPLY")
    prefix=''
    IFS=/ read -r -a parts <<<"$root_safe"
    for part in "${parts[@]:0:${#parts[@]}-1}"; do
      prefix+=$part
      exact_pattern "$prefix"
      rules+=("--include=/$REPLY/")
      prefix+=/
    done
    escape_pattern "$root_safe"
    if [[ $root_type == d ]]; then
      rules+=("--include=/$REPLY/***")
    else
      rules+=("--include=/$REPLY")
    fi
  done <"$work_dir/renamed.$name.roots"
  rules+=("--exclude=*")
}

# Entries whose names the drive refuses are saved under an accepted name by a
# second job per source, which copies them from a tree of links.
prepare_renames() {
  local index name path status
  [[ $RENAME_UNSUPPORTED == yes ]] || return 0
  mkdir -- "$staging_dir/$RENAMED_DIR_NAME" || die "cannot create the folder for the name lists"
  for index in "${!source_names[@]}"; do
    name=${source_names[index]}
    path=${source_paths[index]}
    set_job_options "$name"
    status=0
    rsync "${RSYNC_BASE_OPTIONS[@]}" "${job_options[@]}" --dry-run --out-format="$ITEMIZE_FORMAT" \
      "$path/" "$work_dir/empty/" >"$work_dir/list.$name" 2>>"$log_file" || status=$?
    rsync_status_ok "$status" "listing $name" || die "cannot list the entries of $name"
    awk -v width="$ITEMIZE_WIDTH" "$AWK_UNSUPPORTED$AWK_REFUSED_ROOTS" "$work_dir/list.$name" \
      >"$work_dir/renamed.$name.roots" || die "cannot evaluate the entries of $name"
    [[ -s $work_dir/renamed.$name.roots ]] || continue

    declare -ga "rename_excludes_$name" "renamed_rules_$name"
    mkdir -- "$work_dir/renamed.$name" || die "cannot create a work folder for $name"
    build_renamed_tree "$name" "$path" "$work_dir/renamed.$name" "$staging_dir/$RENAMED_DIR_NAME/$name.list" ||
      die "could not prepare the entries of $name that need another name"
    job_names+=("$name$RENAMED_JOB_SUFFIX")
    job_paths+=("$work_dir/renamed.$name")
    job_dest[$name$RENAMED_JOB_SUFFIX]=$name
    log "$(count_lines "$work_dir/renamed.$name.txt") names in $name are not allowed on the drive; saved as (original after the arrow):"
    log_list "$work_dir/renamed.$name.txt"
  done
}

# $3 = partial: rsync could not handle some files, which is expected when names
# are refused by the drive and is then judged by the verification.
rsync_status_ok() {
  local status=$1 what=$2 partial=${3:-}
  case $status in
    0) return 0 ;;
    "$RSYNC_VANISHED") warn "$what: some files disappeared from the server while rsync ran" ;;
    "$RSYNC_INTERRUPTED") die "$what: interrupted" ;;
    "$RSYNC_PARTIAL")
      if [[ $partial == partial && $VERIFY != off ]]; then
        warn "$what: rsync could not handle some files (details above and in the log)"
      else
        fail "$what: rsync reported errors (details above and in the log)"
        return 1
      fi
      ;;
    "$RSYNC_DELETE_LIMIT")
      fail "$what: more items disappeared from the server than planned; the rest stays in $LATEST_DIR_NAME/"
      return 1
      ;;
    "$OUTPUT_FAILED")
      fail "$what: rsync's output could not be written"
      return 1
      ;;
    *)
      fail "$what: rsync failed with status $status"
      return 1
      ;;
  esac
}

plan_job() {
  local name=$1 path=$2 status=0 deletions files bytes
  local out=$work_dir/plan.$name target=$latest_dir/${job_dest[$name]}
  [[ -d $latest_dir ]] || target=$work_dir/empty
  set_job_options "$name"
  rsync "${RSYNC_BASE_OPTIONS[@]}" "${job_options[@]}" --dry-run --delete --stats \
    --out-format="$ITEMIZE_FORMAT" "$path/" "$target/" >"$out" 2>>"$log_file" || status=$?
  rsync_status_ok "$status" "planning $name" || return 1
  deletions=$(grep -c '^\*deleting' "$out" || true)
  files=$(grep -c '^>f' "$out" || true)
  bytes=$(awk -F ': ' '/^Total transferred file size/ { printf "%.0f\n", $2 }' "$out") && [[ $bytes =~ ^[0-9]+$ ]] || {
    fail "planning $name: could not read rsync's summary"
    return 1
  }
  planned_deletions[$name]=$deletions
  plan_deletions=$((plan_deletions + deletions))
  plan_bytes=$((plan_bytes + bytes))
  log "plan for $name: $files files to copy ($bytes bytes), $deletions items to move to history"
  if ((deletions > 0)); then
    grep '^\*deleting' "$out" | sed 's/^\*deleting *//' >"$out.deletions" || true
  fi
  # A real run reports these after copying; a dry run has only the plan to go by.
  if ((dry_run)); then
    awk -v width="$ITEMIZE_WIDTH" "$AWK_UNSUPPORTED$AWK_REFUSED" "$out" >"$out.refused" || true
    report_finding warn "$out.refused" "items in $name would NOT be backed up: Windows cannot store their names. Rename them on the server"
  fi
}

check_plan() {
  local name available needed
  if ((plan_deletions > MAX_DELETIONS && ! allow_deletions)); then
    fail "$plan_deletions items would move from $LATEST_DIR_NAME/ to history, more than MAX_DELETIONS=$MAX_DELETIONS"
    for name in "${job_names[@]}"; do
      [[ ! -f $work_dir/plan.$name.deletions ]] || log_list "$work_dir/plan.$name.deletions"
    done
    die "nothing was changed; if this is expected, start again with --allow-deletions"
  fi
  ((! drive_absent)) || return 0
  available=$(df --output=avail --block-size=1 -- "$MOUNT_POINT" | tail -n 1) || die "cannot read free space"
  available=${available//[[:space:]]/}
  needed=$((plan_bytes + MIN_FREE_GB * 1024 * 1024 * 1024))
  ((available >= needed)) ||
    die "not enough space on the drive: $available bytes free, $needed needed including the MIN_FREE_GB reserve"
}

# Runs rsync, shows its output, appends it to the log and saves it in $1.
rsync_logged() {
  local out=$1 status
  shift
  rm -f -- "$out.status"
  {
    if rsync "$@" 2>&1; then status=0; else status=$?; fi
    printf '%s\n' "$status" >"$out.status"
  } | tee --output-error=warn -a -- "$log_file" "$out" || return "$OUTPUT_FAILED"
  status=$(<"$out.status") && [[ -n $status ]] || return "$OUTPUT_FAILED"
  return "$status"
}

# The only function that changes latest/. Whatever it replaces or removes there
# is moved into the given history folder; nothing is deleted. Two calls into
# the same history folder must cover different files: a second call could
# replace a file the first one moved there.
mirror() {
  local name=$1 path=$2 out=$3 history=$4
  shift 4
  rsync_logged "$out" "${RSYNC_BASE_OPTIONS[@]}" "$@" \
    --backup --backup-dir="$history/${job_dest[$name]}" --out-format="$ITEMIZE_FORMAT" \
    "$path/" "$latest_dir/${job_dest[$name]}/"
}

unverified_list() {
  printf '%s\n' "$logs_dir/unverified-$1.list"
}

# Adds the files an rsync run copies ($2 is its output) to the list of copies
# that still need a checksum. The list lives on the drive and is written before
# copying starts, so an interrupted run is checked by the next one.
remember_unverified() {
  local name=$1 output=$2 list merged=$work_dir/unverified.$1
  list=$(unverified_list "$name")
  [[ -e $list ]] || : >"$list" || return 1
  awk -v width="$ITEMIZE_WIDTH" "$AWK_UNSUPPORTED$AWK_COPIED" "$output" | sort -u - "$list" >"$merged" || return 1
  replace_list "$merged" "$list"
}

# Swaps a list on the drive in one step, so a crash leaves the old or the new one.
replace_list() {
  cp -- "$1" "$2.new" && mv -f -- "$2.new" "$2"
}

# Also called when the run ends, for a copy that was interrupted before this point.
record_copied() {
  local name=$1
  [[ -f $work_dir/copy.$name && -z ${copy_recorded[$name]:-} ]] || return 0
  if remember_unverified "$name" "$work_dir/copy.$name"; then
    copy_recorded[$name]=1
  else
    warn "could not record the files copied for $name; use VERIFY=full once to check them"
  fi
}

copy_job() {
  local name=$1 path=$2 status=0
  folder_ready "$name" "$path" || return 1
  set_job_options "$name"
  remember_unverified "$name" "$work_dir/plan.$name" || {
    fail "cannot record the files to copy for $name on the drive"
    return 1
  }
  log "copying $name: $path -> $latest_dir/${job_dest[$name]}"
  mirror "$name" "$path" "$work_dir/copy.$name" "$run_dir" "${job_options[@]}" \
    --delete --max-delete="$((planned_deletions[$name] + MAX_DELETIONS))" --stats || status=$?
  record_copied "$name"
  # rsync reports refused names (23) in preference to the removal limit (25).
  if grep --quiet --fixed-strings -- "$RSYNC_DELETE_LIMIT_MESSAGE" "$work_dir/copy.$name" 2>/dev/null; then
    status=$RSYNC_DELETE_LIMIT
  fi
  rsync_status_ok "$status" "copying $name" partial
}

# Without this, checksums would be computed from memory instead of the drive.
drop_caches() {
  if ! sync --file-system -- "$MOUNT_POINT" || ! printf '3\n' >"$DROP_CACHES_FILE"; then
    warn "could not clear the file cache; checksums may not reflect what is on the drive"
  fi
}

# Entries that changed on the server after copying began are not errors.
# True if the entry, or a folder above it, changed on the server after copying
# began. A renamed folder keeps the old change time on everything inside it.
changed_during_run() {
  local path=$1 entry=${2%/} changed_at
  while :; do
    if changed_at=$(stat --dereference --format=%Z -- "$path/$entry" 2>/dev/null); then
      ((changed_at < copy_start)) || return 0
    elif [[ ! -e $path/$entry && ! -L $path/$entry ]]; then
      return 0
    fi
    [[ $entry == */* ]] || return 1
    entry=${entry%/*}
  done
}

# Entries that changed on the server after copying began are not errors.
set_aside_changed() {
  local path=$1 prefix=$2 kind file
  for kind in missing corrupt; do
    [[ -s $prefix.$kind ]] || continue
    : >"$prefix.kept" || return 1
    while IFS= read -r file; do
      if changed_during_run "$path" "$file"; then
        printf '%s\n' "$file" >>"$prefix.changed" || return 1
      else
        printf '%s\n' "$file" >>"$prefix.kept" || return 1
      fi
    done <"$prefix.$kind"
    mv -- "$prefix.kept" "$prefix.$kind" || return 1
  done
}

# Dry-run comparison of a source with latest/; findings land in $prefix.<kind>.
compare() {
  local name=$1 path=$2 prefix=$3 status
  shift 3
  rm -f -- "$prefix.status"
  {
    if rsync "${RSYNC_BASE_OPTIONS[@]}" "${job_options[@]}" "$@" --dry-run \
      --out-format="$ITEMIZE_FORMAT" "$path/" "$latest_dir/${job_dest[$name]}/" 2>>"$log_file"; then status=0; else status=$?; fi
    printf '%s\n' "$status" >"$prefix.status"
  } | awk -v width="$ITEMIZE_WIDTH" -v out="$prefix" "$AWK_UNSUPPORTED$AWK_CLASSIFY" || {
    fail "comparing $name: the result could not be evaluated"
    return 1
  }
  status=$(<"$prefix.status") && [[ -n $status ]] || {
    fail "comparing $name: the result could not be evaluated"
    return 1
  }
  rsync_status_ok "$status" "comparing $name" || return 1
  set_aside_changed "$path" "$prefix" || {
    fail "comparing $name: the result could not be evaluated"
    return 1
  }
}

# Re-reads the listed files from both sides and compares checksums.
compare_files() {
  local name=$1 path=$2 prefix=$3 list=$4
  # The ./ keeps rsync from reading names that start with # or ; as comments.
  sed 's|^|./|' "$list" | tr '\n' '\0' >"$list.nul" || {
    fail "could not prepare the file list for $name"
    return 1
  }
  compare "$name" "$path" "$prefix" --checksum --ignore-missing-args --from0 --files-from="$list.nul"
}

check_copied() {
  local name=$1 path=$2 prefix=$3 list=$4
  [[ -s $list ]] || return 0
  cp -- "$list" "$prefix.copied" || {
    fail "could not read the list of copied files for $name"
    return 1
  }
  log "$name: checksumming $(wc -l <"$prefix.copied") copied files"
  compare_files "$name" "$path" "$prefix" "$prefix.copied"
}

# Copies files again whose content differs although size and time match.
repair_corrupt() {
  local name=$1 path=$2 prefix=$3 status=0
  warn "$name: $(count_lines "$prefix.corrupt") files on the drive differ from the server although size and time match; copying them again"
  log_list "$prefix.corrupt"
  if ! sort -u -- "$prefix.corrupt" >"$prefix.retry" ||
    ! sed 's|^|./|' "$prefix.retry" | tr '\n' '\0' >"$prefix.retry.nul"; then
    fail "could not prepare the list of files to copy again for $name"
    return 1
  fi
  mirror "$name" "$path" "$prefix.recopy" "$run_dir$DAMAGED_DIR_SUFFIX" "${job_options[@]}" \
    --checksum --ignore-missing-args --from0 --files-from="$prefix.retry.nul" || status=$?
  rsync_status_ok "$status" "copying $name again" || return 1
  rm -f -- "$prefix.corrupt"
  drop_caches
  compare_files "$name" "$path" "$prefix" "$prefix.retry"
}

report_finding() {
  local level=$1 file=$2 message=$3 count
  [[ -s $file ]] || return 0
  count=$(count_lines "$file") || count='some'
  "$level" "$count $message"
  log_list "$file"
}

# What could not be confirmed stays on the list and is checked by the next run.
update_unverified() {
  local prefix=$1 list=$2 kind
  : >"$prefix.left" || return 1
  for kind in corrupt changed; do
    [[ ! -s $prefix.$kind ]] || awk '!/\/$/' "$prefix.$kind" >>"$prefix.left" || return 1
  done
  sort -u -- "$prefix.left" >"$prefix.left.sorted" && replace_list "$prefix.left.sorted" "$list"
}

verify_job() {
  local name=$1 path=$2 unverified
  local prefix=$work_dir/verify.$name
  local -a tree_options=(--delete)
  [[ $VERIFY != full ]] || tree_options+=(--checksum)
  unverified=$(unverified_list "$name")
  folder_ready "$name" "$path" || return 1
  set_job_options "$name"
  log "verifying $name"
  drop_caches
  compare "$name" "$path" "$prefix" "${tree_options[@]}" || return 1
  if [[ $VERIFY == changed ]]; then
    check_copied "$name" "$path" "$prefix" "$unverified" || return 1
  fi
  if [[ -s $prefix.corrupt ]]; then
    repair_corrupt "$name" "$path" "$prefix" || return 1
  fi
  update_unverified "$prefix" "$unverified" || warn "could not update $unverified"

  report_finding fail "$prefix.corrupt" "files in $name still differ from the server after a second copy; the drive may be failing"
  report_finding fail "$prefix.missing" "items in $name are missing or outdated on the drive"
  report_finding warn "$prefix.unsupported" "items in $name are NOT backed up: Windows cannot store their names. Rename them on the server"
  report_finding log "$prefix.changed" "items in $name changed on the server during the run; the next run picks them up"
  report_finding log "$prefix.extra" "items in $name are on the drive but no longer on the server; the next run moves them to history"
  if [[ ! -s $prefix.corrupt && ! -s $prefix.missing && ! -s $prefix.changed ]]; then
    log "$name: the drive matches the server"
  fi
}

run_jobs() {
  local action=$1 index
  job_failures=0
  for index in "${!job_names[@]}"; do
    "$action" "${job_names[index]}" "${job_paths[index]}" || job_failures=$((job_failures + 1))
  done
}

release_drive() {
  local attempt
  sync --file-system -- "$MOUNT_POINT"
  log_file=''
  for ((attempt = 1; attempt <= UNMOUNT_ATTEMPTS; attempt++)); do
    if umount -- "$MOUNT_POINT" 2>/dev/null; then
      printf 'The drive is unmounted and safe to unplug.\n'
      return 0
    fi
    sleep 1
  done
  printf 'WARNING: could not unmount %s. Do not unplug the drive yet.\n' "$MOUNT_POINT" >&2
  return 1
}

finish() {
  local status=$? name
  set +e
  trap '' INT TERM HUP
  trap - EXIT
  if ((started)); then
    if ((status != 0 && errors == 0)); then
      fail "stopped unexpectedly with status $status"
    fi
    if [[ -n $run_dir && -d $run_dir ]]; then
      log "previous versions of replaced and removed files: $run_dir"
    fi
    if [[ -n $run_dir && -d $run_dir$DAMAGED_DIR_SUFFIX ]]; then
      log "damaged copies that were replaced: $run_dir$DAMAGED_DIR_SUFFIX"
    fi
    if ((log_broken)); then
      fail "the log file could not be written completely"
    fi
    if ((errors > 0)); then
      log "RESULT: FAILED, $errors errors and $warnings warnings after ${SECONDS}s"
    else
      log "RESULT: OK, $warnings warnings after ${SECONDS}s"
    fi
  fi
  if ((drive_ready)) && [[ -n $logs_dir && -d $logs_dir ]]; then
    for name in "${job_names[@]}"; do
      record_copied "$name"
    done
  fi
  if [[ -n $work_dir && -d $work_dir ]]; then
    rm -rf -- "${work_dir:?}"
  fi
  if ((drive_ready)) && [[ $UNMOUNT_WHEN_DONE == yes ]]; then
    release_drive || errors=$((errors + 1))
  fi
  if ((errors > 0 || status != 0)); then
    exit 1
  fi
  exit 0
}

main() {
  ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))) || die "bash 4.4 or newer is needed"
  trap '' PIPE
  parse_args "$@"
  load_config
  validate_config
  check_environment
  acquire_lock
  remove_stale_work_dirs
  check_sources

  started=1
  trap finish EXIT
  trap 'exit 130' INT TERM HUP
  prepare_work_dir
  mount_drive
  prepare_target

  if ((dry_run)); then
    log "dry run: database dumps and permission lists are skipped, nothing is written to the drive"
  else
    dump_databases
    write_permissions
  fi
  prepare_renames
  if ((! dry_run)); then
    job_names+=("$INTERNAL_DIR_NAME")
    job_paths+=("$staging_dir")
  fi

  run_jobs plan_job
  ((job_failures == 0)) || die "planning failed; nothing was changed"
  check_plan
  if ((dry_run)); then
    log "dry run: nothing was changed"
    return 0
  fi

  copy_start=$(date +%s)
  run_jobs copy_job
  if [[ $VERIFY != off ]]; then
    run_jobs verify_job
  fi
}

main "$@"
