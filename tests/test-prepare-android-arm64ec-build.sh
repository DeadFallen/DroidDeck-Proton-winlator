#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/repo/scripts" "$TMP/repo/wine/build-scripts" "$TMP/repo/wine/android/android_sysvshm"
cp "$ROOT/scripts/prepare-android-arm64ec-build.sh" "$TMP/repo/scripts/"
cat > "$TMP/repo/wine/android/android_sysvshm/android_sysvshm.c" <<'SHM'
#include <stddef.h>
typedef int key_t;
struct shmid_ds { int dummy; };
int shmget(key_t key, size_t size, int flags) { return 0; }
void* shmat(int shmid, const void *addr, int flags) { return 0; }
int shmdt(const void *addr) { return 0; }
int shmctl(int shmid, int cmd, struct shmid_ds *buf) { return 0; }
SHM
cat > "$TMP/repo/wine/build-scripts/build-step0.sh" <<'STEP0'
#!/bin/bash
./configure --without-gstreamer
STEP0
cat > "$TMP/repo/wine/build-scripts/build-step-arm64ec.sh" <<'STEP'
#!/bin/bash
export OUTPUT_DIR="$HOME/compiled-files-aarch64"
export C_OPTS="-g0 -O2 -Wno-declaration-after-statement -Wno-implicit-function-declaration -Wno-int-conversion -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES"
export CROSSCFLAGS="-g0 -O2"
export deps="$HOME/termuxfs/aarch64/data/data/com.termux/files/usr"
export RUNTIME_PATH="/data/data/com.termux/files/usr"
export install_dir=$deps/../opt/wine
export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-z,max-page-size=16384"

for arg in "$@"; do
  if [ "$arg" == "--build-sysvshm" ]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
    if [ -d "$PROJECT_ROOT/android/android_sysvshm" ]; then
        echo "Building android_sysvshm library..."
        cd "$PROJECT_ROOT/android/android_sysvshm"
        ./build-aarch64.sh
        if [ $? -eq 0 ]; then
            echo "android_sysvshm built successfully"
            mkdir -p "$deps/lib"
            cp build-aarch64/libandroid-sysvshm.so "$deps/lib/"
        else
            echo "Warning: android_sysvshm build failed"
        fi
        cd "$PROJECT_ROOT"
    fi
  fi

  if [ "$arg" == "--configure" ]; then
    ./configure \
      --prefix $install_dir \
      --bindir $install_dir/bin \
      --libdir $install_dir/lib \
      --exec-prefix $install_dir \
      --with-gstreamer \
      || exit 1
  fi
  if [ "$arg" == "--build" ]; then
    rm -rf $OUTPUT_DIR/bin
    rm -rf $OUTPUT_DIR/lib
    rm -rf $OUTPUT_DIR/share
    rm -rf $install_dir
    make -j"$(nproc)" || exit 1
  fi
  if [ "$arg" == "--strip-test-anchor" ]; then
    echo "Stripping binaries with llvm-strip to shrink the tree..."
  fi

  if [ "$arg" == "--install" ]; then
    mkdir -p $OUTPUT_DIR/bin
    mkdir -p $OUTPUT_DIR/lib
    mkdir -p $OUTPUT_DIR/share
    mkdir -p $install_dir
    make install -j$(nproc) || exit 1
    echo "Copying files..."
    cp -r $install_dir/bin/wine* $OUTPUT_DIR/bin
    cp -r $install_dir/bin/reg* $OUTPUT_DIR/bin
    cp -r $install_dir/bin/msi* $OUTPUT_DIR/bin
    cp -r $install_dir/bin/notepad $OUTPUT_DIR/bin
    cp -r $install_dir/lib/wine  $OUTPUT_DIR/lib
    cp -r $install_dir/share/wine  $OUTPUT_DIR/share
    ln -sf ../lib/wine/aarch64-unix/wine "$install_dir/bin/wine"
    ln -sf ../lib/wine/aarch64-unix/wine "$OUTPUT_DIR/bin/wine"
    ln -sf ../lib/wine/aarch64-unix/wine-preloader "$OUTPUT_DIR/bin/wine-preloader"
    ln -sf ../lib/wine/aarch64-unix/wine-preloader "$install_dir/bin/wine-preloader"
  fi
done
STEP
chmod +x "$TMP/repo/wine/build-scripts/"*.sh

(
  cd "$TMP/repo"
  bash scripts/prepare-android-arm64ec-build.sh
)

TARGET="$TMP/repo/wine/build-scripts/build-step-arm64ec.sh"
bash -n "$TARGET"
grep -Fq 'export install_dir=/data/data/com.winlator.cmod/files/contents/Proton/11-19.2-arm64ec-111902' "$TARGET"
grep -Fq 'export install_stage_dir="$OUTPUT_DIR/stage"' "$TARGET"
grep -Fq 'export C_OPTS="-g1 -O2' "$TARGET"
grep -Fq 'export CROSSCFLAGS="-g0 -O2"' "$TARGET"
grep -Fq 'PORT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"' "$TARGET"
grep -Fq 'preserve-android-debug-symbols.sh' "$TARGET"
grep -Fq 'make install DESTDIR="$install_stage_dir"' "$TARGET"
grep -Fq 'STAGED_PREFIX="$install_stage_dir$install_dir"' "$TARGET"
grep -Fq 'ln -sf ../lib/wine/aarch64-unix/wine "$OUTPUT_DIR/bin/wine"' "$TARGET"
grep -Fq 'ln -sf ../lib/wine/aarch64-unix/wine-preloader "$OUTPUT_DIR/bin/wine-preloader"' "$TARGET"
! grep -Fq 'rm -rf $install_dir' "$TARGET"
! grep -Fq 'mkdir -p $install_dir' "$TARGET"
! grep -Fq 'make install -j$(nproc)' "$TARGET"
! grep -Fq -- '--with-gstreamer' "$TARGET"
! grep -Fq -- '--without-gstreamer' "$TMP/repo/wine/build-scripts/build-step0.sh"
! grep -Fq 'GSTREAMER_' "$TARGET"
grep -Fq 'export RUNTIME_PATH="/data/data/com.winlator.cmod/files/imagefs/usr"' "$TARGET"
grep -Fq 'export LDFLAGS=' "$TARGET"
grep -Fq -- '-Wl,--build-id=sha1' "$TARGET"
# RUNPATH quoting is validated end-to-end through Bash, GNU Make and the recipe shell below.
grep -Fq 'export enable_wineopenxr=no' "$TARGET"
for symbol in libandroid_shmget libandroid_shmat libandroid_shmdt libandroid_shmctl; do
  grep -Fq "$symbol" "$TMP/repo/wine/android/android_sysvshm/android_sysvshm.c"
  grep -Fq "$symbol" "$TARGET"
done

# Exercise the real shell -> environment -> GNU make -> recipe-shell path.
# The linker must receive a literal single-dollar $ORIGIN, not "\RIGIN".
mkdir -p "$TMP/link-test" "$TMP/link-bin"
cat > "$TMP/link-bin/capture-link-args" <<'CAPTURE'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CAPTURE_ARGS"
CAPTURE
chmod +x "$TMP/link-bin/capture-link-args"
cat > "$TMP/link-test/Makefile" <<'MAKE'
all:
	@capture-link-args $(LDFLAGS)
MAKE
(
  export HOME="$TMP/home"
  source "$TARGET"
  export PATH="$TMP/link-bin:$PATH"
  export CAPTURE_ARGS="$TMP/link-test/link-args.txt"
  make -C "$TMP/link-test"
)
cat "$TMP/link-test/link-args.txt"
grep -Fxq -- '-Wl,-rpath,$ORIGIN/../..' "$TMP/link-test/link-args.txt"
# From lib/wine/aarch64-unix, two parent levels resolve to component/lib.
mkdir -p "$TMP/component/lib/wine/aarch64-unix"
resolved_lib="$(realpath -m "$TMP/component/lib/wine/aarch64-unix/../..")"
test "$resolved_lib" = "$TMP/component/lib"

# Execute the transformed install branch with a fake make. This verifies that
# DESTDIR staging produces the expected runtime tree and never writes to the
# absolute Android ContentsManager path on the CI host.
mkdir -p "$TMP/mockbin" "$TMP/home"
mkdir -p "$TMP/home/termuxfs/aarch64/data/data/com.termux/files/usr/lib"
printf "mock sysvshm library\\n" > "$TMP/home/termuxfs/aarch64/data/data/com.termux/files/usr/lib/libandroid-sysvshm.so"
cat > "$TMP/mockbin/make" <<'MAKE'
#!/usr/bin/env bash
set -euo pipefail
destdir=""
for arg in "$@"; do
  case "$arg" in DESTDIR=*) destdir="${arg#DESTDIR=}";; esac
done
[[ "$1" == "install" && -n "$destdir" ]] || exit 3
prefix="$destdir/data/data/com.winlator.cmod/files/contents/Proton/11-19.2-arm64ec-111902"
mkdir -p "$prefix/bin" "$prefix/lib/wine/aarch64-unix" "$prefix/share/wine"
for name in wine64 wineserver wineboot regedit msiexec notepad; do
  printf '#!/system/bin/sh\\nexit 0\\n' > "$prefix/bin/$name"
  chmod 0755 "$prefix/bin/$name"
done
printf '#!/system/bin/sh\\nexit 0\\n' > "$prefix/lib/wine/aarch64-unix/wine"
printf '#!/system/bin/sh\\nexit 0\\n' > "$prefix/lib/wine/aarch64-unix/wine-preloader"
chmod 0755 "$prefix/lib/wine/aarch64-unix/"*
touch "$prefix/share/wine/wine.inf"
MAKE
chmod +x "$TMP/mockbin/make"
PATH="$TMP/mockbin:$PATH" HOME="$TMP/home" bash "$TARGET" --install
OUT="$TMP/home/compiled-files-aarch64"
test -x "$OUT/bin/wine"
test "$(readlink "$OUT/bin/wine")" = "../lib/wine/aarch64-unix/wine"
test -x "$OUT/bin/wineserver"
test -x "$OUT/bin/wine-preloader"
test -f "$OUT/lib/wine/aarch64-unix/wine"
test -f "$OUT/share/wine/wine.inf"
test -f "$OUT/lib/libandroid-sysvshm.so"
test ! -e "$OUT/stage"
test ! -e "/data/data/com.winlator.cmod/files/contents/Proton/11-19.2-arm64ec-111902"


echo "Android ARM64EC staging transformation test passed."
