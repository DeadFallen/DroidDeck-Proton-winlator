#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 3 || $# -gt 5 ]]; then
  echo "Usage: $0 <android-wine-tree> <default_pfx_arm64> <output.wcp> [android-build-info.txt] [prefix-build-info.txt]" >&2
  exit 2
fi

ANDROID_TREE="$(cd -- "$1" && pwd)"
PREFIX_SOURCE="$(cd -- "$2" && pwd)"
OUTPUT="$(mkdir -p "$(dirname -- "$3")" && cd "$(dirname -- "$3")" && pwd)/$(basename -- "$3")"
ANDROID_BUILD_INFO="${4:-}"
PREFIX_BUILD_INFO="${5:-}"

for path in \
  "$ANDROID_TREE/bin/wine" \
  "$ANDROID_TREE/bin/wineserver" \
  "$ANDROID_TREE/lib/libandroid-sysvshm.so" \
  "$ANDROID_TREE/lib/wine/aarch64-unix/winex11.so" \
  "$ANDROID_TREE/lib/wine/aarch64-unix/ntdll.so" \
  "$ANDROID_TREE/lib/wine/aarch64-unix/winedmo.so" \
  "$ANDROID_TREE/lib/wine/aarch64-windows/ntdll.dll" \
  "$ANDROID_TREE/lib/wine/aarch64-windows/winedmo.dll" \
  "$ANDROID_TREE/lib/wine/i386-windows/ntdll.dll" \
  "$ANDROID_TREE/share/wine/wine.inf" \
  "$PREFIX_SOURCE/system.reg" \
  "$PREFIX_SOURCE/user.reg"; do
  [[ -e "$path" ]] || { echo "Required Winlator runtime file missing: $path" >&2; exit 1; }
done

[[ -x "$ANDROID_TREE/bin/wine" ]] || { echo "Wine loader is not executable" >&2; exit 1; }
[[ -x "$ANDROID_TREE/bin/wineserver" ]] || { echo "wineserver is not executable" >&2; exit 1; }
[[ -L "$ANDROID_TREE/bin/wine" ]] || { echo "bin/wine must remain the relocatable relative symlink" >&2; exit 1; }
[[ "$(readlink "$ANDROID_TREE/bin/wine")" == "../lib/wine/aarch64-unix/wine" ]] || {
  echo "Unexpected bin/wine symlink target: $(readlink "$ANDROID_TREE/bin/wine")" >&2
  exit 1
}

if [[ "${WCP_SKIP_ELF_CHECK:-0}" != "1" ]]; then
  interp="$(readelf -l "$ANDROID_TREE/bin/wine" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p')"
  [[ "$interp" == "/system/bin/linker64" ]] || {
    echo "Expected Android Bionic interpreter /system/bin/linker64, got: $interp" >&2
    exit 1
  }
  readelf -h "$ANDROID_TREE/bin/wine" | grep -q "AArch64"
  readelf -d "$ANDROID_TREE/lib/wine/aarch64-unix/winex11.so" | grep -q "libandroid-sysvshm.so" || {
    echo "winex11.so is not linked to the bundled Android SysVSHM library" >&2
    exit 1
  }
  readelf -d "$ANDROID_TREE/lib/wine/aarch64-unix/winex11.so" | grep -Fq '$ORIGIN/../..' || {
    echo "winex11.so lacks the relative RUNPATH to the component lib directory" >&2
    readelf -d "$ANDROID_TREE/lib/wine/aarch64-unix/winex11.so" | grep -E "RPATH|RUNPATH" >&2 || true
    exit 1
  }
  for unix_arch in x86_64-unix i386-unix; do
    [[ ! -e "$ANDROID_TREE/lib/wine/$unix_arch" ]] || {
      echo "Desktop Linux/32-bit Unix runtime leaked into Android WCP: $unix_arch" >&2
      exit 1
    }
  done
  while IFS= read -r -d '' elf; do
    if file -b "$elf" | grep -q "ELF"; then
      if readelf -d "$elf" 2>/dev/null | grep -Eq 'libc\.so\.6|libpthread\.so\.0|ld-linux-aarch64|/data/data/com\.termux'; then
        echo "Non-Bionic or Termux absolute dependency found in $elf" >&2
        exit 1
      fi
    fi
  done < <(find "$ANDROID_TREE/bin" "$ANDROID_TREE/lib" -type f -print0)
  if readelf -d "$ANDROID_TREE/bin/wine" | grep -Eq 'libc\.so\.6|libpthread\.so\.0|ld-linux-aarch64|/data/data/com\.termux'; then
    echo "Linux/glibc or Termux absolute dependency path found in Wine loader" >&2
    exit 1
  fi
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/.wine"

cp -a "$PREFIX_SOURCE/." "$WORK/.wine/"

# Remove only prefix links back to build-tree Wine DLLs. Winlator installs
# the matching ARM64EC/WoW64 builtins from the component into system32/syswow64.
while IFS= read -r -d '' link; do
  target="$(readlink "$link" || true)"
  case "$target" in
    *lib/wine*|*/compiled-files-aarch64/*|/home/runner/*|/data/data/com.termux/*)
      rm -f -- "$link"
      ;;
  esac
done < <(find "$WORK/.wine" -type l -print0)

if find "$WORK/.wine" -type l -printf '%l\n' | grep -Eq 'lib/wine|compiled-files-aarch64|/home/runner/|/data/data/com\.termux/'; then
  echo "Build-tree symlinks remain in the Wine prefix" >&2
  exit 1
fi

# Build an on-disk TAR first, then compress it in a separate process.
# This avoids tar's internal compressor pipe, which caused "tar: stdout:
# write error" on the large runtime payload in the hosted runner.
echo "Creating uncompressed prefix archive..."
tar --format=gnu -cf "$WORK/prefixPack.tar" -C "$WORK" .wine
echo "Compressing prefix archive with one bounded XZ worker..."
xz --threads=1 -6 -c "$WORK/prefixPack.tar" > "$WORK/prefixPack.txz"
xz -t "$WORK/prefixPack.txz"
rm -f "$WORK/prefixPack.tar"
# Do not pipe tar into grep under pipefail: grep exits early and tar gets SIGPIPE.
tar -tJf "$WORK/prefixPack.txz" > "$WORK/prefixPack.list"
grep -Fxq './.wine/system.reg' "$WORK/prefixPack.list" || grep -Fxq '.wine/system.reg' "$WORK/prefixPack.list"
grep -Fxq './.wine/user.reg' "$WORK/prefixPack.list" || grep -Fxq '.wine/user.reg' "$WORK/prefixPack.list"

python3 - "$WORK/profile.json" "$ANDROID_BUILD_INFO" "$PREFIX_BUILD_INFO" <<'PY'
import json, pathlib, sys
profile_path = pathlib.Path(sys.argv[1])
android_info_path = pathlib.Path(sys.argv[2]) if sys.argv[2] else None
prefix_info_path = pathlib.Path(sys.argv[3]) if sys.argv[3] else None
profile = {
    "type": "Proton",
    "versionName": "11-19.2-arm64ec",
    "versionCode": 111902,
    "description": "DroidDeck-Proton 11-19.2 Android ARM64EC runtime for Winlator (Bionic).",
    "files": [],
    "wine": {"binPath": "bin", "libPath": "lib", "prefixPack": "prefixPack.txz"}
}
profile_path.write_text(json.dumps(profile, indent=2) + "\n", encoding="utf-8")
info = {
    "product": "DroidDeck-Proton",
    "version": "11-19.2",
    "architecture": "ARM64EC",
    "host_abi": "aarch64-linux-android35 (Bionic)",
    "package_format": "Winlator WCP (XZ-compressed TAR)",
    "runtime_payload": "Android ARM64 Wine only; no desktop Linux Unix runtime",
    "install_prefix": "/data/data/com.winlator.cmod/files/contents/Proton/11-19.2-arm64ec-111902",
    "runtime_library_path": "/data/data/com.winlator.cmod/files/imagefs/usr/lib",
    "prefix_source": "Android Bionic ARM64EC Wine 11 prefix pack (validated at packaging time)"
}
if android_info_path and android_info_path.is_file():
    info["android_build_info"] = android_info_path.read_text(encoding="utf-8")
if prefix_info_path and prefix_info_path.is_file():
    info["prefix_build_info"] = prefix_info_path.read_text(encoding="utf-8")
(pathlib.Path(profile_path.parent) / "build-info.json").write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
PY

echo "Creating uncompressed Winlator payload archive..."
tar --format=gnu -cf "$WORK/wcp-payload.tar" \
  -C "$WORK" profile.json prefixPack.txz build-info.json \
  -C "$ANDROID_TREE" bin lib share
echo "Compressing Winlator WCP with one bounded XZ worker..."
xz --threads=1 -6 -c "$WORK/wcp-payload.tar" > "$OUTPUT"
xz -t "$OUTPUT"
rm -f "$WORK/wcp-payload.tar"
echo "WCP compressed size:"
du -h "$OUTPUT"
df -h "$(dirname "$OUTPUT")"

# Verify the complete archive index without unpacking the 700+ MB runtime
# a second time. Full extraction here used to exhaust the GitHub runner disk.
MANIFEST="$WORK/wcp.list"
tar -tJf "$OUTPUT" > "$MANIFEST"
for required in \
  profile.json \
  prefixPack.txz \
  build-info.json \
  bin/wine \
  bin/wineserver \
  lib/libandroid-sysvshm.so \
  lib/wine/aarch64-unix/ntdll.so \
  lib/wine/aarch64-unix/winex11.so \
  lib/wine/aarch64-unix/winedmo.so \
  lib/wine/aarch64-windows/ntdll.dll \
  lib/wine/aarch64-windows/winedmo.dll \
  lib/wine/i386-windows/ntdll.dll \
  share/wine/wine.inf; do
  grep -Fxq "$required" "$MANIFEST" || {
    echo "Required file missing from final WCP: $required" >&2
    exit 1
  }
done

VERIFY="$WORK/verify"
mkdir -p "$VERIFY"
# Extract only small metadata, the prefix archive, and the loader symlink.
tar -xJf "$OUTPUT" -C "$VERIFY" profile.json prefixPack.txz build-info.json bin/wine
python3 - "$VERIFY/profile.json" <<'PY'
import json, sys
p=json.load(open(sys.argv[1], encoding="utf-8"))
assert p["type"] == "Proton"
assert p["versionName"] == "11-19.2-arm64ec"
assert p["wine"]["binPath"] == "bin"
assert p["wine"]["libPath"] == "lib"
assert p["wine"]["prefixPack"] == "prefixPack.txz"
assert p["files"] == []
print("Winlator profile verified:", p["type"], p["versionName"])
PY

test -L "$VERIFY/bin/wine"
test "$(readlink "$VERIFY/bin/wine")" = "../lib/wine/aarch64-unix/wine"
test -f "$VERIFY/prefixPack.txz"
xz -t "$VERIFY/prefixPack.txz"
tar -tJf "$VERIFY/prefixPack.txz" > "$WORK/verified-prefix.list"
grep -Fxq './.wine/system.reg' "$WORK/verified-prefix.list" || grep -Fxq '.wine/system.reg' "$WORK/verified-prefix.list"
grep -Fxq './.wine/user.reg' "$WORK/verified-prefix.list" || grep -Fxq '.wine/user.reg' "$WORK/verified-prefix.list"
sha256sum "$OUTPUT" | tee "$OUTPUT.sha256"
du -h "$OUTPUT"
echo "Created Winlator Android ARM64EC WCP: $OUTPUT"
