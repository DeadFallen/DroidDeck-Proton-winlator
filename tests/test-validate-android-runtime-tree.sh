#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VALIDATOR="$ROOT/scripts/validate-android-runtime-tree.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

OUT="$TMP/runtime"
MOCK_BIN="$TMP/mock-bin"
mkdir -p "$MOCK_BIN" \
    "$OUT/bin" \
    "$OUT/lib/wine/aarch64-unix" \
    "$OUT/lib/wine/aarch64-windows" \
    "$OUT/lib/wine/i386-windows" \
    "$OUT/share/wine"

touch "$OUT/lib/wine/aarch64-unix/wine"
touch "$OUT/lib/wine/aarch64-unix/ntdll.so"
touch "$OUT/lib/wine/aarch64-unix/winex11.so"
touch "$OUT/lib/wine/aarch64-windows/ntdll.dll"
touch "$OUT/lib/wine/i386-windows/ntdll.dll"
touch "$OUT/lib/libandroid-sysvshm.so"
touch "$OUT/share/wine/wine.inf"
touch "$OUT/bin/wineserver"
chmod +x "$OUT/lib/wine/aarch64-unix/wine" "$OUT/bin/wineserver"
ln -s ../lib/wine/aarch64-unix/wine "$OUT/bin/wine"

cat > "$MOCK_BIN/readelf" <<'MOCK_READELF'
#!/usr/bin/env bash
set -euo pipefail
mode="$1"
target="$2"
case "$mode" in
    -l)
        printf '  [Requesting program interpreter: %s]\n' "${MOCK_INTERP:-/system/bin/linker64}"
        ;;
    -h)
        echo "  Machine: AArch64"
        ;;
    -n)
        echo "    Build ID: 0123456789abcdef0123456789abcdef01234567"
        ;;
    -d)
        case "$target" in
            *winex11.so)
                echo " 0x00000001 (NEEDED) Shared library: [libandroid-sysvshm.so]"
                echo " 0x0000001d (RUNPATH) Library runpath: [\$ORIGIN/../..]"
                ;;
            *wineserver|*/aarch64-unix/wine|*/bin/wine)
                echo " 0x0000001d (RUNPATH) Library runpath: [/data/data/com.winlator.cmod/files/imagefs/usr/lib]"
                ;;
            *)
                echo "There is no dynamic section in this file."
                ;;
        esac
        if [[ -n "${MOCK_BAD_DEP:-}" ]]; then
            echo " 0x00000001 (NEEDED) Shared library: [${MOCK_BAD_DEP}]"
        fi
        ;;
    *)
        echo "unexpected readelf invocation: $*" >&2
        exit 2
        ;;
esac
MOCK_READELF
chmod +x "$MOCK_BIN/readelf"

cat > "$MOCK_BIN/file" <<'MOCK_FILE'
#!/usr/bin/env bash
case "$*" in
    *.dll) echo "PE32+ executable" ;;
    *) echo "ELF 64-bit LSB shared object" ;;
esac
MOCK_FILE
chmod +x "$MOCK_BIN/file"

PATH="$MOCK_BIN:$PATH" bash "$VALIDATOR" "$OUT"

if PATH="$MOCK_BIN:$PATH" MOCK_INTERP="/system/bin/linker" bash "$VALIDATOR" "$OUT" >"$TMP/bad-interpreter.log" 2>&1; then
    echo "validator accepted an incorrect Android interpreter" >&2
    exit 1
fi
grep -Fq "expected /system/bin/linker64" "$TMP/bad-interpreter.log"

if PATH="$MOCK_BIN:$PATH" MOCK_BAD_DEP="libc.so.6" bash "$VALIDATOR" "$OUT" >"$TMP/bad-dependency.log" 2>&1; then
    echo "validator accepted a glibc dependency" >&2
    exit 1
fi
grep -Fq "libc.so.6" "$TMP/bad-dependency.log"

mkdir -p "$OUT/lib/wine/x86_64-unix"
if PATH="$MOCK_BIN:$PATH" bash "$VALIDATOR" "$OUT" >"$TMP/desktop-runtime.log" 2>&1; then
    echo "validator accepted a desktop Linux Unix runtime directory" >&2
    exit 1
fi
grep -Fq "desktop Linux Unix runtime" "$TMP/desktop-runtime.log"

echo "Android runtime validator regression tests passed."
