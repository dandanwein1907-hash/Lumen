#!/bin/bash
# Builds Lumen.apk with the Ubuntu Android tools (apt: android-sdk-platform-23 aapt apksigner zipalign dalvik-exchange)
set -eo pipefail
cd "$(dirname "$0")"
JAR=/usr/lib/android-sdk/platforms/android-23/android.jar
KS=${LUMEN_KEYSTORE:-$HOME/lumen-release.jks}
rm -rf build && mkdir -p build/gen build/classes
aapt package -f -M AndroidManifest.xml -S res -I $JAR -J build/gen -F build/unsigned.apk
javac -nowarn --release 8 -classpath $JAR -d build/classes $(find src build/gen -name '*.java') 2>&1 | grep -v "^warning\|bootstrap\|^Note" || true
dalvik-exchange --dex --output=build/classes.dex build/classes
(cd build && aapt add unsigned.apk classes.dex >/dev/null)
zipalign -f 4 build/unsigned.apk build/aligned.apk
apksigner sign --ks "$KS" --ks-pass env:LUMEN_KS_PASS --out build/Lumen.apk build/aligned.apk
apksigner verify build/Lumen.apk && echo "built build/Lumen.apk"
