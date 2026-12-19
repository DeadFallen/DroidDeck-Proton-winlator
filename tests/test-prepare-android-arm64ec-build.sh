#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/repo/scripts" "$TMP/repo/wine/build-scripts"
cp "$ROOT/scripts/prepare-android-arm64ec-build.sh" "$TMP/repo/scripts/"
cat > "$TMP/repo/wine/build-scripts/build-step0.sh" <<'STEP0'
#!/bin/bash
./configure --without-gstreamer
STEP0
cat > "$TMP/repo/wine/build-scripts/build-step-arm64ec.sh" <<'STEP'
#!/bin/bash
export OUTPUT_DIR="$HOME/compiled-files-aarch64"
export deps="$HOME/termuxfs/aarch64/data/data/com.termux/files/usr"
export RUNTIME_PATH="/data/data/com.termux/files/usr"
export install_dir=$deps/../opt/wine
export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-z,max-page-size=16384"

for arg in "$@"; do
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

echo "Android ARM64EC staging transformation test passed."
