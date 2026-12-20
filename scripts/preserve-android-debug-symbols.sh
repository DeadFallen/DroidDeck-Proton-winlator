#!/usr/bin/env bash
set -euo pipefail

OUT="${1:?Usage: preserve-android-debug-symbols.sh <runtime-tree> [llvm-objcopy] [debug-dir]}"
OBJCOPY="${2:-objcopy}"
DEBUG_DIR="${3:-$OUT/debug-symbols}"

if [[ ! -d "$OUT/lib/wine/aarch64-unix" ]]; then
  echo "Android Unix runtime directory is missing: $OUT/lib/wine/aarch64-unix" >&2
  exit 1
fi
command -v "$OBJCOPY" >/dev/null 2>&1 || {
  echo "objcopy tool not found: $OBJCOPY" >&2
  exit 1
}

files=(
  "lib/wine/aarch64-unix/ntdll.so"
  "lib/wine/aarch64-unix/wine"
  "lib/wine/aarch64-unix/wine-preloader"
  "bin/wineserver"
)

mkdir -p "$DEBUG_DIR"
count=0
for rel in "${files[@]}"; do
  src="$OUT/$rel"
  [[ -f "$src" ]] || continue
  description="$(file -b "$src" 2>/dev/null || true)"
  [[ "$description" == *ELF* ]] || {
    echo "Expected an ELF runtime file: $src" >&2
    exit 1
  }
  dst="$DEBUG_DIR/$rel.debug"
  mkdir -p "$(dirname "$dst")"
  "$OBJCOPY" --only-keep-debug "$src" "$dst"
  [[ -s "$dst" ]] || {
    echo "Debug-symbol extraction produced an empty file: $dst" >&2
    exit 1
  }
  readelf -S "$dst" | grep -Eq '\.debug_(info|line)' || {
    echo "No DWARF debug sections found in $dst; ensure Android Unix objects use -g1 or better" >&2
    exit 1
  }
  count=$((count + 1))
done

[[ "$count" -ge 2 ]] || {
  echo "Expected to preserve at least ntdll.so and the Wine loader, preserved $count files" >&2
  exit 1
}

printf 'Preserved %s Android runtime debug-symbol files in %s\n' "$count" "$DEBUG_DIR"
du -sh "$DEBUG_DIR"
