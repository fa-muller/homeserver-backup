# homeserver-backup

Backs up a Raspberry Pi home server to an external USB drive. You plug the drive into the Pi and
start the backup over SSH. Afterwards the drive can be plugged into any Windows, macOS or Linux
machine and the files copied straight out of it.

## What ends up on the drive

```
server-backups/
  latest/                 complete current copy, ordinary files
    nvme/                 one folder per source in backup.conf
    _backup/
      databases/*.sql     PostgreSQL dumps
      permissions/*.list  owners, modes and symlinks of every source entry
  2026-12-19_231500/      what that run replaced or removed from latest/
  2026-12-19_231500_damaged/   only if a copy failed its checksum and was written again
  logs/                   one log per run, plus the lists of copies still to be checksummed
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
```

Then check `backup.conf`: the sources and exclusions, the database containers, and the drive's
UUID (`sudo blkid` with the drive plugged in). Every setting is explained in the file.

## Running a backup

Plug in the drive, then:

```bash
sudo ./backup.sh --dry-run    # shows what would be copied and moved, writes nothing to the drive
sudo ./backup.sh
```

The dry run also works without the drive: it then shows what a first backup would copy and
which names the drive would refuse.

Start long runs inside `tmux` or `screen` so a dropped SSH connection does not stop them. The
script mounts the drive, runs, and unmounts it again; when it prints "safe to unplug", it is.
If a run is interrupted, start it again: nothing is lost, and the files the interrupted run
copied are checksummed by the next one.

A run does this, in order:

1. Checks that the sources are mounted and not empty, and that the drive is the expected one.
2. Dumps the databases and records owners and modes.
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

## What is not copied

- Paths listed under `EXCLUDE_<source>` in `backup.conf`.
- Entries whose names Windows cannot store: names containing `< > : " | ? * \`, ending in a
  space or dot, or reserved names such as `NUL`. The run warns and lists them in the log every
  time until they are renamed on the server.
- Names that are not valid UTF-8. The drive refuses these too, but they cannot be listed: the
  run ends as failed and the log shows rsync's messages. Rename them, for example with `convmv`.
- Symlinks, sockets and pipes. Symlinks are recorded in the permissions list.
- Raw database folders should be excluded; the dumps replace them.

Two more things to know: names that differ only in upper and lower case are both stored, but
Windows can open only one of them; and an empty folder removed on the server just disappears
from `latest/`, since it holds no data to keep.

## Restoring

Copy what you need out of `latest/` (or an older version out of a timestamp folder) with any
file manager.

To put data back onto a Linux server with its original owners and modes:

```bash
sudo cp -R /mnt/backup-drive/server-backups/latest/nvme/. /mnt/nvme/
sudo ./restore-permissions.sh /mnt/backup-drive/server-backups/latest/_backup/permissions/nvme.list /mnt/nvme
```

To restore a database into a fresh, empty container:

```bash
docker exec -i <container> sh -c 'psql -U "$POSTGRES_USER" -d postgres' \
  < /mnt/backup-drive/server-backups/latest/_backup/databases/<name>.sql
```

## Development

```bash
uvx --from shellcheck-py shellcheck *.sh tests/run.sh
uvx --from shfmt-py shfmt -d *.sh tests/run.sh
docker build -t homeserver-backup-test tests
docker run --rm --privileged -v "$PWD":/repo:ro homeserver-backup-test bash /repo/tests/run.sh
```

The tests create a real NTFS volume in the container and run the script against it, including
damaged writes, a missing drive, an unmounted source and a mass deletion. `inspect.sh ROOT`
prints a read-only survey of a server, used to choose sources and exclusions.
