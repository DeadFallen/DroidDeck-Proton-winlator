#!/usr/bin/env bash
set -euo pipefail

OUT="${1:-$HOME/compiled-files-aarch64}"

fail() {
    echo "Android runtime validation failed: $*" >&2
    exit 1
}

need_file() {
    [[ -f "$1" ]] || fail "missing file: $1"
}

need_exec() {
    [[ -x "$1" ]] || fail "missing or non-executable file: $1"
}

need_exec "$OUT/bin/wine"
need_exec "$OUT/bin/wineserver"
need_file "$OUT/lib/wine/aarch64-unix/wine"
need_file "$OUT/lib/wine/aarch64-unix/ntdll.so"
need_file "$OUT/lib/libandroid-sysvshm.so"
need_file "$OUT/lib/wine/aarch64-unix/winex11.so"
need_file "$OUT/lib/wine/aarch64-windows/ntdll.dll"
need_file "$OUT/lib/wine/i386-windows/ntdll.dll"
need_file "$OUT/share/wine/wine.inf"

[[ -L "$OUT/bin/wine" ]] || fail "$OUT/bin/wine must be a symlink"
wine_link="$(readlink "$OUT/bin/wine")"
[[ "$wine_link" == "../lib/wine/aarch64-unix/wine" ]] ||
    fail "unexpected wine loader symlink target: $wine_link"

interp="$(
    readelf -l "$OUT/bin/wine" |
        awk -F'[][]' '/Requesting program interpreter/ {
            sub(/^Requesting program interpreter: /, "", $2)
            print $2
            exit
        }'
)"
[[ "$interp" == "/system/bin/linker64" ]] ||
    fail "Android loader interpreter is '$interp', expected /system/bin/linker64"

readelf -h "$OUT/lib/wine/aarch64-unix/wine" | grep -Fq "AArch64" ||
    fail "Wine Unix loader is not AArch64"

readelf -n "$OUT/lib/wine/aarch64-unix/ntdll.so" | grep -Eq "Build ID: [0-9a-f]+" ||
    fail "ntdll.so is missing a stable ELF build ID required for crash-symbol correlation"

winex11_dynamic="$(readelf -d "$OUT/lib/wine/aarch64-unix/winex11.so")"
grep -Fq "libandroid-sysvshm.so" <<<"$winex11_dynamic" ||
    fail "winex11.so does not depend on libandroid-sysvshm.so"
grep -Fq '$ORIGIN/../..' <<<"$winex11_dynamic" ||
    fail "winex11.so is missing the component-relative RUNPATH"

RUNTIME_LIBDIR="/data/data/com.winlator.cmod/files/imagefs/usr/lib"
for elf in "$OUT/lib/wine/aarch64-unix/wine" "$OUT/bin/wineserver"; do
    dynamic="$(readelf -d "$elf")"
    grep -Fq "$RUNTIME_LIBDIR" <<<"$dynamic" ||
        fail "missing Winlator imagefs RUNPATH in $elf"
done

for forbidden_dir in "$OUT/lib/wine/x86_64-unix" "$OUT/lib/wine/i386-unix"; do
    [[ ! -d "$forbidden_dir" ]] ||
        fail "desktop Linux Unix runtime leaked into Android output: $forbidden_dir"
done

check_bionic_dependencies() {
    local elf="$1"
    local description dynamic forbidden

    description="$(file -b "$elf" 2>/dev/null || true)"
    [[ "$description" == *ELF* ]] || return 0

    dynamic="$(readelf -d "$elf" 2>/dev/null || true)"
    for forbidden in "libc.so.6" "libpthread.so.0" "ld-linux-aarch64" "/data/data/com.termux"; do
        if grep -Fq "$forbidden" <<<"$dynamic"; then
            fail "non-Bionic/Termux dependency '$forbidden' found in $elf"
        fi
    done
}

while IFS= read -r -d '' elf; do
    check_bionic_dependencies "$elf"
done < <(find "$OUT/bin" "$OUT/lib" -type f -print0)

# The loader is a symlink and is not included by find -type f.
check_bionic_dependencies "$OUT/bin/wine"

echo "Android ARM64EC runtime validation passed."
du -sh "$OUT"
