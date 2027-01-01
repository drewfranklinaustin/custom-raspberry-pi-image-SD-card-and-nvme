#!/bin/sh
# Read-only report on what this Pi offers a compatibility layer.
echo "Arch:        $(uname -m) (want aarch64)"
echo "Kernel:      $(uname -r)"
echo "Page size:   $(getconf PAGESIZE) bytes"
cfg=$( (zcat /proc/config.gz || cat "/boot/config-$(uname -r)") 2>/dev/null )
if [ -z "$cfg" ]; then
  echo "Kernel config not found (try: sudo modprobe configs, then rerun)"
else
  for o in ANDROID_BINDER_IPC ANDROID_BINDERFS PSI SECCOMP_FILTER USER_NS; do
    v=$(printf '%s\n' "$cfg" | grep -E "^CONFIG_$o(_RUST)?=" | head -n1)
    echo "${v:-CONFIG_$o not set}"
  done
fi
echo "Session:     ${XDG_SESSION_TYPE:-unknown} (want wayland; run from the desktop)"
