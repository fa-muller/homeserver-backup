# homeserver-backup

Backs up a Raspberry Pi home server to an external USB drive. You plug the drive into the Pi and
start the backup over SSH. Afterwards the drive can be plugged into any Windows, macOS or Linux
machine and the files copied straight out of it.

## What ends up on the drive

```
server-backups/
  latest/                 complete current copy, ordinary files
    data/                 one folder per source in backup.conf
    _backup/
      databases/*.sql     PostgreSQL dumps
      permissions/*.list  owners, modes and symlinks of every source entry
      renamed/*.list      original names of entries saved under another name
  2026-12-19_231500/      what that run replaced or removed from latest/
  2026-12-19_231500_damaged/   only if a copy failed its checksum and was written again
  logs/                   one log per run, plus the lists of copies still to be checksummed
  time-machine/           only if you use time-machine.sh: the full state after a given run
```

`latest/` is always the full copy. When a file changes or disappears on the server, the next run
moves the old version from `latest/` into that run's timestamp folder, under the same path.
Nothing on the drive is ever deleted, and old runs are never pruned. To get a file as it was
before a given run, look in that run's folder.

## Setup on the Pi

```bash
sudo apt install rsync ntfs-3g
git clone https://github.com/fa-muller/homeserver-backup.git
cd homeserver-backup
cp backup.conf.example backup.conf
```

Then fill in `backup.conf`: the sources and exclusions, the database containers, and the drive's
UUID (`sudo blkid` with the drive plugged in). Every setting is explained in the file.
`backup.conf` is ignored by git, so it stays on this machine and `git pull` never changes it. If a
run reports a missing setting after an update, copy that setting over from `backup.conf.example`.

## Running a backup

Plug in the drive, then:

```bash
sudo ./backup.sh --dry-run    # shows what would be copied and moved, writes nothing to the drive
sudo ./backup.sh
```

The dry run also works without the drive: it then shows what a first backup would copy and
which entries would be saved under another name.

Start long runs inside `tmux` or `screen` so a dropped SSH connection does not stop them. The
script mounts the drive, runs, and unmounts it again; when it prints "safe to unplug", it is.
If a run is interrupted, start it again: nothing is lost, and the files the interrupted run
copied are checksummed by the next one.

A run does this, in order:

1. Checks that the sources are mounted and not empty, and that the drive is the expected one.
2. Dumps the databases, records owners and modes, and works out which names the drive
   cannot store.
3. Plans the copy. If more than `MAX_DELETIONS` items would leave `latest/`, it stops and asks
   for `--allow-deletions`. This catches an unmounted or damaged source before it empties
   `latest/` into history.
4. Checks the sources again and copies with rsync. If items vanish from the server while it
   copies, it stops moving them after `MAX_DELETIONS` more than planned.
5. Verifies (see below) and prints `RESULT: OK` or `RESULT: FAILED`. The exit status is 0 or 1.

## Verification

Set by `VERIFY` in `backup.conf`:

| Value | What is checked | Cost |
|---|---|---|
| `changed` | Every file is on the drive with the right size and time. Files copied since the last successful check are read back from the drive and checksummed against the server. | Proportional to what changed |
| `full` | Every file on both sides is read and checksummed. Finds damage to old files too. | Reads the whole backup |
| `off` | Nothing. A run in which rsync reports any error then ends as failed, because nothing examines the errors. | None |

Before checksumming, the file cache is cleared so that the data really comes from the drive. A file that
changed on the server while the run was copying is not judged in that run; it stays on the
list and is checked by the next one.

A file that fails its checksum is copied once more; the damaged copy is kept in the `_damaged`
folder. If it fails again the run ends as failed, and the next run checks that file again.
Run `full` now and then: `changed` cannot notice a file that went bad on the drive after it was
verified.

## Names the drive cannot store

Windows, and therefore the drive, refuses names that contain `< > : " | ? * \` or control
characters, that end in a space or dot, or that are reserved, such as `NUL`. With
`RENAME_UNSUPPORTED="yes"` (the default) such a file or folder is saved under an accepted name:
each refused character becomes `RENAME_REPLACEMENT` (`_`), trailing spaces and dots are
dropped, and a reserved name gets the replacement in front. If that name is already taken in
the same folder, a short code is added, as in `name~3fa9c2.txt`. Everything else stays where
it is, so the entry sits in its usual folder in `latest/`.

Each run lists these entries with their original names, and stores the original names in
`latest/_backup/renamed/<source>.list`. `restore.sh` reads that list and puts the names back.
History works for them like for any other file.

With `RENAME_UNSUPPORTED="no"` such entries are left out and reported on every run.

## What is not copied

- Paths listed under `EXCLUDE_<source>` in `backup.conf`.
- Names that are not valid UTF-8. The drive refuses these too, and they cannot be renamed
  automatically: the run ends as failed and the log shows rsync's messages. Rename them on the
  server, for example with `convmv`.
- Symlinks, sockets and pipes. Symlinks are recorded in the permissions list and recreated by
  a restore.
- Raw database folders should be excluded; the dumps replace them.

Two more things to know: names that differ only in upper and lower case are both stored, but
Windows can open only one of them; and an empty folder removed on the server just disappears
from `latest/`, since it holds no data to keep.

## Seeing the backup as it was at a date

With the drive mounted, for example at `/mnt/backup-drive`:

```bash
sudo ./time-machine.sh /mnt/backup-drive/server-backups 2026-12-21
sudo ./time-machine.sh /mnt/backup-drive/server-backups "2026-12-21 14:30"
```

This builds `time-machine/<run>/`, laid out like `latest/`, with every file as it was after the
last run started by then. A date without a time means the end of that day; the name of a dated
folder also works.
The folder consists of hard links to files already on the drive, so it takes almost no space, and
every computer shows them as ordinary files.

- Copy files out before editing them. A hard link is the same file under a second name, so an edit
  inside `time-machine/` also changes the backup.
- You can delete a folder in `time-machine/` whenever you like; the backup keeps its files.
- Keep `logs/`. Only the logs record which files a run added; the script refuses to guess if one
  is missing.

## Restoring

To get single files back, copy them out of `latest/` (or an older version out of a timestamp
folder) with any file manager, on any computer.

To put a whole source back onto a Linux server, mount the drive read-only and run `restore.sh`
once per source:

```bash
sudo mkdir -p /mnt/backup-drive
sudo mount -t ntfs-3g -o ro /dev/sdX1 /mnt/backup-drive      # find the device with: sudo blkid
sudo ./restore.sh /mnt/backup-drive/server-backups data /mnt/data
sudo ./restore.sh /mnt/backup-drive/server-backups projects /mnt/data/apps/projects
```

The script reads `backup.conf`. On a new server, take your old one from the backup: if this folder
lies inside a source, it is in `latest/` under the same path. Otherwise a fresh copy of
`backup.conf.example` also works, as long as you had not changed the names under "Layout on the
drive".

It copies the files, checks that they arrived, gives renamed entries their original names
back, and re-applies owners, modes and symlinks. It only reads the backup. The target folder
must exist and be empty; `--overwrite` allows a folder that already holds files, whose
versions are then replaced by the backed-up ones.

The target must be a Linux filesystem such as ext4. A FAT, exFAT or NTFS target cannot hold
owners, modes or symlinks, and FAT32 cannot hold files above 4 GB; the script warns about it.
Note that `fdisk` may label a partition "W95 FAT32 (LBA)" although it holds ext4: that is only
the partition table's type field. `lsblk -f` shows the real filesystem.

To restore a database into a fresh, empty container, after the service's own folders are back:

```bash
docker exec -i <container> sh -c 'psql -U "$POSTGRES_USER" -d postgres' \
  < /mnt/backup-drive/server-backups/latest/_backup/databases/<name>.sql
```

`restore-permissions.sh LIST TARGET` does only the owners, modes and symlinks, for a copy made
by hand.

## Development

```bash
uvx --from shellcheck-py shellcheck *.sh tests/run.sh
uvx --from shfmt-py shfmt -d *.sh tests/run.sh
docker build -t homeserver-backup-test tests
docker run --rm --privileged -v "$PWD":/repo:ro homeserver-backup-test bash /repo/tests/run.sh
```

The tests create a real NTFS volume in the container and run the script against it, including
damaged writes, a missing drive, an unmounted source, a mass deletion and a full restore
that must reproduce the source exactly. `inspect.sh ROOT`
prints a read-only survey of a server, used to choose sources and exclusions.
