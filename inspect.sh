#!/usr/bin/env bash
# Read-only survey of a server and its data root. Prints a report to stdout.
# Usage: sudo ./inspect.sh ROOT [TREE_DEPTH] [TYPE_DEPTH] > inspect.txt

set -uo pipefail

readonly DEFAULT_TREE_DEPTH=3
readonly DEFAULT_TYPE_DEPTH=2
readonly TOP_EXTENSIONS=8
readonly TOP_ROWS=25
readonly SAMPLES_PER_FLAG=5
readonly BIG_FILE_BYTES=$((1024 * 1024 * 1024))
readonly LONG_PATH_CHARS=240
readonly MODEL_EXTENSIONS='gguf|safetensors|pt|pth|ckpt|onnx|bin|tflite|h5|npz|mlmodel'
readonly TOOLS=(rsync find awk sort numfmt python3 docker ntfs-3g ntfsfix
  mountpoint findmnt lsblk getfacl udisksctl hdparm flock)

workdir=''

usage() {
  printf 'Usage: %s ROOT [TREE_DEPTH] [TYPE_DEPTH]\n' "${0##*/}" >&2
  exit 2
}

section() {
  printf '\n===== %s =====\n' "$1"
}

have() {
  command -v "$1" >/dev/null 2>&1
}

try() {
  printf '$ %s\n' "$*"
  "$@" 2>&1 || printf '(exit %d)\n' "$?"
}

first_line() {
  local line=''
  IFS= read -r line || true
  printf '%s\n' "$line"
}

cleanup() {
  [[ -n $workdir ]] && rm -rf -- "${workdir:?}"
}

report_system() {
  section 'SYSTEM'
  try uname -srm
  if [[ -r /etc/os-release ]]; then
    (
      # shellcheck source=/dev/null
      . /etc/os-release
      printf 'os: %s\n' "${PRETTY_NAME:-unknown}"
    )
  fi
  if [[ -r /proc/device-tree/model ]]; then
    printf 'model: %s\n' "$(tr -d '\0' </proc/device-tree/model)"
  fi
  printf 'bash: %s\n' "$BASH_VERSION"
  printf 'user: %s (uid %s)\n' "$(id -un)" "$EUID"
  printf 'date: %s\n' "$(date '+%F %T %Z')"
  try free -h
}

report_tools() {
  local tool
  section 'TOOLS'
  for tool in "${TOOLS[@]}"; do
    printf '%-12s %s\n' "$tool" "$(command -v "$tool" || printf 'MISSING')"
  done
  printf 'awk is: %s\n' "$(readlink -f "$(command -v awk)")"
  have rsync && rsync --version | first_line
  # shellcheck disable=SC2185
  have find && find --version | first_line
  have python3 && python3 --version
  if have dpkg-query; then
    # shellcheck disable=SC2016
    try dpkg-query -W -f '${Package} ${Version}\n' rsync ntfs-3g acl coreutils findutils
  fi
}

report_ntfs() {
  section 'NTFS SUPPORT'
  grep -E 'ntfs|fuseblk' /proc/filesystems || printf 'no ntfs entry in /proc/filesystems yet\n'
  if have modinfo; then
    try modinfo -F filename ntfs3
  fi
}

report_storage() {
  section 'BLOCK DEVICES'
  try lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT
  section 'MOUNTS'
  try findmnt --real -o TARGET,SOURCE,FSTYPE,OPTIONS
  section 'FSTAB'
  try findmnt --fstab -o TARGET,SOURCE,FSTYPE
  section 'DISK USAGE'
  try df -hT -x tmpfs -x devtmpfs -x overlay
}

report_postgres() {
  local name image user db
  section 'POSTGRES CONTAINERS'
  while IFS=$'\t' read -r name image; do
    [[ $image =~ postgres|pgvecto|pgvector ]] || continue
    user=$(docker exec "$name" printenv POSTGRES_USER </dev/null 2>/dev/null) || user=''
    db=$(docker exec "$name" printenv POSTGRES_DB </dev/null 2>/dev/null) || db=''
    printf '%s  image=%s  user=%s  db=%s\n' "$name" "$image" "$user" "$db"
    docker exec "$name" pg_dump --version </dev/null 2>&1
    docker exec "$name" psql -U "$user" -d "$db" -Atc \
      'select pg_size_pretty(pg_database_size(current_database()))' </dev/null 2>&1
  done < <(docker ps --format '{{.Names}}\t{{.Image}}' 2>/dev/null)
}

report_docker() {
  local name
  section 'DOCKER'
  if ! have docker; then
    printf 'docker: not installed\n'
    return
  fi
  try docker info --format 'data-root={{.DockerRootDir}} driver={{.Driver}} server={{.ServerVersion}}'
  try docker compose version --short
  try docker compose ls --all
  try docker ps --all --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
  try docker volume ls

  section 'CONTAINER MOUNTS'
  while IFS= read -r name; do
    printf '%s\n' "$name"
    docker inspect --format \
      '{{range .Mounts}}  {{.Type}}  {{.Source}} -> {{.Destination}}{{if not .RW}} (ro){{end}}{{println}}{{end}}' \
      "$name" </dev/null 2>&1 | grep -v '^$'
  done < <(docker ps --all --format '{{.Names}}' 2>/dev/null | sort)

  report_postgres
}

scan_tree() {
  local root=$1 tree_depth=$2 type_depth=$3
  find "$root" -mindepth 1 -printf '%y\t%s\t%n\t%U:%G\t%d\t%P\n' 2>"$workdir/find.err" |
    awk -F '\t' \
      -v tree_depth="$tree_depth" -v type_depth="$type_depth" \
      -v big="$BIG_FILE_BYTES" -v long_path="$LONG_PATH_CHARS" \
      -v model_re="^(${MODEL_EXTENSIONS})\$" -v out="$workdir" '
      function num(x) {
        return sprintf("%.0f", x)
      }
      function flag(label) {
        print label "\t" path > (out "/flags.tsv")
      }
      {
        type = $1; size = $2; links = $3; owner = $4; depth = $5
        path = substr($0, length($1) + length($2) + length($3) + length($4) + length($5) + 6)
        n = split(path, parts, "/")
        base = parts[n]
        kinds[type]++

        if (base ~ /[<>:"|?*\\]/) flag("character Windows forbids")
        if (base ~ /[ .]$/) flag("name ends in space or dot")
        if (base ~ /[\001-\037\177]/) flag("control character in name")
        stem = toupper(base)
        sub(/\..*$/, "", stem)
        if (stem ~ /^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$/) flag("reserved Windows name")
        if (length(path) > long_path) flag("path longer than " long_path " chars")
        if (type == "l") flag("symlink")
        if (type == "f" && links > 1) flag("hard-linked file")
        if (type != "f" && type != "d" && type != "l") flag("special file")

        if (type == "d") {
          if (depth <= tree_depth) seen[path] = 1
          next
        }
        if (type != "f") next

        total_size += size
        total_files++
        dir_depth = depth - 1

        limit = dir_depth < tree_depth ? dir_depth : tree_depth
        prefix = ""
        for (i = 1; i <= limit; i++) {
          prefix = (i == 1) ? parts[1] : prefix "/" parts[i]
          tree_size[prefix] += size
          tree_count[prefix]++
          seen[prefix] = 1
        }

        limit = dir_depth < type_depth ? dir_depth : type_depth
        group = "."
        for (i = 1; i <= limit; i++) group = (i == 1) ? parts[1] : group "/" parts[i]

        ext = "(none)"
        if (match(base, /\.[A-Za-z0-9_-]+$/) && RSTART > 1 && RLENGTH <= 12)
          ext = tolower(substr(base, RSTART + 1))

        ext_size[group SUBSEP ext] += size
        ext_count[group SUBSEP ext]++
        group_size[group] += size
        group_count[group]++
        all_size[ext] += size
        all_count[ext]++
        owners[group SUBSEP owner]++

        if (ext ~ model_re) {
          dir = (n > 1) ? substr(path, 1, length(path) - length(base) - 1) : "."
          model_size[dir] += size
          model_count[dir]++
        }
        if (size >= big) print size "\t" path > (out "/big.tsv")
      }
      END {
        printf "files: %d\n", total_files
        printf "total size: %.1f GiB\n", total_size / 1073741824
        printf "directories: %d\n", kinds["d"]
        printf "symlinks: %d\n", kinds["l"]

        for (p in seen)
          print p "\t" num(tree_size[p]) "\t" (tree_count[p] + 0) > (out "/tree.tsv")
        for (g in group_size)
          print g "\t(total)\t" num(group_size[g]) "\t" group_count[g] > (out "/types.tsv")
        for (key in ext_size) {
          split(key, k, SUBSEP)
          print k[1] "\t" k[2] "\t" num(ext_size[key]) "\t" ext_count[key] > (out "/types.tsv")
        }
        for (e in all_size)
          print e "\t" num(all_size[e]) "\t" all_count[e] > (out "/all.tsv")
        for (key in owners) {
          split(key, k, SUBSEP)
          print k[1] "\t" k[2] "\t" owners[key] > (out "/owners.tsv")
        }
        for (d in model_size)
          print d "\t" num(model_size[d]) "\t" model_count[d] > (out "/models.tsv")
      }'
}

humanise() {
  numfmt --field="$1" --delimiter=$'\t' --to=iec --suffix=B
}

print_tree() {
  section "DIRECTORY TREE (depth $1): size, files, path"
  LC_ALL=C sort -t $'\t' -k1,1 "$workdir/tree.tsv" | humanise 2 |
    awk -F '\t' '{ printf "%8s %9d  %s/\n", $2, $3, $1 }'
}

print_types() {
  section 'FILE TYPES, WHOLE ROOT: extension, size, files'
  sort -t $'\t' -k2,2nr "$workdir/all.tsv" | awk -v top="$TOP_ROWS" 'NR <= top' | humanise 2 |
    awk -F '\t' '{ printf "  %-14s %8s %9d\n", $1, $2, $3 }'

  section "FILE TYPES PER FOLDER (depth $1): extension, size, files"
  LC_ALL=C sort -t $'\t' -k1,1 -k3,3nr "$workdir/types.tsv" | humanise 3 |
    awk -F '\t' -v top="$TOP_EXTENSIONS" '
      $1 != previous { previous = $1; rank = 0; printf "\n%s/\n", $1 }
      rank++ <= top { printf "  %-14s %8s %9d\n", $2, $3, $4 }'
}

print_owners() {
  section 'OWNERS PER FOLDER: uid:gid x files'
  LC_ALL=C sort -t $'\t' -k1,1 -k3,3nr "$workdir/owners.tsv" |
    awk -F '\t' '
      $1 != previous { if (NR > 1) printf "\n"; previous = $1; printf "%s/ ", $1 }
      { printf " %s x%d", $2, $3 }
      END { printf "\n" }'
}

print_models() {
  section 'DIRECTORIES WITH MODEL-LIKE FILES: size, files, path'
  if [[ ! -s $workdir/models.tsv ]]; then
    printf 'none\n'
    return
  fi
  sort -t $'\t' -k2,2nr "$workdir/models.tsv" | awk -v top="$TOP_ROWS" 'NR <= top' | humanise 2 |
    awk -F '\t' '{ printf "%8s %6d  %s/\n", $2, $3, $1 }'
}

print_big_files() {
  section 'LARGEST FILES'
  if [[ ! -s $workdir/big.tsv ]]; then
    printf 'none above the threshold\n'
    return
  fi
  printf 'files of 1 GiB or more: %d\n' "$(wc -l <"$workdir/big.tsv")"
  sort -t $'\t' -k1,1nr "$workdir/big.tsv" | awk -v top="$TOP_ROWS" 'NR <= top' | humanise 1 |
    awk -F '\t' '{ printf "%8s  %s\n", $1, $2 }'
}

print_flags() {
  section 'NAMES AND FILE KINDS THAT NEED CARE ON NTFS'
  if [[ ! -s $workdir/flags.tsv ]]; then
    printf 'none\n'
    return
  fi
  LC_ALL=C sort -t $'\t' -k1,1 "$workdir/flags.tsv" |
    awk -F '\t' -v samples="$SAMPLES_PER_FLAG" '
      $1 != previous {
        if (NR > 1) printf "  (%d in total)\n", count
        previous = $1; count = 0; printf "%s:\n", $1
      }
      count++ < samples { printf "  %s\n", substr($0, length($1) + 2) }
      END { printf "  (%d in total)\n", count }'
}

print_case_collisions() {
  local root=$1
  section 'PATHS THAT DIFFER ONLY BY ASCII CASE'
  find "$root" -mindepth 1 -printf '%P\n' 2>/dev/null |
    tr '[:upper:]' '[:lower:]' | LC_ALL=C sort | uniq -d >"$workdir/case.txt"
  printf 'collisions: %d\n' "$(wc -l <"$workdir/case.txt")"
  awk -v top="$SAMPLES_PER_FLAG" 'NR <= top { print "  " $0 }' "$workdir/case.txt"
}

report_data_root() {
  local root=$1 tree_depth=$2 type_depth=$3
  section "DATA ROOT $root"
  try findmnt -T "$root" -o TARGET,SOURCE,FSTYPE,OPTIONS
  scan_tree "$root" "$tree_depth" "$type_depth"
  if [[ -s $workdir/find.err ]]; then
    printf 'unreadable paths: %d (run with sudo for a full survey)\n' "$(wc -l <"$workdir/find.err")"
  fi
  touch "$workdir"/{tree,types,all,owners}.tsv
  print_tree "$tree_depth"
  print_types "$type_depth"
  print_owners
  print_models
  print_big_files
  print_flags
  print_case_collisions "$root"
}

main() {
  [[ $# -ge 1 && $# -le 3 ]] || usage
  local root=${1%/}
  local tree_depth=${2:-$DEFAULT_TREE_DEPTH}
  local type_depth=${3:-$DEFAULT_TYPE_DEPTH}
  [[ -d $root ]] || {
    printf 'not a directory: %s\n' "$root" >&2
    exit 1
  }
  workdir=$(mktemp -d) || exit 1
  trap cleanup EXIT

  ((EUID == 0)) || printf 'WARNING: not running as root, some folders may be unreadable\n'
  report_system
  report_tools
  report_ntfs
  report_storage
  report_docker
  report_data_root "$root" "$tree_depth" "$type_depth"
  section "DONE in ${SECONDS}s"
}

main "$@"
