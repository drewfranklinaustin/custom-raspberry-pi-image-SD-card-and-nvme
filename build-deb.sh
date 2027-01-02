#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")" && pwd)
version=${PIDROID_VERSION:-0.1.2}
arch=$(dpkg --print-architecture)
out_dir=${1:-"$root/dist"}

if [ "$arch" != arm64 ]; then
  echo "PiDroid packages must be built on 64-bit Raspberry Pi OS (arm64); found $arch." >&2
  exit 1
fi
if [[ ! "$version" =~ ^[0-9][A-Za-z0-9.+:~_-]*$ ]]; then
  echo "Invalid Debian package version: $version" >&2
  exit 1
fi
for tool in dpkg-deb gcc; do
  command -v "$tool" >/dev/null || { echo "Missing required build tool: $tool" >&2; exit 1; }
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pkg=$tmp/pidroid
libdir=$pkg/usr/lib/pidroid
mkdir -p "$pkg/DEBIAN" "$libdir" "$pkg/usr/bin" "$pkg/usr/share/doc/pidroid"

gcc -O2 -Wall -Wextra -o "$libdir/loader" "$root/loader.c"
gcc -O2 -Wall -Wextra -shared -fPIC -nostdlib \
  -Wl,--hash-style=sysv -Wl,-z,max-page-size=16384 \
  -o "$libdir/libanswer.so" "$root/answer.c"
install -m 755 "$root/pidroid" "$pkg/usr/bin/pidroid"
install -m 755 "$root/check-pi.sh" "$root/setup-rootfs.sh" \
  "$root/android-run.sh" "$root/run-java.sh" "$root/waydroid-fix.sh" "$libdir/"
install -m 644 "$root/ld.config.txt" "$root/Hello.dex" "$libdir/"
install -m 644 "$root/README.md" "$pkg/usr/share/doc/pidroid/README.md"

cat > "$pkg/DEBIAN/control" <<EOF
Package: pidroid
Version: $version
Section: utils
Priority: optional
Architecture: $arch
Depends: bash, bubblewrap, coreutils, sudo, unzip, util-linux
Maintainer: PiDroid contributors <pidroid@example.invalid>
Description: Raspberry Pi Android runtime and native loader tools
 PiDroid prepares an Android system image and runs DEX programs on ART.
 It also includes a small ARM64 native loader self-test.
EOF

mkdir -p "$out_dir"
output=$out_dir/pidroid_${version}_${arch}.deb
dpkg-deb --build --root-owner-group "$pkg" "$output"
echo "Built $output"
