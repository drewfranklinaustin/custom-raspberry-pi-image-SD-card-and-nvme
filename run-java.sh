#!/usr/bin/env bash
# Runs a dex file from this folder on Android's ART.  Usage: ./run-java.sh [file.dex Class]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dex=${1:-Hello.dex}
class=${2:-Hello}
art=/apex/com.android.art
i18n=/apex/com.android.i18n
boot=$art/javalib/core-oj.jar:$art/javalib/core-libart.jar:$art/javalib/okhttp.jar
boot=$boot:$art/javalib/bouncycastle.jar:$art/javalib/apache-xml.jar:$i18n/javalib/core-icu4j.jar
exec "$here/android-run.sh" /system/bin/env \
  ANDROID_ART_ROOT=$art ANDROID_I18N_ROOT=$i18n \
  ANDROID_TZDATA_ROOT=/apex/com.android.tzdata ANDROID_DATA=/data \
  BOOTCLASSPATH=$boot \
  LD_LIBRARY_PATH=$art/lib64:$i18n/lib64:/apex/com.android.os.statsd/lib64:/apex/com.android.runtime/lib64/bionic:/system/lib64 \
  $art/bin/dalvikvm64 -Xuse-stderr-logger -Xbootclasspath:$boot \
  -Xnoimage-dex2oat -Xusejit:false -cp "/work/$dex" "$class"
