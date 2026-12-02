#!/bin/bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || ! -d "$1" || -n "$(find "$1" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    echo "Usage: $0 EMPTY_DIRECTORY [FILE_COUNT]" >&2
    exit 2
fi

root=$(cd "$1" && pwd -P)
count=${2:-0}
if [[ ! "$count" =~ ^(0|[1-9][0-9]{0,5}|1000000)$ ]]; then
    echo "FILE_COUNT must be between 0 and 1000000." >&2
    exit 2
fi

mkdir -p "$root"/{cargo/target/debug,node/node_modules/package,python/.venv,chromium/out,Album.photoslibrary,unreadable}
printf '[workspace]\n' > "$root/cargo/Cargo.toml"
printf '[package]\nname = "fixture"\nversion = "0.1.0"\n' > "$root/cargo/target/CACHEDIR.TAG"
printf '{}' > "$root/node/package.json"
printf '{}' > "$root/node/package-lock.json"
printf 'home = /usr/bin\n' > "$root/python/.venv/pyvenv.cfg"
printf '[project]\nname = "fixture"\n' > "$root/python/pyproject.toml"
printf 'is_debug = true\n' > "$root/chromium/out/args.gn"
printf 'fixture\n' > "$root/unreadable/secret"
printf 'fixture\n' > "$root/Album.photoslibrary/resource"
dd if=/dev/urandom of="$root/cargo/target/debug/artifact" bs=4096 count=8 2>/dev/null
cp -c "$root/cargo/target/debug/artifact" "$root/cloned-artifact"
ln "$root/cargo/target/debug/artifact" "$root/linked-artifact"
mkfile -n 64m "$root/sparse"
ln -s . "$root/loop"
ln -s / "$root/outside"
printf 'fixture\n' > "$root/"$'café\nname'

(
    cd "$root"
    for i in {1..25}; do
        segment="deep-${i}-abcdefghijklmnopqrstuvwxyz0123456789"
        mkdir "$segment"
        cd "$segment"
    done
    printf 'fixture\n' > deepest
)

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Heft GIT_COMMITTER_NAME=Heft
export GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_EMAIL=fixture@example.invalid
fixture_git() { git -c core.hooksPath=/dev/null "$@"; }
fixture_git init -q -b main "$root/project"
fixture_git init -q --bare "$root/upstream.git"
mkdir -p "$root/project/build"
printf 'is_debug = true\n' > "$root/project/build/args.gn"
printf 'tracked\n' > "$root/project/build/tracked"
printf '/out/\n' > "$root/project/.gitignore"
fixture_git -C "$root/project" add .
fixture_git -C "$root/project" commit -qm initial
fixture_git -C "$root/project" remote add origin "$root/upstream.git"
fixture_git -C "$root/project" push -qu origin main
for kind in clean dirty unpushed; do
    fixture_git -C "$root/project" worktree add -q --track -b "$kind" "$root/$kind" origin/main
    mkdir "$root/$kind/out"
    printf 'fixture\n' > "$root/$kind/out/held-open"
    printf 'is_debug = true\n' > "$root/$kind/out/args.gn"
done
printf 'dirty\n' >> "$root/dirty/build/tracked"
fixture_git -C "$root/unpushed" commit -qm ahead --allow-empty

chmod 000 "$root/unreadable"
if (( count > 0 )); then
    python3 - "$root" "$count" <<'PY'
import os
import shutil
import sys

root = os.path.join(sys.argv[1], "bulk")
remaining = int(sys.argv[2])
os.mkdir(root)
for index in range((remaining + 999) // 1000):
    if shutil.disk_usage(root).free < 384 * 1024**2:
        sys.exit("Fixture generation stopped with less than 384 MiB free.")
    directory = os.path.join(root, f"batch-{index:04d}")
    os.mkdir(directory)
    count = min(1000, remaining)
    for file in range(count):
        os.close(os.open(os.path.join(directory, f"file-{index:04d}-{file:04d}"), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
    remaining -= count
PY
fi
