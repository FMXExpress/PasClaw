#!/bin/sh
# Runs a command on a machine with only the SQLite runtime package: in a
# mount namespace, the directory holding libsqlite3.so.0 is overlaid with
# libsqlite3.so (the -dev package's link) taken out. Nothing outside the
# namespace changes. Exit 77 when that cannot be done here (not root, no
# unshare or overlayfs, no system SQLite), so a caller can skip.
#
# usage: sqlite-runtime-only.sh COMMAND [ARGS...]
set -u
lib=$(ldconfig -p 2>/dev/null | awk '$1 == "libsqlite3.so.0" { print $NF; exit }')
[ -n "$lib" ] || { echo "no libsqlite3.so.0 in the loader cache"; exit 77; }
dir=$(cd "$(dirname "$lib")" && pwd -P)
[ -e "$dir/libsqlite3.so" ] || [ -L "$dir/libsqlite3.so" ] || { echo "libsqlite3.so is not installed here: nothing to hide"; exit 77; }
unshare -m true 2>/dev/null || { echo "cannot make a mount namespace here"; exit 77; }
t=$(mktemp -d) || exit 77
mkdir -p "$t/u" "$t/w"
unshare -m sh -c '
  dir=$1; t=$2; shift 2
  mount -t overlay overlay -o "lowerdir=$dir,upperdir=$t/u,workdir=$t/w" "$dir" || exit 77
  rm -f "$dir/libsqlite3.so"
  exec "$@"' sh "$dir" "$t" "$@"
rc=$?
rm -rf "$t"
exit $rc
