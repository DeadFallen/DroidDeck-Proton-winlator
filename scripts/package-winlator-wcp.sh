#!/usr/bin/env bash
set -euo pipefail

# Package the ARM64EC runtime from a completed DroidDeck-Proton ARM64 build
# as a Winlator Contents Manager WCP. This does not rebuild or modify Wine.

if [[ $# -lt 2 || $# -gt 4 ]]; then
    echo "Usage: $0 <dist-files-dir> <output-dir> [version] [build-info.json]" >&2
    exit 2
fi

FILES_DIR=$(cd "$1" && pwd)
OUTPUT_DIR=$2
VERSION=${3:-$(tr -d '[:space:]' < "$(dirname "$0")/../banner-proton/VERSION")}
PACKAGE_VERSION="${VERSION}-arm64ec"
PACKAGE_NAME="proton-${VERSION}-arm64ec.wcp"
BUILD_INFO_PATH="${4:-}"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

fail() { echo "ERROR: $*" >&2; exit 1; }
need_file() { [[ -f "$1" ]] || fail "missing required file: $1"; }
need_dir() { [[ -d "$1" ]] || fail "missing required directory: $1"; }

# Winlator's ARM64EC launcher requires the native ARM64 Wine loader, Unix-side
# Wine modules, ARM64EC Windows DLLs and 32-bit Windows DLLs for WoW64.
need_file "$FILES_DIR/bin-arm64/wine"
need_file "$FILES_DIR/bin-arm64/wineserver"
need_file "$FILES_DIR/lib/wine/aarch64-unix/ntdll.so"
need_file "$FILES_DIR/lib/wine/aarch64-unix/winedmo.so"
need_file "$FILES_DIR/lib/wine/aarch64-windows/ntdll.dll"
need_file "$FILES_DIR/lib/wine/aarch64-windows/winedmo.dll"
need_file "$FILES_DIR/lib/wine/i386-windows/ntdll.dll"
need_dir  "$FILES_DIR/lib"
need_dir  "$FILES_DIR/share/default_pfx_arm64"

if [[ -n "$BUILD_INFO_PATH" ]]; then
    need_file "$BUILD_INFO_PATH"
    python3 - "$BUILD_INFO_PATH" "$VERSION" "$FILES_DIR" <<'PY'
import hashlib, json, os, sys
with open(sys.argv[1], encoding="utf-8") as f:
    info = json.load(f)
assert info["version"] == sys.argv[2]
assert info["proton_wine_repo"] == "https://github.com/The412Banner/proton-wine"
assert info["proton_wine_branch"] == "banner-proton/11.14"
assert info["proton_wine_commit"] == "23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8"
required = {
    "files/lib/wine/aarch64-unix/ntdll.so",
    "files/bin-arm64/wineserver",
    "files/lib/wine/aarch64-windows/shell32.dll",
    "files/lib/wine/i386-windows/shell32.dll",
    "files/lib/wine/x86_64-windows/shell32.dll",
}
hashes = info["sha256"]
assert required.issubset(hashes)
for rel, expected in hashes.items():
    if not rel.startswith("files/"):
        continue
    path = os.path.join(sys.argv[3], rel[len("files/"):])
    with open(path, "rb") as f:
        actual = hashlib.sha256(f.read()).hexdigest()
    assert actual == expected, f"build artifact hash mismatch: {rel}"
PY
fi

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR=$(cd "$OUTPUT_DIR" && pwd)
mkdir -p "$STAGE/package"
ROOT="$STAGE/package"

# Keep the complete Wine runtime and its companion libraries. Winlator uses
# its own separately installed DXVK/VKD3D and FEXCore components; the full
# upstream dist tree is retained here to avoid dropping Wine-side dependencies.
cp -a "$FILES_DIR/." "$ROOT/"
if [[ -n "$BUILD_INFO_PATH" ]]; then cp "$BUILD_INFO_PATH" "$ROOT/build-info.json"; fi

# Winlator launches <runtime>/bin/wine. DroidDeck's ARM64 build supplies
# bin-arm64 and a bin -> bin-arm64 symlink; recreate it if archive extraction
# or a future build layout omitted that convenience link.
if [[ ! -e "$ROOT/bin" ]]; then
    ln -s bin-arm64 "$ROOT/bin"
fi
need_file "$ROOT/bin/wine"
need_file "$ROOT/bin/wineserver"

# ContentsManager extracts prefixPack.txz into the container home directory.
# Put the default ARM64EC prefix under .wine/, not under its build-time name.
mkdir -p "$ROOT/.wine"
cp -a "$FILES_DIR/share/default_pfx_arm64/." "$ROOT/.wine/"
need_file "$ROOT/.wine/system.reg"
need_file "$ROOT/.wine/user.reg"

# default_pfx.py makes builtin-DLL symlinks back into the build tree's
# lib/wine directories. Those relative links cannot survive installation:
# Winlator extracts the prefix into a different directory and then copies
# the ARM64EC/i386 builtin DLLs from this component into system32/syswow64.
# Remove only those generated links so ContainerManager can populate them.
for win_dir in "$ROOT/.wine/drive_c/windows/system32" "$ROOT/.wine/drive_c/windows/syswow64"; do
    [[ -d "$win_dir" ]] || continue
    while IFS= read -r -d '' link; do
        target=$(readlink "$link")
        if [[ "$target" == *"lib/wine/"* ]]; then
            rm -f "$link"
        fi
    done < <(find "$win_dir" -type l -print0)
done

tar -cJf "$ROOT/prefixPack.txz" -C "$ROOT" .wine
rm -rf "$ROOT/.wine"

# The prefix is now carried by prefixPack.txz. Do not duplicate its unpacked
# source directory inside the WCP.
rm -rf "$ROOT/share/default_pfx_arm64" "$ROOT/share/default_pfx"

cat > "$ROOT/profile.json" <<EOF
{
  "type": "Proton",
  "versionName": "$PACKAGE_VERSION",
  "versionCode": 1,
  "description": "DroidDeck-Proton $VERSION ARM64EC runtime adapted for Winlator. Uses the Winlator FEXCore component selected by the container.",
  "files": [],
  "wine": {
    "binPath": "bin",
    "libPath": "lib",
    "prefixPack": "prefixPack.txz"
  }
}
EOF

python3 - "$ROOT/profile.json" "$PACKAGE_VERSION" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    p = json.load(f)
assert p["type"] == "Proton"
assert p["versionName"] == sys.argv[2]
assert isinstance(p["versionCode"], int)
assert p["wine"] == {"binPath": "bin", "libPath": "lib", "prefixPack": "prefixPack.txz"}
assert p["files"] == []
PY

# Use an XZ-compressed tar archive, the format consumed by Winlator's WCP
# importer. Preserve symlinks and executable modes.
tar -cJf "$OUTPUT_DIR/$PACKAGE_NAME" -C "$ROOT" .
xz -t "$OUTPUT_DIR/$PACKAGE_NAME"
tar -tJf "$OUTPUT_DIR/$PACKAGE_NAME" | grep -E '(^|/)profile\.json$' > /dev/null
tar -tJf "$OUTPUT_DIR/$PACKAGE_NAME" | grep -E '(^|/)prefixPack\.txz$' > /dev/null
tar -xJOf "$OUTPUT_DIR/$PACKAGE_NAME" ./prefixPack.txz > "$STAGE/prefixPack.txz"
tar -tJf "$STAGE/prefixPack.txz" | grep -E '(^|/)\.wine/system\.reg$' > /dev/null
tar -tJf "$STAGE/prefixPack.txz" | grep -E '(^|/)\.wine/user\.reg$' > /dev/null

# Check the host loader and key Wine module are 64-bit AArch64 ELF binaries.
if [[ "${SKIP_ELF_CHECK:-0}" != "1" ]]; then
    for elf in "$ROOT/bin/wine" "$ROOT/lib/wine/aarch64-unix/ntdll.so"; do
        readelf -h "$elf" | grep -q 'Machine:.*AArch64' || fail "not an AArch64 ELF binary: $elf"
    done
fi

sha256sum "$OUTPUT_DIR/$PACKAGE_NAME" > "$OUTPUT_DIR/$PACKAGE_NAME.sha256"
echo "Created $OUTPUT_DIR/$PACKAGE_NAME"
du -h "$OUTPUT_DIR/$PACKAGE_NAME"
