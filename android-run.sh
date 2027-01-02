#!/usr/bin/env bash
# Runs one Android program in a sandbox, using Android's own linker.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
if [ -n "${PIDROID_STATE_DIR:-}" ]; then
  work=$PIDROID_STATE_DIR
elif [ -d "$here/work" ]; then
  work=$here/work
else
  work=${XDG_STATE_HOME:-"$HOME/.local/state"}/pidroid
fi
if [ ! -f "$work/env" ]; then
  echo "Android runtime is not set up. Run 'pidroid setup /path/to/system.img' first." >&2
  exit 1
fi
source "$work/env"
[ $# -gt 0 ] || set -- /system/bin/sh
app_dir=${PIDROID_APP_DIR:-$here}
# Give the sandbox every unpacked APEX in the image; the runtime is bound separately.
apexes=()
for dir in "$SYSTEM"/apex/*/; do
  name=$(basename "$dir")
  [ "$name" = com.android.runtime ] || apexes+=(--ro-bind "${dir%/}" "/apex/$name")
done
exec bwrap --unshare-all --die-with-parent \
  --ro-bind "$SYSTEM" /system \
  --ro-bind "$here/ld.config.txt" /linkerconfig/ld.config.txt \
  --ro-bind "$RUNTIME" /apex/com.android.runtime \
  ${apexes[@]+"${apexes[@]}"} \
  --ro-bind "$app_dir" /apps \
  --ro-bind "$here" /work --dir /data/dalvik-cache/arm64 \
  --proc /proc --dev /dev --tmpfs /tmp \
  --clearenv \
  --setenv PATH /system/bin \
  --setenv ANDROID_ROOT /system \
  --setenv LD_LIBRARY_PATH /apex/com.android.runtime/lib64/bionic:/system/lib64 \
  "$@"
