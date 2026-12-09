#!/usr/bin/env bash
# Fail if any Mach-O in a prebuild directory needs a newer macOS than the
# deployment target, or links anything other than system libraries and files
# shipped beside it.
#
# Usage: scripts/check-macos-prebuild.sh <dir> [max-macos-version]
set -euo pipefail

DIR="${1:?prebuild dir required}"
MAX="${2:-${MACOSX_DEPLOYMENT_TARGET:-14.0}}"

ver_gt() { # a > b ?
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]
}

status=0
count=0
while IFS= read -r f; do
  file -b "$f" | grep -q 'Mach-O' || continue
  count=$((count + 1))
  minos="$(vtool -show-build "$f" 2>/dev/null | awk '/minos/{print $2; exit}')"
  if [ -z "$minos" ]; then
    minos="$(otool -l "$f" | awk '/LC_VERSION_MIN_MACOSX/{f=1} f&&/version/{print $2; exit}')"
  fi
  if [ -z "$minos" ]; then
    echo "FAIL $f: no minimum macOS version recorded"; status=1
  elif ver_gt "$minos" "$MAX"; then
    echo "FAIL $f: minos $minos > $MAX"; status=1
  else
    echo "ok   $f: minos $minos"
  fi
  # First line of otool -L is the file itself; for dylibs the second is its own id.
  while IFS= read -r dep; do
    case "$dep" in
      /usr/lib/*|/System/Library/*|@rpath/*|@loader_path/*) ;;
      *) echo "FAIL $f: links $dep"; status=1 ;;
    esac
  done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
done < <(find "$DIR" -type f)

if [ "$count" -eq 0 ]; then
  echo "FAIL no Mach-O files under $DIR"; status=1
fi
exit "$status"
