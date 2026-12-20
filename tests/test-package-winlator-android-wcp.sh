#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

ANDROID="$TMP/android"
PREFIX="$TMP/default_pfx_arm64"
mkdir -p \
  "$ANDROID/bin" \
  "$ANDROID/lib/wine/aarch64-unix" \
  "$ANDROID/lib/wine/arm64ec-windows" \
  "$ANDROID/lib/wine/aarch64-windows" \
  "$ANDROID/lib/wine/i386-windows" \
  "$ANDROID/share/wine" \
  "$PREFIX/drive_c/windows/system32" \
  "$PREFIX/drive_c/windows/syswow64"

printf '#!/system/bin/sh\nexit 0\n' > "$ANDROID/lib/wine/aarch64-unix/wine"
printf '#!/system/bin/sh\nexit 0\n' > "$ANDROID/bin/wineserver"
chmod 0755 "$ANDROID/lib/wine/aarch64-unix/wine" "$ANDROID/bin/wineserver"
ln -s ../lib/wine/aarch64-unix/wine "$ANDROID/bin/wine"

touch "$ANDROID/lib/wine/aarch64-unix/ntdll.so"
touch "$ANDROID/lib/wine/aarch64-unix/winedmo.so"
touch "$ANDROID/lib/libandroid-sysvshm.so"
touch "$ANDROID/lib/wine/aarch64-unix/winex11.so"
touch "$ANDROID/lib/wine/arm64ec-windows/ntdll.dll"
touch "$ANDROID/lib/wine/aarch64-windows/ntdll.dll"
touch "$ANDROID/lib/wine/aarch64-windows/winedmo.dll"
touch "$ANDROID/lib/wine/i386-windows/ntdll.dll"
touch "$ANDROID/share/wine/wine.inf"

touch "$PREFIX/system.reg" "$PREFIX/user.reg"
ln -s ../../../../lib/wine/aarch64-windows/ntdll.dll "$PREFIX/drive_c/windows/system32/ntdll.dll"
ln -s ../../../../lib/wine/i386-windows/ntdll.dll "$PREFIX/drive_c/windows/syswow64/ntdll.dll"

printf "android-source=11-19.2\\n" > "$TMP/android-build-info.txt"
printf "prefix-source=11-19.2\\n" > "$TMP/prefix-build-info.txt"
WCP_SKIP_ELF_CHECK=1 bash "$ROOT/scripts/package-winlator-android-wcp.sh" \
  "$ANDROID" "$PREFIX" "$TMP/proton-11-19.2-arm64ec.wcp" \
  "$TMP/android-build-info.txt" "$TMP/prefix-build-info.txt"

mkdir -p "$TMP/extracted"
tar -xJf "$TMP/proton-11-19.2-arm64ec.wcp" -C "$TMP/extracted"
test -f "$TMP/extracted/profile.json"
test -f "$TMP/extracted/prefixPack.txz"
test -L "$TMP/extracted/bin/wine"

mkdir -p "$TMP/prefix-check"
tar -xJf "$TMP/extracted/prefixPack.txz" -C "$TMP/prefix-check"
test -f "$TMP/prefix-check/.wine/system.reg"
test -f "$TMP/prefix-check/.wine/user.reg"
test ! -L "$TMP/prefix-check/.wine/drive_c/windows/system32/ntdll.dll"
test ! -L "$TMP/prefix-check/.wine/drive_c/windows/syswow64/ntdll.dll"

python3 - "$TMP/extracted/profile.json" <<'PY'
import json, sys
p=json.load(open(sys.argv[1], encoding="utf-8"))
assert p["type"] == "Proton"
assert p["versionName"] == "11-19.2-arm64ec"
assert p["versionCode"] == 111902
assert p["wine"]["binPath"] == "bin"
assert p["wine"]["libPath"] == "lib"
assert p["wine"]["prefixPack"] == "prefixPack.txz"
info=json.load(open(sys.argv[1].replace("profile.json", "build-info.json"), encoding="utf-8"))
assert info["install_prefix"] == "/data/data/com.winlator.cmod/files/contents/Proton/11-19.2-arm64ec-111902"
assert info["runtime_library_path"] == "/data/data/com.winlator.cmod/files/imagefs/usr/lib"
assert "android_build_info" in info and "android-source=11-19.2" in info["android_build_info"]
assert "prefix_build_info" in info and "prefix-source=11-19.2" in info["prefix_build_info"]
print("Android Winlator WCP synthetic self-test passed")
PY
