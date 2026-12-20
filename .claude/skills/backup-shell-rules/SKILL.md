---
name: backup-shell-rules
description: Rules and known failure patterns for the Bash, rsync, NTFS and Docker code in this repository. Use before writing or changing any .sh or .conf file here, any rsync invocation, mount or delete logic, pg_dump call, or test.
---

# Backup shell rules

This tool moves and deletes a family's only copies of photos and documents. A wrong path or flag
destroys data silently, so every rule below exists because the failure it prevents has happened to
generated shell code before. `bash-defensive-patterns` covers general Bash hygiene; this file
covers what is specific to this project. Where the two disagree, this file wins.

## Bash

- `set -euo pipefail` does not protect code called from `if`, `&&`, `||` or `!`: errexit is off
  for the whole call tree. Check critical commands explicitly (`cmd || return 1`) and never rely on
  errexit for safety. shellcheck's `check-set-e-suppressed` is enabled to catch this.
- Declare, then assign: `local out; out=$(cmd)`. `local out=$(cmd)` hides the exit code.
- Do not pipe into `grep -q` or `head` inside a condition under pipefail; the writer gets SIGPIPE
  and a match reads as failure. Capture the output first or match with `[[ ]]`.
- Build command lines as arrays (`rsync_args+=(--delete)`), never as strings.
- A command that reads stdin (`docker exec`, `ssh`, `rsync`) inside a `while read` loop eats the
  loop's input. Give it `</dev/null`.
- No parsing of `ls`. Use globs, `find -print0`, and timestamp names that sort lexically.
- Numbers above 2^31 printed by `awk` must go through `sprintf("%.0f", x)`; mawk is the default
  awk on Raspberry Pi OS and otherwise prints them in exponent form.

## Deleting and overwriting

- Every `rm -rf`, `mv` or `--delete` target is built from a validated base plus a name matching a
  strict pattern, and uses `"${var:?}"`. Nothing is deleted on the strength of an unchecked
  variable.
- Before any write: the destination must be a mount point (`mountpoint -q`), of the expected
  filesystem type, with the expected UUID or label, and contain the sentinel file. An unplugged
  drive leaves an empty directory on the SD card that looks exactly like a destination.
- Before any `--delete`: the source root must be mounted and non-empty. An unmounted source looks
  like "the user deleted everything" and would move the whole of `latest/` into history.
- `--max-delete` and a dry-run summary guard every run; the threshold comes from the config.

## rsync onto NTFS

- Source paths end in `/`. Without it rsync creates an extra directory level.
- Not `-a`. NTFS stores no owner, group or mode, so use `-rt` plus the explicit flags the config
  defines, with `--no-perms --no-owner --no-group`. Ownership and modes go into the metadata list
  instead.
- History uses `--backup --backup-dir=<timestamp dir>`, not `--link-dest`. Do not combine the two:
  with both, replaced files are deleted rather than moved.
- Symlinks, hard links, FIFOs and sockets cannot live on NTFS in a form Windows can read. Record
  them in the metadata list and keep them out of the transfer.
- Names containing `< > : " | ? * \`, a trailing space or dot, or reserved names (`CON`, `NUL`,
  `COM1`...) cannot be opened on Windows. Mount with `windows_names` so the driver refuses them,
  and report every refusal in the log. A `:` under ntfs3 otherwise creates an alternate data stream.
- Such entries are copied by a second job per source from a tree of links that shows them
  under accepted names. The main job excludes both the original and the saved path; the second
  job includes only the saved paths and excludes everything else, so its `--delete` cannot
  touch the rest of `latest/`. An rsync pattern is matched literally unless it contains `*`,
  `?` or `[`; only then does a backslash escape, so escape a name only in that case.
- Never add `force` to mount a dirty volume. Stop and tell the user to run chkdsk on Windows.
- Check any flag against `rsync --help` on the target before using it (`--mkpath` needs 3.2.3).

## Found by tests and audits in this project

Each of these was a real defect here. Keep its test when changing the code around it.

- Two rsync runs with the same `--backup-dir` in one run overwrite each other's saved versions.
  Every history folder gets one mirror call per source.
- `--files-from` reads lines starting with `#` or `;` as comments, even with `--from0`. Prefix
  entries with `./`.
- A checksum taken right after copying comes from the page cache. Sync and drop caches first.
- Modification time does not say when a file arrived: Immich sets it to the photo date. Use the
  change time (`stat --format=%Z`) to decide whether something changed during a run.
- rsync exits 0 when its output cannot be written, and an empty comparison reads as "no
  differences". Pipe comparisons into the evaluator and check every step's status.
- rsync status 23 in a dry-run comparison means entries could not be examined: a failure, not a
  warning. Status 20 means interrupted: stop the whole run. Status 25 is the `--max-delete` limit.
- Check sources again immediately before copying; they can vanish after planning.
- A FUSE driver started by `mount` inherits every open file descriptor, including the lock.
- Plain `sync` waits for every filesystem on the machine. Use `sync --file-system PATH`.
- `blkid --label` and `--uuid` answer from a cache. Use `--match-token` with `--cache-file /dev/null`.
- Cleanup must survive a lost terminal: no failing `printf` under errexit in the exit handler.

## Docker and PostgreSQL

- A live PostgreSQL data directory is not a backup. Dump with `pg_dump` through
  `docker exec` (no TTY), write to a temporary name, check the exit status, then rename.
- Credentials never appear in this repository, the config or the log. `pg_dump` runs inside the
  container, where the database user needs no password.

## Config

- All settings live in `backup.conf`, which is sourced. No paths, names, sizes or thresholds in
  code. Validate every required setting on start and fail with the setting's name.

## Authoring on Windows

- `.gitattributes` forces LF. A CRLF script fails on the Pi with `bad interpreter`.
- The executable bit does not survive Windows: `git update-index --chmod=+x <file>`.
- Git Bash rewrites arguments starting with `/`. Prefix docker commands that take Linux paths with
  `MSYS_NO_PATHCONV=1`.
- Shell state does not persist between tool calls. Never build a destructive command on a
  variable set in an earlier call.

## Done means run

Code that was not executed is not finished. Before reporting anything as working:

```bash
uvx --from shellcheck-py shellcheck *.sh
uvx --from shfmt-py shfmt -d *.sh
```

then run it in a Debian container (`debian:bookworm-slim`, which has mawk and GNU tools like the
Pi) against temporary directories, including names with spaces, tabs and forbidden characters.
Tests create their data under `mktemp -d` only.
