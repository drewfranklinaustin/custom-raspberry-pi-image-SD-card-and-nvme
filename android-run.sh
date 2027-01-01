#!/usr/bin/env bash
# Runs one Android program in a sandbox, using Android's own linker.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/work/env"
[ $# -gt 0 ] || set -- /system/bin/sh
exec bwrap --unshare-all --die-with-parent \
  --ro-bind "$SYSTEM" /system \
  --ro-bind "$RUNTIME" /apex/com.android.runtime \
  --proc /proc --dev /dev --tmpfs /tmp \
  --clearenv \
  --setenv PATH /system/bin \
  --setenv ANDROID_ROOT /system \
  --setenv LD_LIBRARY_PATH /apex/com.android.runtime/lib64/bionic:/system/lib64 \
  "$@"
