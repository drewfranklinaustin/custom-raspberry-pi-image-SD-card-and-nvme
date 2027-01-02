#!/usr/bin/env bash
# Runs a dex file from this folder on Android's ART. Usage: ./run-java.sh [file.dex Class [args...]]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dex=${1:-"$here/Hello.dex"}
class=${2:-Hello}
if [ $# -ge 2 ]; then shift 2; else shift $#; fi

if [[ "$dex" != /* ]]; then dex=$PWD/$dex; fi
dex_dir=$(cd "$(dirname "$dex")" && pwd)
dex_file=$dex_dir/$(basename "$dex")
[ -f "$dex_file" ] || { echo "DEX file not found: $dex_file" >&2; exit 1; }
dex_name=$(basename "$dex_file")

art=/apex/com.android.art
i18n=/apex/com.android.i18n
boot=$art/javalib/core-oj.jar:$art/javalib/core-libart.jar:$art/javalib/okhttp.jar
boot=$boot:$art/javalib/bouncycastle.jar:$art/javalib/apache-xml.jar:$i18n/javalib/core-icu4j.jar

exec env PIDROID_APP_DIR="$dex_dir" "$here/android-run.sh" /system/bin/env \
  ANDROID_ART_ROOT=$art ANDROID_I18N_ROOT=$i18n \
  ANDROID_TZDATA_ROOT=/apex/com.android.tzdata ANDROID_DATA=/data \
  BOOTCLASSPATH=$boot \
  LD_LIBRARY_PATH=$art/lib64:$i18n/lib64:/apex/com.android.os.statsd/lib64:/apex/com.android.runtime/lib64/bionic:/system/lib64 \
  $art/bin/dalvikvm64 -Xuse-stderr-logger -Xbootclasspath:$boot \
  -Xnoimage-dex2oat -Xusejit:false -Djava.library.path=/apps \
  -cp "/apps/$dex_name" "$class" "$@"
