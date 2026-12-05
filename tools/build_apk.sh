#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK="${NDK_DIR:-$SDK/ndk/28.2.13676358}"
BT="$SDK/build-tools/35.0.0"
JAR="$SDK/platforms/android-33/android.jar"

RELEASE="${RELEASE:-1}"
if [ "$RELEASE" = 1 ]; then
  BUILD_TYPE=Release
  BUILD="$ROOT/build/android-release"
  DEBUG_FLAG=""
else
  BUILD_TYPE=RelWithDebInfo
  BUILD="$ROOT/build/android"
  DEBUG_FLAG="--debug-mode"
fi

STAGE="$ROOT/build/apk"
APK="${APK_OUT:-$ROOT/build/re6port.apk}"
PACKAGE="${PACKAGE:-}"
LUA_LAB="${LUA_LAB:-0}"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2> /dev/null || echo 4)}"

for need in "$NDK/build/cmake/android.toolchain.cmake" "$BT/aapt2" "$JAR"; do
  [ -e "$need" ] || { echo "missing: $need (see README: Building)" >&2; exit 1; }
done
[ -d "$ROOT/third_party/sirit" ] || { echo "run tools/setup.sh first" >&2; exit 1; }

G99_FLAGS="-O3 -march=armv8.2-a+fp16+dotprod+lse+rcpc+crc+crypto -mtune=cortex-a76 -ffp-contract=fast -DNDEBUG"

mkdir -p "$BUILD"
cmake -S "$ROOT/runtime" -B "$BUILD" -DCMAKE_BUILD_TYPE="$BUILD_TYPE" \
  -DCMAKE_C_FLAGS_RELEASE="$G99_FLAGS" \
  -DCMAKE_CXX_FLAGS_RELEASE="$G99_FLAGS" \
  -DMHRISE_LUA_DEBUG="$LUA_LAB" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" -DANDROID_NDK="$NDK" \
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-30 -DANDROID_STL=c++_static > /dev/null

if ! cmake --build "$BUILD" -j"$JOBS" > "$BUILD/build.log" 2>&1; then
  grep -E "error" "$BUILD/build.log" >&2 || tail -40 "$BUILD/build.log" >&2
  echo "build failed (full log: $BUILD/build.log)" >&2
  exit 1
fi

rm -rf "$STAGE"
mkdir -p "$STAGE/lib/arm64-v8a" "$STAGE/classes"

python3 "$ROOT/tools/mod_archive_dependency.py" "$STAGE"
JAVA_SRC=(); while IFS= read -r -d '' f; do JAVA_SRC+=("$f"); done < <(find "$ROOT/android/java" -name '*.java' -print0)
javac -Xlint:-options --release 11 -encoding UTF-8 -classpath "$JAR:$STAGE/mod-archive.jar" -d "$STAGE/classes" "${JAVA_SRC[@]}"
CLASSES=(); while IFS= read -r -d '' f; do CLASSES+=("$f"); done < <(find "$STAGE/classes" -name '*.class' -print0)
"$BT/d8" --release --min-api 30 --lib "$JAR" --output "$STAGE" "$STAGE/mod-archive.jar" "${CLASSES[@]}"

cp "$BUILD/libnier.so" "$BUILD/libnnsdk.so" "$STAGE/lib/arm64-v8a/"
find "$BUILD/adrenotools" -name 'lib*hook*.so' -exec cp {} "$STAGE/lib/arm64-v8a/" \;

NOTICE_ARGS=()
if [ "$LUA_LAB" = 1 ]; then NOTICE_ARGS+=("$BUILD/_deps"); fi
python3 "$ROOT/tools/apk_notices.py" "$STAGE/assets/licenses" ${NOTICE_ARGS[@]+"${NOTICE_ARGS[@]}"}

if [ "$LUA_LAB" = 1 ]; then echo 1 > "$STAGE/assets/lua_build"; fi
cp "$ROOT/android/assets/citrus_curves.bin" "$STAGE/assets/"

"$BT/aapt2" compile --dir "$ROOT/android/res" -o "$STAGE/res.zip"
MANIFEST="$ROOT/android/AndroidManifest.xml"
RENAME=()
if [ -n "$PACKAGE" ]; then
  MANIFEST="$STAGE/AndroidManifest.xml"
  sed "s|android:label=\"RE6 port\"|android:label=\"${LABEL:-RE6 port ($PACKAGE)}\"|" \
    "$ROOT/android/AndroidManifest.xml" > "$MANIFEST"
  RENAME=(--rename-manifest-package "$PACKAGE")
fi

if [ "${DEV_SHOW_WHEN_LOCKED:-0}" = 1 ]; then
  if [ "$MANIFEST" = "$ROOT/android/AndroidManifest.xml" ]; then
    cp "$MANIFEST" "$STAGE/AndroidManifest.xml"; MANIFEST="$STAGE/AndroidManifest.xml"
  fi
  sed -i.bak -e 's|android:name=".SetupActivity"|android:name=".SetupActivity" android:showWhenLocked="true" android:turnScreenOn="true"|' \
    -e 's|android:name=".GameActivity"|android:name=".GameActivity" android:showWhenLocked="true" android:turnScreenOn="true"|' "$MANIFEST"
  rm -f "$MANIFEST.bak"
fi

"$BT/aapt2" link --manifest "$MANIFEST" -I "$JAR" -R "$STAGE/res.zip" --auto-add-overlay \
  ${RENAME[@]+"${RENAME[@]}"} $DEBUG_FLAG -o "$STAGE/base.apk"
(cd "$STAGE" && zip -q -r base.apk lib classes.dex assets)
"$BT/zipalign" -f -p 4 "$STAGE/base.apk" "$STAGE/aligned.apk"

if [ -n "${KEYSTORE:-}" ]; then
  "$BT/apksigner" sign --ks "$KEYSTORE" --ks-pass env:KS_PASS ${KEY_ALIAS:+--ks-key-alias "$KEY_ALIAS"} \
    --out "$APK" "$STAGE/aligned.apk"
else
  DEBUG_KS="$HOME/.android/debug.keystore"
  if [ ! -f "$DEBUG_KS" ]; then
    mkdir -p "$(dirname "$DEBUG_KS")"
    keytool -genkeypair -keystore "$DEBUG_KS" -storepass android -keypass android -alias androiddebugkey \
      -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US" > /dev/null
  fi
  "$BT/apksigner" sign --ks "$DEBUG_KS" --ks-pass pass:android --key-pass pass:android --out "$APK" "$STAGE/aligned.apk"
fi

echo "$APK"
