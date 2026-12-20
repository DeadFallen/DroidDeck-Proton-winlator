#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

command -v cc >/dev/null 2>&1 || { echo "cc is required for this test" >&2; exit 1; }
command -v objcopy >/dev/null 2>&1 || { echo "objcopy is required for this test" >&2; exit 1; }
command -v addr2line >/dev/null 2>&1 || { echo "addr2line is required for this test" >&2; exit 1; }

mkdir -p "$TMP/runtime/lib/wine/aarch64-unix" "$TMP/runtime/bin"
cat > "$TMP/sample.c" <<'C'
__attribute__((noinline)) int android_debug_probe(int value)
{
    volatile int result = value + 7;
    return result;
}
int main(void)
{
    return android_debug_probe(5);
}
C

cc -g1 -O0 -fno-inline -o "$TMP/runtime/lib/wine/aarch64-unix/ntdll.so" "$TMP/sample.c"
cp "$TMP/runtime/lib/wine/aarch64-unix/ntdll.so" "$TMP/runtime/lib/wine/aarch64-unix/wine"
cp "$TMP/runtime/lib/wine/aarch64-unix/ntdll.so" "$TMP/runtime/bin/wineserver"

bash "$ROOT/scripts/preserve-android-debug-symbols.sh" "$TMP/runtime" "$(command -v objcopy)"

DEBUG_FILE="$TMP/runtime/debug-symbols/lib/wine/aarch64-unix/ntdll.so.debug"
[[ -s "$DEBUG_FILE" ]]
readelf -S "$DEBUG_FILE" | grep -q '\.debug_info'
addr="$(nm -n "$TMP/runtime/lib/wine/aarch64-unix/ntdll.so" | awk '$3 == "android_debug_probe" { print $1; exit }')"
[[ -n "$addr" ]]
resolved="$(addr2line -f -e "$DEBUG_FILE" "$addr")"
grep -q '^android_debug_probe$' <<<"$resolved"
grep -q 'sample.c:' <<<"$resolved"

echo "Android debug-symbol preservation test passed."
