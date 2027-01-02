#!/usr/bin/env bash
# Mounts a Waydroid system image read-only and prepares Android's runtime.
# Usage: ./setup-rootfs.sh [path/to/system.img]      Undo: ./setup-rootfs.sh --down
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
if [ -n "${PIDROID_STATE_DIR:-}" ]; then
  work=$PIDROID_STATE_DIR
elif [ -d "$here/work" ]; then
  work=$here/work
else
  work=${XDG_STATE_HOME:-"$HOME/.local/state"}/pidroid
fi
sys=$work/system-img
rt=$work/runtime-img

if [ "${1:-}" = --down ]; then
  for m in "$rt" "$sys"; do
    if mountpoint -q "$m"; then sudo umount "$m"; fi
  done
  exit 0
fi

img=${1:-/var/lib/waydroid/images/system.img}
sudo test -f "$img" || { echo "No image at $img (pass its path)"; exit 1; }
mkdir -p "$sys" "$rt" "$work/apex"
mountpoint -q "$sys" || sudo mount -o loop,ro "$img" "$sys"

# The image is normally a whole root tree with system/ inside it.
root=$sys/system
[ -d "$root" ] || root=$sys

apex=
for name in com.android.runtime com.google.android.runtime; do
  for cand in "$root/apex/$name" "$root/apex/$name.apex" "$root/apex/$name.capex"; do
    if [ -e "$cand" ]; then apex=$cand; break 2; fi
  done
done
[ -n "$apex" ] || { echo "Runtime APEX not found. Contents:"; sudo ls "$root/apex"; exit 1; }

if [ -d "$apex" ]; then
  runtime=$apex
else
  file=$apex
  if [[ $file == *.capex ]]; then
    unzip -p "$file" original_apex > "$work/apex/runtime.apex"
    file=$work/apex/runtime.apex
  fi
  if ! mountpoint -q "$rt"; then
    unzip -p "$file" apex_payload.img > "$work/apex/payload.img"
    sudo mount -o loop,ro "$work/apex/payload.img" "$rt"
  fi
  runtime=$rt
fi

printf 'SYSTEM=%q\nRUNTIME=%q\n' "$root" "$runtime" > "$work/env"
echo "Ready. Try: pidroid run /system/bin/toybox uname -a"
