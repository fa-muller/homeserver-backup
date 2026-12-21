#!/usr/bin/env bash
# End-to-end tests against a real NTFS volume. Runs only inside the test container:
#   docker run --rm --privileged -v "$PWD":/repo:ro homeserver-backup-test bash /repo/tests/run.sh

set -uo pipefail

[[ -f /.dockerenv ]] || {
  printf 'refusing to run outside the test container\n' >&2
  exit 2
}

readonly T=/tmp/t
readonly APP=/opt/backup
readonly SRC=$T/src
readonly SRC_REAL=$T/src_real
readonly MNT=/mnt/testdrive
readonly ROOT=$MNT/server-backups
readonly LABEL=T$RANDOM$RANDOM
readonly MARKER=MEDIUMMARKER

passed=0
failed=0
output=''
status=0
device=''
source_may_change=0

ok() {
  passed=$((passed + 1))
}

bad() {
  failed=$((failed + 1))
  printf 'FAIL: %s\n' "$1"
}

check() {
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then ok; else bad "$what"; fi
}

check_not() {
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then bad "$what"; else ok; fi
}

check_status() {
  if [[ $status == "$2" ]]; then ok; else
    bad "$1: status $status, wanted $2"
    printf '%s\n' "$output" | tail -n 15 | sed 's/^/      /'
  fi
}

check_output() {
  if [[ $output == *"$2"* ]]; then ok; else bad "$1: output lacks '$2'"; fi
}

check_no_output() {
  if [[ $output == *"$2"* ]]; then bad "$1: output contains '$2'"; else ok; fi
}

source_state() {
  (cd "$SRC_REAL" && find . -printf '%P\t%s\t%T@\t%m\t%U:%G\t%l\n' | sort | sha256sum)
}

# Lists latest/ as each run leaves it, to compare the time machine with.
record_state() {
  local log
  log=$(find "$ROOT/logs" -maxdepth 1 -name '[0-9]*.log' 2>/dev/null | sort | tail -n 1)
  [[ -n $log ]] || return 0
  log=${log##*/}
  list_state "$ROOT/latest" >"$T/states/${log%.log}"
}

list_state() {
  (cd "$1" && find . -type f -exec sha256sum {} + | sort)
}

# Runs a backup and checks that it left the server's own files alone.
run_backup() {
  local before
  sleep 1
  before=$(source_state)
  output=$(bash "$APP/backup.sh" --config "$T/backup.conf" "$@" 2>&1)
  status=$?
  if ((source_may_change)) || [[ $before == "$(source_state)" ]]; then ok; else bad "the run changed the source ($*)"; fi
  record_state
}

set_conf() {
  sed -i "s|^$1=.*|$1=$2|" "$T/backup.conf"
}

show_drive() {
  mountpoint -q "$MNT" || mount -t ntfs-3g "$device" "$MNT"
}

history_dirs() {
  find "$ROOT" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' | sort
}

newest_history() {
  history_dirs | tail -n 1
}

# Every file content the server ever held must still exist somewhere on the drive.
remember() {
  find "$SRC/data" "$SRC/models" -type f -not -path '*/cache/*' -print0 |
    xargs -0 sha256sum | awk '{ sub(/^\\/, "", $1); print $1, $2 }' >>"$T/seen.sha"
}

# A stand-in for rsync that misbehaves once, in the way named in $T/fault.
install_rsync_hook() {
  cat >/usr/local/bin/rsync <<EOF
#!/bin/bash
mode=\$(cat $T/fault 2>/dev/null)
args=" \$* "
copies_data=0
[[ \$args == *" --backup "* && \$args == *"/src/data/ "* ]] && copies_data=1
compares_data=0
[[ \$args == *" --dry-run "* && \$args != *" --stats "* && \$args == *"/src/data/ "* && \$args != */empty/* ]] && compares_data=1
damage() {
  local f=$ROOT/latest/data/docs/\$1
  [[ -f \$f ]] || return 0
  touch -r "\$f" $T/stamp
  printf 'X' | dd of="\$f" bs=1 seek=0 conv=notrunc status=none
  touch -r $T/stamp "\$f"
}
# The hook's parent is a subshell of backup.sh.
script_pid() {
  /usr/bin/awk '{ print \$4 }' /proc/\$PPID/stat
}
if [[ \$mode == empty-source && \$copies_data == 1 ]]; then
  mount --bind $T/emptied $SRC
  rm $T/fault
fi
if [[ \$mode == vanish-file && \$compares_data == 1 && \$args == *"--files-from"* ]]; then
  rm -f $SRC/data/docs/temp.txt
  rm $T/fault
fi
if [[ \$mode == sigint-late && \$copies_data == 1 ]]; then
  printf 'made after planning\n' >$SRC/data/docs/after-plan.txt
fi
/usr/bin/rsync "\$@"
rc=\$?
case \$mode in
  once | always)
    if [[ \$copies_data == 1 ]]; then
      damage fault.txt
      [[ \$mode == always ]] || rm $T/fault
    fi
    ;;
  kill)
    if [[ \$copies_data == 1 ]]; then
      damage fault.txt
      rm $T/fault
      kill -9 "\$(script_pid)" \$PPID
    fi
    ;;
  sigint-late)
    if [[ \$copies_data == 1 ]]; then
      damage after-plan.txt
      rm $T/fault
      kill -INT "\$(script_pid)"
      exit 20
    fi
    ;;
  chown-damage)
    if [[ \$copies_data == 1 ]]; then
      damage fault.txt
      chown 1234 $SRC/data/docs/fault.txt
      rm $T/fault
    fi
    ;;
  rename-dir)
    if [[ \$copies_data == 1 ]]; then
      mv $SRC/data/photos/album $SRC/data/photos/album2
      rm $T/fault
    fi
    ;;
  compare-23)
    if [[ \$compares_data == 1 ]]; then
      rm $T/fault
      exit 23
    fi
    ;;
  vanish)
    if [[ \$args == *" --dry-run "* && \$args == *" --stats "* && \$args == */staging/* ]]; then
      umount $SRC
      rm $T/fault
    fi
    ;;
  late-file)
    if [[ \$copies_data == 1 ]]; then
      printf 'late\n' >$SRC/data/docs/late.jpg
      touch -d 2001-01-01 $SRC/data/docs/late.jpg
      rm $T/fault
    fi
    ;;
  medium)
    if [[ \$copies_data == 1 ]]; then
      sync
      offset=\$(grep -abo $MARKER "\$(cat $T/device)" | head -n 1 | cut -d: -f1)
      printf 'XXXX' | dd of="\$(cat $T/device)" bs=1 seek="\$offset" conv=notrunc status=none
      sync
      rm $T/fault
    fi
    ;;
esac
exit \$rc
EOF
  chmod +x /usr/local/bin/rsync
  cat >/usr/local/bin/awk <<EOF
#!/bin/bash
if [[ -f $T/awk_fail && " \$* " == *" out="* ]]; then
  exit 1
fi
exec /usr/bin/awk "\$@"
EOF
  chmod +x /usr/local/bin/awk
}

setup() {
  mkdir -p "$T/empty/data" "$T/empty/models" "$T/emptied/data" "$T/emptied/models" "$T/states" "$SRC" "$SRC_REAL" "$MNT" "$APP"
  printf 'refused\n' >"$T/emptied/data/a:b.txt"
  cp /repo/backup.sh /repo/restore.sh /repo/restore-permissions.sh /repo/time-machine.sh "$APP/"
  truncate -s 400M "$T/drive.img"
  mkntfs -F -Q -L "$LABEL" "$T/drive.img" >/dev/null 2>&1
  device=$(losetup -f --show "$T/drive.img")
  printf '%s\n' "$device" >"$T/device"

  local data=$SRC_REAL/data
  mkdir -p "$data/photos/2024" "$data/docs/empty dir" "$data/cache" "$data/bad?dir" "$SRC_REAL/models/laya"
  head -c 3000000 /dev/urandom >"$data/photos/2024/big.jpg"
  printf 'one\n' >"$data/photos/2024/a b.jpg"
  printf 'umlaut\n' >"$data/docs/Grüße 中文.txt"
  printf 'dash\n' >"$data/docs/-rf"
  printf 'hash\n' >"$data/docs/#note;1.txt"
  printf 'root hash\n' >"$data/#root.txt"
  printf 'root semicolon\n' >"$data/;semi.txt"
  printf 'v1\n' >"$data/docs/report.txt"
  printf 'same-size-A\n' >"$data/docs/fixed.txt"
  printf 'gone soon\n' >"$data/docs/old.txt"
  printf 'cached\n' >"$data/cache/junk.bin"
  printf 'colon\n' >"$data/docs/bad:name.txt"
  printf 'inner\n' >"$data/bad?dir/inner.txt"
  printf 'reserved\n' >"$data/docs/NUL.txt"
  printf 'dot\n' >"$data/docs/trailing."
  printf 'newline\n' >"$data/docs/new"$'\n'"line.txt"
  mkdir "$data/photos/trip " "$data/docs/*"
  printf 'trip a\n' >"$data/photos/trip /a.jpg"
  printf 'trip bc\n' >"$data/photos/trip /b:c.jpg"
  printf 'clash real\n' >"$data/docs/clash_1.txt"
  printf 'clash odd\n' >"$data/docs/clash:1.txt"
  printf 'bracket\n' >"$data/docs/what [x]?.txt"
  printf 'star\n' >"$data/docs/*/s.txt"
  printf 'backslash\n' >"$data/docs/back\\slash.txt"
  ln -s report.txt "$data/docs/link"
  ln "$data/docs/report.txt" "$data/docs/hard.txt"
  mkfifo "$data/docs/pipe"
  chmod 640 "$data/docs/report.txt"
  chown 1000:1001 "$data/docs/fixed.txt"
  for i in 1 2 3 4 5 6 7 8; do printf 'm%s\n' "$i" >"$data/photos/many$i.jpg"; done
  head -c 500000 /dev/urandom >"$SRC_REAL/models/laya/ft4.safetensors"
  mount --bind "$SRC_REAL" "$SRC"

  cat >/usr/local/bin/docker <<'EOF'
#!/bin/bash
[[ ! -f /tmp/t/db_fail ]] || { echo "connection refused" >&2; exit 1; }
printf -- '-- fake dump %s\n-- PostgreSQL database cluster dump complete\n' "$(cat /tmp/t/db_version)"
EOF
  chmod +x /usr/local/bin/docker
  printf '1\n' >"$T/db_version"
  install_rsync_hook

  sed -e 's|^  "data=/mnt/data"|  "data='"$SRC"'/data"\n  "models='"$SRC"'/models"|' \
    -e '/^  "projects=\/mnt\/data/d' \
    -e 's|^  "/apps/example/database/"|  "/cache/"|' \
    -e 's|^  "/mnt/data"|  "'"$SRC"'"|' \
    -e 's|^  "example=example-postgres"|  "app=fakepg"|' \
    -e 's|^DRIVE_UUID=.*|DRIVE_UUID=""|' \
    -e 's|^DRIVE_LABEL=.*|DRIVE_LABEL="'"$LABEL"'"|' \
    -e 's|^MOUNT_POINT=.*|MOUNT_POINT="'"$MNT"'"|' \
    -e 's|^UNMOUNT_WHEN_DONE=.*|UNMOUNT_WHEN_DONE="no"|' \
    -e 's|^MAX_DELETIONS=.*|MAX_DELETIONS=7|' \
    -e 's|^MIN_FREE_GB=.*|MIN_FREE_GB=0|' \
    -e 's|^LOCK_FILE=.*|LOCK_FILE="'"$T"'/lock"|' \
    /repo/backup.conf.example >"$T/backup.conf"
}

test_dry_run_on_empty_drive() {
  run_backup --dry-run
  check_status 'dry run on an empty drive' 0
  check_output 'dry run plans the copy' 'files to copy'
  check_output 'dry run lists names the drive would refuse' 'are not allowed on the drive'
  check_output 'dry run names a refused file' 'bad:name.txt'
  show_drive
  check_not 'dry run writes nothing to an empty drive' test -e "$ROOT"
}

test_first_run() {
  remember
  run_backup
  check_status 'first run' 0
  check_output 'first run result' 'RESULT: OK'
  check 'big file copied' cmp "$SRC/data/photos/2024/big.jpg" "$ROOT/latest/data/photos/2024/big.jpg"
  check 'name with spaces' test -f "$ROOT/latest/data/photos/2024/a b.jpg"
  check 'utf-8 name' test -f "$ROOT/latest/data/docs/Grüße 中文.txt"
  check 'leading dash name' test -f "$ROOT/latest/data/docs/-rf"
  check 'hash and semicolon name' test -f "$ROOT/latest/data/docs/#note;1.txt"
  check 'top-level hash name' test -f "$ROOT/latest/data/#root.txt"
  check 'empty dir' test -d "$ROOT/latest/data/docs/empty dir"
  check 'hard link copied as file' test -f "$ROOT/latest/data/docs/hard.txt"
  check 'second source has own folder' cmp "$SRC/models/laya/ft4.safetensors" "$ROOT/latest/models/laya/ft4.safetensors"
  check_not 'excluded folder' test -e "$ROOT/latest/data/cache"
  check_not 'symlink not copied' test -e "$ROOT/latest/data/docs/link"
  check_not 'colon name refused' test -e "$ROOT/latest/data/docs/bad:name.txt"
  check_not 'reserved name refused' test -e "$ROOT/latest/data/docs/NUL.txt"
  check_no_output 'nothing is left out' 'NOT backed up'
  check_output 'renamed entries reported' 'are not allowed on the drive'
  check 'colon name saved' grep -q colon "$ROOT/latest/data/docs/bad_name.txt"
  check 'folder with a question mark saved' grep -q inner "$ROOT/latest/data/bad_dir/inner.txt"
  check 'reserved name saved' grep -q reserved "$ROOT/latest/data/docs/_NUL.txt"
  check 'trailing dot saved' grep -q dot "$ROOT/latest/data/docs/trailing"
  check 'newline name saved' grep -q newline "$ROOT/latest/data/docs/new_line.txt"
  check 'folder with trailing space saved' grep -q 'trip a' "$ROOT/latest/data/photos/trip/a.jpg"
  check 'bad name inside a renamed folder saved' grep -q 'trip bc' "$ROOT/latest/data/photos/trip/b_c.jpg"
  check 'name with brackets saved' grep -q bracket "$ROOT/latest/data/docs/what [x]_.txt"
  check 'folder named with a star saved' grep -q star "$ROOT/latest/data/docs/_/s.txt"
  check 'backslash name saved' grep -q backslash "$ROOT/latest/data/docs/back_slash.txt"
  check 'existing name is kept' grep -q 'clash real' "$ROOT/latest/data/docs/clash_1.txt"
  check 'colliding name gets a suffix' sh -c "grep -q 'clash odd' '$ROOT'/latest/data/docs/clash_1~*.txt"
  check 'list of original names stored' test -s "$ROOT/latest/_backup/renamed/data.list"
  check 'dump stored' grep -q 'fake dump 1' "$ROOT/latest/_backup/databases/app.sql"
  check 'permissions list stored' test -s "$ROOT/latest/_backup/permissions/data.list"
  check 'marker' test -f "$ROOT/.homeserver-backup"
  check 'no history on first run' test -z "$(history_dirs)"
  check 'log written' grep -q 'RESULT: OK' "$(find "$ROOT/logs" -name '*.log' | head -n 1)"
  check 'log lists unsupported name' grep -q 'bad:name.txt' "$(find "$ROOT/logs" -name '*.log' | head -n 1)"
  check 'drive left mounted when asked' mountpoint -q "$MNT"
  check_not 'no copies left unverified' test -s "$ROOT/logs/unverified-data.list"
}

test_no_change() {
  run_backup
  check_status 'unchanged run' 0
  check 'unchanged run leaves no history folder' test -z "$(history_dirs)"
}

test_changes() {
  printf 'v2 longer\n' >"$SRC/data/docs/report.txt"
  printf 'same-size-B\n' >"$SRC/data/docs/fixed.txt"
  rm "$SRC/data/docs/old.txt"
  rm -r "$SRC/data/photos/2024"
  printf 'new\n' >"$SRC/data/docs/new.txt"
  rm "$SRC/models/laya/ft4.safetensors"
  printf 'colon v2 longer\n' >"$SRC/data/docs/bad:name.txt"
  rm "$SRC/data/docs/NUL.txt" "$SRC/data/photos/trip /a.jpg"
  printf '2\n' >"$T/db_version"
  remember
  run_backup
  check_status 'run with changes' 0
  local h
  h=$(newest_history)
  check 'history folder created' test -n "$h"
  check 'latest has new version' grep -q 'v2 longer' "$ROOT/latest/data/docs/report.txt"
  check 'history has old version' grep -q '^v1$' "$h/data/docs/report.txt"
  check 'same-size change copied' grep -q 'same-size-B' "$ROOT/latest/data/docs/fixed.txt"
  check 'same-size old version kept' grep -q 'same-size-A' "$h/data/docs/fixed.txt"
  check 'deleted file moved to history' grep -q 'gone soon' "$h/data/docs/old.txt"
  check_not 'deleted file gone from latest' test -e "$ROOT/latest/data/docs/old.txt"
  check 'deleted folder moved to history' test -f "$h/data/photos/2024/big.jpg"
  check_not 'deleted folder gone from latest' test -e "$ROOT/latest/data/photos/2024"
  check 'deleted model kept in history' test -f "$h/models/laya/ft4.safetensors"
  check 'new file copied' test -f "$ROOT/latest/data/docs/new.txt"
  check 'old dump in history' grep -q 'fake dump 1' "$h/_backup/databases/app.sql"
  check 'new dump in latest' grep -q 'fake dump 2' "$ROOT/latest/_backup/databases/app.sql"
  check 'renamed file updated' grep -q 'colon v2 longer' "$ROOT/latest/data/docs/bad_name.txt"
  check 'old version of a renamed file kept' grep -q '^colon$' "$h/data/docs/bad_name.txt"
  check 'deleted renamed file moved to history' grep -q reserved "$h/data/docs/_NUL.txt"
  check_not 'deleted renamed file gone from latest' test -e "$ROOT/latest/data/docs/_NUL.txt"
  check 'file deleted inside a renamed folder moved to history' grep -q 'trip a' "$h/data/photos/trip/a.jpg"
  check_not 'file deleted inside a renamed folder gone from latest' test -e "$ROOT/latest/data/photos/trip/a.jpg"
  check 'rest of the renamed folder stays' test -f "$ROOT/latest/data/photos/trip/b_c.jpg"
}

test_rename_off() {
  set_conf RENAME_UNSUPPORTED '"no"'
  run_backup --allow-deletions
  check_status 'run with renaming off' 0
  check_output 'left-out names reported' 'NOT backed up'
  check_not 'saved copy leaves latest when renaming is off' test -e "$ROOT/latest/data/docs/bad_name.txt"
  check 'saved copy is kept in history' grep -q 'colon v2 longer' "$(newest_history)/data/docs/bad_name.txt"
  set_conf RENAME_UNSUPPORTED '"yes"'
  run_backup
  check_status 'run with renaming on again' 0
  check 'saved copy is back' grep -q 'colon v2 longer' "$ROOT/latest/data/docs/bad_name.txt"
}

test_mass_deletion() {
  local before
  before=$(history_dirs | wc -l)
  rm "$SRC"/data/photos/many*.jpg
  run_backup
  check_status 'mass deletion stops the run' 1
  check_output 'mass deletion explained' 'MAX_DELETIONS'
  check 'latest untouched after refusal' test -f "$ROOT/latest/data/photos/many1.jpg"
  check 'no history folder after refusal' test "$(history_dirs | wc -l)" = "$before"
  run_backup --allow-deletions
  check_status 'allowed mass deletion' 0
  check 'mass-deleted files in history' test -f "$(newest_history)/data/photos/many8.jpg"
}

test_source_guards() {
  local before files
  umount "$SRC"
  run_backup
  check_status 'unmounted source stops the run' 1
  check_output 'unmounted source explained' 'is not mounted'
  mount --bind "$T/empty" "$SRC"
  run_backup
  check_status 'empty source stops the run' 1
  check_output 'empty source explained' 'is empty'
  umount "$SRC"
  mount --bind "$SRC_REAL" "$SRC"
  show_drive
  check 'latest intact after refusals' test -f "$ROOT/latest/data/docs/report.txt"

  before=$(history_dirs | wc -l)
  files=$(find "$ROOT/latest/data" -type f | wc -l)
  source_may_change=1
  printf 'vanish\n' >"$T/fault"
  run_backup
  check_status 'source unmounted after planning' 1
  check_output 'late unmount explained' 'is not mounted'
  check_no_output 'no copy is attempted after a late unmount' 'copying data'
  mount --bind "$SRC_REAL" "$SRC"
  show_drive
  check 'latest intact after late unmount' test "$(find "$ROOT/latest/data" -type f | wc -l)" = "$files"
  check 'no history after late unmount' test "$(history_dirs | wc -l)" = "$before"

  printf 'empty-source\n' >"$T/fault"
  run_backup
  check_status 'source emptied while copying' 1
  check_output 'removal limit explained' 'than planned'
  umount "$SRC"
  show_drive
  check 'most of latest survives an emptied source' test "$(find "$ROOT/latest/data" -type f | wc -l)" -ge "$((files - 7))"
  source_may_change=0
  run_backup
  check_status 'run after the source is back' 0
  check 'latest complete again' test "$(find "$ROOT/latest/data" -type f | wc -l)" = "$files"
}

test_dry_run() {
  local before logs
  before=$(history_dirs | wc -l)
  logs=$(find "$ROOT/logs" -type f | wc -l)
  printf 'v3\n' >"$SRC/data/docs/report.txt"
  run_backup --dry-run
  check_status 'dry run' 0
  check_output 'dry run announces itself' 'nothing was changed'
  show_drive
  check 'dry run leaves latest alone' grep -q 'v2 longer' "$ROOT/latest/data/docs/report.txt"
  check 'dry run creates no history' test "$(history_dirs | wc -l)" = "$before"
  check 'dry run writes no log to the drive' test "$(find "$ROOT/logs" -type f | wc -l)" = "$logs"

  truncate -s 3G "$SRC/models/huge.bin"
  run_backup --dry-run
  check_status 'plan larger than the drive' 1
  check_output 'large plan is counted' 'not enough space'
  check_no_output 'large plan is parsed' 'syntax error'
  rm "$SRC/models/huge.bin"
}

corrupt_keeping_time() {
  local file=$1
  touch -r "$file" "$T/stamp"
  printf 'X' | dd of="$file" bs=1 seek=0 conv=notrunc status=none
  touch -r "$T/stamp" "$file"
}

test_full_verify_repairs() {
  set_conf VERIFY '"full"'
  show_drive
  corrupt_keeping_time "$ROOT/latest/data/docs/new.txt"
  corrupt_keeping_time "$ROOT/latest/data/#root.txt"
  remember
  run_backup
  check_status 'full verify with repairable corruption' 0
  check_output 'corruption reported' 'copying them again'
  check 'corrupt file repaired' cmp "$SRC/data/docs/new.txt" "$ROOT/latest/data/docs/new.txt"
  check 'corrupt top-level hash file repaired' cmp "$SRC/data/#root.txt" "$ROOT/latest/data/#root.txt"
  check 'corrupt version kept' grep -q '^Xew$' "$(newest_history)/data/docs/new.txt"
  set_conf VERIFY '"changed"'
}

test_bad_writes() {
  printf 'payload one\n' >"$SRC/data/docs/fault.txt"
  remember
  printf 'once\n' >"$T/fault"
  run_backup
  check_status 'bad write repaired' 0
  check_output 'bad write noticed' 'copying them again'
  check 'bad write fixed on drive' cmp "$SRC/data/docs/fault.txt" "$ROOT/latest/data/docs/fault.txt"

  printf 'payload two\n' >"$SRC/data/docs/fault.txt"
  remember
  printf 'always\n' >"$T/fault"
  run_backup
  check_status 'persistent bad write fails the run' 1
  check_output 'persistent bad write explained' 'still differ'
  rm -f "$T/fault"
  run_backup
  check_status 'run after fault removed' 0
  check 'drive correct after fault removed' cmp "$SRC/data/docs/fault.txt" "$ROOT/latest/data/docs/fault.txt"

  set_conf VERIFY '"off"'
  printf 'payload three\n' >"$SRC/data/docs/fault.txt"
  remember
  printf 'once\n' >"$T/fault"
  run_backup
  check_status 'verify off does not check' 0
  check_no_output 'verify off does not checksum' 'copying them again'
  check_not 'verify off leaves the bad write' cmp "$SRC/data/docs/fault.txt" "$ROOT/latest/data/docs/fault.txt"
  set_conf VERIFY '"changed"'
  run_backup
  check_status 'later run checks copies made with verify off' 0
  check 'later run fixed the file' cmp "$SRC/data/docs/fault.txt" "$ROOT/latest/data/docs/fault.txt"
}

test_killed_run() {
  printf 'payload four\n' >"$SRC/data/docs/fault.txt"
  remember
  printf 'kill\n' >"$T/fault"
  run_backup
  check_status 'killed run' 137
  check 'killed run leaves its work folder' test -n "$(find /var/tmp -maxdepth 1 -name 'homeserver-backup.*')"
  show_drive
  check_not 'damaged copy left by the killed run' cmp "$SRC/data/docs/fault.txt" "$ROOT/latest/data/docs/fault.txt"
  run_backup
  check_status 'run after a kill' 0
  check_output 'next run checks what the killed run copied' 'copying them again'
  check 'next run fixed the copy of the killed run' cmp "$SRC/data/docs/fault.txt" "$ROOT/latest/data/docs/fault.txt"
  check 'old work folder removed' test -z "$(find /var/tmp -maxdepth 1 -name 'homeserver-backup.*')"
}

test_interrupted_run() {
  source_may_change=1
  printf 'sigint-late\n' >"$T/fault"
  run_backup
  source_may_change=0
  check_status 'interrupted copy stops the run' 1
  check_no_output 'no further copying after an interruption' 'copying models'
  remember
  show_drive
  check_not 'damaged copy of a file made after planning' cmp "$SRC/data/docs/after-plan.txt" "$ROOT/latest/data/docs/after-plan.txt"
  run_backup
  check_status 'run after an interruption' 0
  check_output 'next run checks the interrupted copies' 'copying them again'
  check 'next run fixed the interrupted copy' cmp "$SRC/data/docs/after-plan.txt" "$ROOT/latest/data/docs/after-plan.txt"
}

test_busy_server() {
  printf 'payload five\n' >"$SRC/data/docs/fault.txt"
  remember
  source_may_change=1
  printf 'chown-damage\n' >"$T/fault"
  run_backup
  check_status 'damaged copy of a file touched during the run' 0
  check_output 'touched file reported as changed' 'changed on the server during the run'
  check_no_output 'no claim that data matches' 'data: the drive matches the server'
  run_backup
  check_status 'run after the touched file' 0
  check_output 'touched file checked by the next run' 'copying them again'
  check 'touched file fixed' cmp "$SRC/data/docs/fault.txt" "$ROOT/latest/data/docs/fault.txt"

  printf 'temp\n' >"$SRC/data/docs/temp.txt"
  printf 'vanish-file\n' >"$T/fault"
  run_backup
  check_status 'copied file deleted before its checksum' 0

  mkdir "$SRC/data/photos/album"
  for i in 1 2 3; do printf 'album%s\n' "$i" >"$SRC/data/photos/album/$i.jpg"; done
  remember
  printf 'rename-dir\n' >"$T/fault"
  run_backup
  source_may_change=0
  check_status 'folder renamed during the run' 0
  check_no_output 'renamed folder is not an error' 'missing or outdated'
  run_backup
  check_status 'run after the rename' 0
  check 'renamed folder copied' test -f "$ROOT/latest/data/photos/album2/3.jpg"
}

test_failing_checks() {
  printf 'compare-23\n' >"$T/fault"
  run_backup
  check_status 'comparison that could not examine entries' 1
  check_output 'failed comparison explained' 'rsync reported errors'
  touch "$T/awk_fail"
  run_backup
  rm "$T/awk_fail"
  check_status 'failing helper during verification' 1
  check_output 'failing helper explained' 'could not be evaluated'
  check_no_output 'failing helper is not a pass' 'data: the drive matches the server'
}

test_file_appearing_during_run() {
  source_may_change=1
  printf 'late-file\n' >"$T/fault"
  run_backup
  source_may_change=0
  check_status 'old-dated file appearing during the run' 0
  check_output 'late file reported as changed' 'changed on the server during the run'
  check_no_output 'late file is not an error' 'missing or outdated'
  remember
  run_backup
  check_status 'run after the late file' 0
  check 'late file copied by the next run' test -f "$ROOT/latest/data/docs/late.jpg"
}

test_damage_on_the_medium() {
  {
    printf '%s' "$MARKER"
    head -c 200000 /dev/urandom
  } >"$SRC/data/docs/medium.bin"
  remember
  printf 'medium\n' >"$T/fault"
  run_backup
  check_status 'damage below the file system repaired' 0
  check_output 'damage below the file system noticed' 'copying them again'
  umount "$MNT"
  show_drive
  check 'file correct on the medium afterwards' cmp "$SRC/data/docs/medium.bin" "$ROOT/latest/data/docs/medium.bin"
}

test_database_failure() {
  local before
  before=$(history_dirs | wc -l)
  touch "$T/db_fail"
  run_backup
  check_status 'failed dump fails the run' 1
  check_output 'failed dump explained' 'database dump of app failed'
  check 'previous dump stays in latest' grep -q 'fake dump 2' "$ROOT/latest/_backup/databases/app.sql"
  check 'failed dump creates no history' test "$(history_dirs | wc -l)" = "$before"
  rm "$T/db_fail"
}

refusal() {
  local what=$1 message=$2
  shift 2
  sed "$@" "$T/backup.conf" >"$T/bad.conf"
  run_backup --config "$T/bad.conf"
  check_status "$what" 1
  check_output "$what explained" "$message"
}

test_refusals() {
  run_backup --config "$T/missing.conf"
  check_status 'missing settings file' 1
  check_output 'missing settings file explained' 'cannot read settings file'

  refusal 'bad VERIFY value' 'VERIFY must be' -e 's|^VERIFY=.*|VERIFY="sometimes"|'
  refusal 'missing setting' 'MAX_DELETIONS is missing' -e '/^MAX_DELETIONS=/d'
  refusal 'zero unmount attempts' 'at least 1' -e 's|^UNMOUNT_ATTEMPTS=.*|UNMOUNT_ATTEMPTS=0|'
  refusal 'mount point inside a source' 'must not be inside' -e 's|^MOUNT_POINT=.*|MOUNT_POINT="'"$SRC"'/data/mnt"|'

  output=$(setpriv --reuid 1000 --regid 1000 --clear-groups bash "$APP/backup.sh" --config "$T/backup.conf" 2>&1)
  status=$?
  check_status 'not root' 1
  check_output 'not root explained' 'run as root'

  (
    flock --timeout 3 9 || exit 1
    sleep 5
  ) 9>"$T/lock" &
  sleep 1
  run_backup
  check_status 'second instance refused' 1
  check_output 'second instance explained' 'already running'
  wait

  show_drive
  mkdir "$MNT/foreign"
  printf 'theirs\n' >"$MNT/foreign/keep.txt"
  refusal 'foreign folder' 'was not created by this tool' -e 's|^BACKUP_DIR_NAME=.*|BACKUP_DIR_NAME="foreign"|'
  show_drive
  check 'foreign folder untouched' grep -q theirs "$MNT/foreign/keep.txt"
}

test_drive_handling() {
  umount "$MNT"
  mount -t ntfs-3g "$device" "$MNT"
  printf 'keep\n' >"$T/lock"
  run_backup
  check_status 'run on a drive mounted without the configured options' 0
  check_not 'drive mounted again with the configured options' touch "$MNT/x:y"
  check 'lock file content kept' grep -q keep "$T/lock"

  set_conf UNMOUNT_WHEN_DONE '"yes"'
  run_backup
  check_status 'run with unmount' 0
  check_output 'unmount announced' 'safe to unplug'
  check_not 'drive unmounted' mountpoint -q "$MNT"

  run_backup
  check_status 'run mounts the drive itself' 0
  check_not 'drive unmounted again' mountpoint -q "$MNT"

  sleep 1
  bash "$APP/backup.sh" --config "$T/backup.conf" >/dev/full 2>&1
  check_not 'drive unmounted although the terminal is gone' mountpoint -q "$MNT"
  check 'work folder removed although the terminal is gone' test -z "$(find /var/tmp -maxdepth 1 -name 'homeserver-backup.*')"

  mkdir /mnt/elsewhere
  mount -t ntfs-3g "$device" /mnt/elsewhere
  run_backup
  check_status 'drive mounted elsewhere refused' 1
  check_output 'mounted elsewhere explained' 'already mounted at'
  umount /mnt/elsewhere

  losetup -d "$device"
  run_backup --dry-run
  check_status 'dry run without the drive' 0
  check_output 'dry run without the drive says so' 'not plugged in'
  check_output 'dry run without the drive plans a first backup' 'files to copy'
  check_output 'dry run without the drive lists refused names' 'bad:name.txt'
  run_backup
  check_status 'missing drive' 1
  check_output 'missing drive explained' 'not found'
  device=$(losetup -f --show "$T/drive.img")
  printf '%s\n' "$device" >"$T/device"
  set_conf UNMOUNT_WHEN_DONE '"no"'
  run_backup
  check_status 'run after reattach' 0
}

test_nothing_lost() {
  local missing=0 sum where
  find "$ROOT" -type f -print0 | xargs -0 sha256sum | awk '{ print $1 }' | sort -u >"$T/drive.sha"
  while read -r sum where; do
    if ! grep -q "^$sum$" "$T/drive.sha"; then
      missing=$((missing + 1))
      printf '      lost version of %s\n' "$where"
    fi
  done < <(sort -u "$T/seen.sha")
  check "every version the server ever held is still on the drive ($missing missing)" test "$missing" = 0
}

test_restore() {
  local out=$T/restored
  mkdir -p "$out"
  output=$(bash "$APP/restore.sh" --config "$T/backup.conf" "$ROOT" data "$out" 2>&1)
  status=$?
  check_status 'restore' 0
  check 'restored tree equals the server' diff -r --no-dereference --exclude=cache --exclude=pipe "$SRC/data" "$out"
  check 'colon name restored' test -f "$out/docs/bad:name.txt"
  check 'newline name restored' test -f "$out/docs/new"$'\n'"line.txt"
  check 'renamed folder and its file restored' test -f "$out/photos/trip /b:c.jpg"
  check 'star folder restored' test -f "$out/docs/*/s.txt"
  check 'colliding names both restored' grep -q 'clash odd' "$out/docs/clash:1.txt"
  check 'mode restored' test "$(stat -c %a "$out/docs/hard.txt")" = 640
  check 'owner restored' test "$(stat -c %u:%g "$out/docs/fixed.txt")" = 1000:1001
  check 'symlink restored' test "$(readlink "$out/docs/link")" = report.txt

  output=$(bash "$APP/restore.sh" --config "$T/backup.conf" "$ROOT" data "$out" 2>&1)
  status=$?
  check_status 'restore into a folder with files' 1
  check_output 'restore refusal explained' 'is not empty'
  output=$(bash "$APP/restore.sh" --config "$T/backup.conf" "$ROOT" nothere "$T/empty/models" 2>&1)
  status=$?
  check_status 'restore of an unknown source' 1
  check 'the backup is unchanged by restoring' test -s "$ROOT/latest/_backup/renamed/data.list"
}

run_time_machine() {
  output=$(bash "$APP/time-machine.sh" --config "$T/backup.conf" "$ROOT" "$1" 2>&1)
  status=$?
}

# A copy that was found damaged after its run is shown repaired.
was_damaged() {
  local folder
  for folder in "$ROOT"/*_damaged; do
    [[ ! -e $folder/$1 ]] || return 0
  done
  return 1
}

test_time_machine() {
  local before run line built newest compared=0 wrong=0 hidden
  show_drive
  before=$(list_state "$ROOT")
  for run in "$T/states"/*; do
    run_time_machine "${run##*/}"
    built=${output##*: }
    if ((status != 0)) || [[ ! -d $built ]]; then
      wrong=$((wrong + 1))
      printf '      %s: %s\n' "${run##*/}" "$output"
      continue
    fi
    compared=$((compared + 1))
    while IFS= read -r line; do
      was_damaged "${line#*  ./}" || {
        wrong=$((wrong + 1))
        printf '      %s: %s\n' "${run##*/}" "$line"
      }
    done < <(comm -3 "$run" <(list_state "$built") | tr -d '\t')
  done
  check "the state after every run is rebuilt ($compared compared, $wrong differences)" test "$wrong" = 0
  check 'enough states compared' test "$compared" -ge 15
  check 'latest and history untouched' test "$before" = "$(list_state "$ROOT" | grep -v '  \./time-machine/')"
  check 'files are links' test -z "$(find "$ROOT/time-machine" -type f -links 1)"

  newest=$(find "$ROOT/time-machine" -mindepth 1 -maxdepth 1 | sort | tail -n 1)
  run_time_machine "$(date +%F)"
  check_status 'a day means its last run' 0
  check_output 'a day finds the newest run' "already there: $newest"
  run=$(basename "$newest")
  run_time_machine "${run:0:10} ${run:11:2}:${run:13:2}"
  check_output 'a time finds the run of that minute' "$newest"

  run_time_machine 2001-01-01
  check_status 'date before the first backup' 1
  check_output 'date before the first backup explained' 'no backup yet'
  for line in yesterday 2026-02-31 '2026-12-21 25:00' '../latest' ''; do
    run_time_machine "$line"
    check_status "bad date '$line'" 1
  done

  run=$(find "$ROOT/time-machine" -mindepth 1 -maxdepth 1 | sort | head -n 1)
  hidden=$(basename "$(history_dirs | grep -v '_damaged$' | tail -n 1)").log
  mkdir -p "$run.partial/junk"
  rm -r "$run"
  mv "$ROOT/logs/$hidden" "$T/$hidden"
  run_time_machine "$(basename "$run")"
  check_status 'missing log refused' 1
  check_output 'missing log explained' 'is missing or incomplete'
  mv "$T/$hidden" "$ROOT/logs/$hidden"
  exec 9>>"$T/lock"
  flock 9
  run_time_machine "$(basename "$run")"
  check_status 'refused during a backup' 1
  check_output 'refusal during a backup explained' 'a backup is running'
  exec 9>&-
  run_time_machine "$(basename "$run")"
  check_status 'built after a stopped attempt' 0
  check_not 'leftovers of the stopped attempt are gone' test -e "$run/junk" -o -e "$run.partial"

  before=$(list_state "$ROOT/time-machine")
  printf 'changed after the states were built\n' >"$SRC/data/docs/report.txt"
  rm "$SRC/data/docs/fixed.txt"
  run_backup
  check_status 'backup with states on the drive' 0
  check 'that backup replaced and removed files' test -f "$(newest_history)/data/docs/fixed.txt" -a -f "$(newest_history)/data/docs/report.txt"
  check 'a later backup leaves the states alone' test "$before" = "$(list_state "$ROOT/time-machine")"
}

cleanup() {
  umount /mnt/elsewhere "$MNT" "$SRC" "$SRC" 2>/dev/null
  [[ -z $device ]] || losetup -d "$device" 2>/dev/null
}

main() {
  trap cleanup EXIT
  setup
  local name
  for name in dry_run_on_empty_drive first_run no_change changes rename_off mass_deletion source_guards dry_run \
    full_verify_repairs bad_writes killed_run interrupted_run file_appearing_during_run busy_server \
    failing_checks damage_on_the_medium database_failure refusals drive_handling nothing_lost restore time_machine; do
    printf '== %s\n' "$name"
    "test_$name"
  done
  printf '\n%d passed, %d failed\n' "$passed" "$failed"
  ((failed == 0))
}

main "$@"
