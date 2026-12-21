# homeserver-backup

Manual, incremental backup of a Raspberry Pi home server to an external USB drive. The owner
plugs the drive into the Pi, starts the backup over SSH, and must be able to plug the same drive
into any Windows, macOS or Linux machine and copy files straight out of it.

Code is written on Windows and moved to the Pi through GitHub (`git pull` on the Pi).

## Decisions made with the owner

- **Drive:** NTFS, unencrypted, WD Elements 14 TB. Not to be reformatted.
- **Layout on the drive:** `<drive>/server-backups/` holding `latest/`, one folder per run named
  by timestamp, and `logs/`.
  - `latest/` is always the complete current copy as real files, never links.
  - A timestamp folder holds only the previous versions of files that run replaced or deleted
    (rsync `--backup-dir`). A run that changes nothing leaves no folder.
  - `<timestamp>_damaged/` appears only when a copy failed its checksum and was written again.
  - `logs/unverified-<source>.list` holds copies not yet checksummed; it is written before
    copying so an interrupted run is checked by the next one.
- **Time machine:** `time-machine.sh BACKUP_DIR DATE` builds `time-machine/<run>/` from hard links:
  the full state after the last run started by that date. The owner considered full dated
  snapshots instead and kept the layout above. Dated folders do not record what a run added, only
  its log does, so logs must never be pruned and their `copying` and `>f+++++++++` lines must
  stay readable for the script.
- **Verification:** `VERIFY` is `changed` (default), `full` or `off`. The owner asked for an
  integrity and completeness check that can be switched off, and that nothing is ever deleted.
- **Names Windows cannot store:** saved under an accepted name by default
  (`RENAME_UNSUPPORTED`), with the original name recorded so `restore.sh` puts it back. The
  owner asked for this after the first dry run reported 27 such names.
- **Restore:** `restore.sh BACKUP_DIR SOURCE TARGET` rebuilds a source on a Linux filesystem
  with original names, owners, modes and symlinks. The server's data disk is ext4, although
  `fdisk` labels its partition "W95 FAT32 (LBA)".
- **Open defaults, not yet confirmed by the owner:** the script mounts and unmounts the drive
  itself; history is never pruned.
- **Source:** everything under `/mnt/nvme` on the Pi. Priority is photos, media and documents.
  Trained models (the fine-tuned Laya and later ones) are on the NVMe too; a deleted model must
  stay retrievable from history.
- **Databases:** `pg_dump` of the Immich and Paperless databases on each run, no containers
  stopped. Raw database folders are not copied. Wiki.js is unused and left out.
- **Permissions:** files in `latest/` are plain. Owner, group, mode and symlinks are saved in a
  text list so a restore on Linux can re-apply them.
- **Config:** `backup.conf` next to the script, Bash syntax, sourced. No values in code. It is
  git-ignored and was removed from the history because it describes the owner's setup; only
  `backup.conf.example`, with made-up values, is tracked. A new setting goes into the example,
  and the owner has to add it to the `backup.conf` on the Pi by hand.
- **Language:** Bash. Runtime dependencies beyond what Raspberry Pi OS ships need a reason.
- **Docs:** one `README.md`. No other documentation files.

## Code style

- Google Shell Style Guide: 2-space indent, `snake_case` functions, `UPPER_CASE` constants,
  `main "$@"` at the bottom, `[[ ]]`, `printf` over `echo`.
- Comments only where the reason is not visible in the code. No banner comments, no restating.
- Small functions with one job. No abstraction the current requirements do not need.
- Follow the `backup-shell-rules` skill for everything touching rsync, mounts, deletes or Docker.

## Checks

```bash
uvx --from shellcheck-py shellcheck *.sh tests/run.sh
uvx --from shfmt-py shfmt -d *.sh tests/run.sh
docker build -t homeserver-backup-test tests
MSYS_NO_PATHCONV=1 timeout 570 docker run --rm --privileged \
  -v "D:/code/homeserver-backup:/repo:ro" homeserver-backup-test timeout 540 bash /repo/tests/run.sh
```

The tests run `backup.sh` against a real NTFS volume and take about five minutes. Git Bash on
this machine has no rsync and uses gawk where the Pi uses mawk, so anything touching rsync, awk
or mounts is only proven by the container tests.

Every defect found so far has a test; add one for each new defect before fixing it. Never kill
a running test container: its dead mounts make later runs hang until Docker Desktop is restarted.

## Working notes

- `submissions/` is git-ignored and holds files the owner pastes in (compose files, inspection
  output). They contain passwords and personal folder names: never commit, quote or upload them.
- `inspect.sh ROOT` is a read-only survey the owner runs on the Pi.
- The GitHub repository is public for now. No secrets or personal names go into tracked files.
