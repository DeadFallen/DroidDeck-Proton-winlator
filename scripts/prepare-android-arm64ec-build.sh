#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WINE="$ROOT/wine"
STEP0="$WINE/build-scripts/build-step0.sh"
STEP_ARM64EC="$WINE/build-scripts/build-step-arm64ec.sh"

python3 - "$STEP0" "$STEP_ARM64EC" <<'PY'
from pathlib import Path
import sys

step0, arm64ec = map(Path, sys.argv[1:])
for path in (step0, arm64ec):
    if not path.is_file():
        raise SystemExit(f"missing expected Android build script: {path}")

s0 = step0.read_text(encoding="utf-8")
s = arm64ec.read_text(encoding="utf-8")

# Preserve minimal DWARF for the native Android side so device tombstones can
# be symbolized. Keep the Windows PE cross-build optimized without debug bloat.
port_root = 'PORT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"'
if port_root not in s:
    shebang = "#!/bin/bash\n"
    if not s.startswith(shebang):
        raise SystemExit("unrecognized Android build-script shebang")
    s = s.replace(shebang, shebang + "\n" + port_root + "\n", 1)

old_c_opts = 'export C_OPTS="-g0 -O2 -Wno-declaration-after-statement -Wno-implicit-function-declaration -Wno-int-conversion -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES"'
new_c_opts = old_c_opts.replace("-g0", "-g1", 1)
if old_c_opts in s:
    s = s.replace(old_c_opts, new_c_opts, 1)
elif new_c_opts not in s:
    raise SystemExit("unrecognized Android C_OPTS; refusing to build without debug line tables")
if 'export CROSSCFLAGS="-g0 -O2"' not in s:
    raise SystemExit("unexpected Windows PE CROSSCFLAGS; refusing to change PE debug policy")

strip_anchor = '    echo "Stripping binaries with llvm-strip to shrink the tree..."'
preserve_symbols = '    bash "$PORT_ROOT/scripts/preserve-android-debug-symbols.sh" "$OUTPUT_DIR" "$TOOLCHAIN/llvm-objcopy"\n' + strip_anchor
if strip_anchor in s:
    s = s.replace(strip_anchor, preserve_symbols, 1)
elif 'preserve-android-debug-symbols.sh' not in s:
    raise SystemExit("unrecognized Android strip block; refusing to discard symbols")


# TermuxFS X11 headers redirect SysV SHM calls to libandroid_shm* symbols.
# The reference shim only exported the POSIX names (shmget/shmat/shmdt/shmctl),
# which leaves Winlator's winex11.so with unresolved libandroid_shmdt symbols.
sysvshm_source = arm64ec.parent.parent / "android/android_sysvshm/android_sysvshm.c"
if not sysvshm_source.is_file():
    raise SystemExit(f"missing Android SysVSHM implementation: {sysvshm_source}")
sysvshm_text = sysvshm_source.read_text(encoding="utf-8")
aliases = """/* TermuxFS X11 compatibility aliases; keep both POSIX and redirected names exported. */
int libandroid_shmget(key_t key, size_t size, int flags) __attribute__((alias("shmget")));
void *libandroid_shmat(int shmid, const void *shmaddr, int shmflg) __attribute__((alias("shmat")));
int libandroid_shmdt(const void *shmaddr) __attribute__((alias("shmdt")));
int libandroid_shmctl(int shmid, int cmd, struct shmid_ds *buf) __attribute__((alias("shmctl")));
"""
alias_names = ("libandroid_shmget", "libandroid_shmat", "libandroid_shmdt", "libandroid_shmctl")
present = [name in sysvshm_text for name in alias_names]
if all(present):
    pass
elif any(present):
    raise SystemExit("Android SysVSHM shim contains an incomplete libandroid_* alias set")
else:
    for symbol in ("int shmget(", "void* shmat(", "int shmdt(", "int shmctl("):
        if symbol not in sysvshm_text:
            raise SystemExit(f"Android SysVSHM implementation is missing base API: {symbol}")
    sysvshm_source.write_text(sysvshm_text.rstrip() + "\n\n" + aliases, encoding="utf-8")

# The Android reference script must fail before Wine's large link if its
# compatibility library does not export every redirected symbol.
build_check_anchor = "./build-aarch64.sh\n        if [ $? -eq 0 ]; then\n            echo \"android_sysvshm built successfully\""
build_check = """./build-aarch64.sh
        if [ $? -eq 0 ]; then
            for symbol in libandroid_shmget libandroid_shmat libandroid_shmdt libandroid_shmctl; do
                if ! "$TOOLCHAIN/llvm-nm" -D --defined-only "$PROJECT_ROOT/android/android_sysvshm/build-aarch64/libandroid-sysvshm.so" | awk -v symbol="$symbol" '$NF == symbol { found=1 } END { exit !found }'; then
                    echo "Android SysVSHM library is missing exported symbol: $symbol" >&2
                    exit 1
                fi
            done"""
if build_check_anchor in s:
    s = s.replace(build_check_anchor, build_check, 1)
elif all(f'echo "Android SysVSHM library is missing exported symbol: {name}"' in s for name in alias_names):
    pass
else:
    raise SystemExit("unrecognized Android SysVSHM build block; refusing to skip export validation")

# Wine 11.19 no longer has the old GStreamer configure option or winegstreamer
# driver. The Android reference script still carries stale flags from Wine 11.0.
# Remove them rather than accepting Autoconf's "unrecognized options" warning.
s0 = s0.replace(" --without-gstreamer", "")
s = s.replace("      --with-gstreamer \\\n", "")
s = "\n".join(line for line in s.splitlines() if not line.startswith("export GSTREAMER_"))
if "--with-gstreamer" in s or "--without-gstreamer" in s0 or "GSTREAMER_" in s:
    raise SystemExit("obsolete GStreamer configure options remain in Wine 11.19 build scripts")
step0.write_text(s0, encoding="utf-8")

# The imported component lives in Winlator's ContentsManager directory. Wine's
# compiled-in prefix must match the exact profile identifier (name + versionCode).
old_install = "export install_dir=$deps/../opt/wine"
new_install = "export install_dir=/data/data/com.winlator.cmod/files/contents/Proton/11-19.2-arm64ec-111902"
if old_install in s:
    s = s.replace(old_install, new_install, 1)
elif new_install not in s:
    raise SystemExit("unrecognized Wine install_dir; refusing to build a non-relocatable component")

# --prefix is the runtime path embedded into Wine, not a writable path on the
# GitHub runner. Stage make install beneath OUTPUT_DIR and copy from that tree.
stage_line = 'export install_stage_dir="$OUTPUT_DIR/stage"'
if stage_line not in s:
    s = s.replace(new_install, new_install + "\n" + stage_line, 1)

old_build = """    rm -rf $OUTPUT_DIR/bin
    rm -rf $OUTPUT_DIR/lib
    rm -rf $OUTPUT_DIR/share
    rm -rf $install_dir
    make -j"$(nproc)" || exit 1"""
new_build = """    rm -rf "$OUTPUT_DIR/bin"
    rm -rf "$OUTPUT_DIR/lib"
    rm -rf "$OUTPUT_DIR/share"
    rm -rf "$install_stage_dir"
    make -j"$(nproc)" || exit 1"""
if old_build not in s:
    if new_build not in s:
        raise SystemExit("unrecognized Android build cleanup block; refusing unsafe install")
else:
    s = s.replace(old_build, new_build, 1)

old_install_block = """    mkdir -p $OUTPUT_DIR/bin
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
    cp -r $install_dir/share/wine  $OUTPUT_DIR/share"""
new_install_block = '''    mkdir -p "$OUTPUT_DIR/bin" "$OUTPUT_DIR/lib" "$OUTPUT_DIR/share"
    rm -rf "$install_stage_dir"
    mkdir -p "$install_stage_dir"
    make install DESTDIR="$install_stage_dir" -j"$(nproc)" || exit 1
    STAGED_PREFIX="$install_stage_dir$install_dir"
    test -d "$STAGED_PREFIX/bin" || { echo "Staged Wine prefix missing: $STAGED_PREFIX" >&2; exit 1; }
    echo "Copying staged Android runtime files..."
    cp -r "$STAGED_PREFIX"/bin/wine* "$OUTPUT_DIR/bin/"
    cp -r "$STAGED_PREFIX"/bin/reg* "$OUTPUT_DIR/bin/"
    cp -r "$STAGED_PREFIX"/bin/msi* "$OUTPUT_DIR/bin/"
    cp -r "$STAGED_PREFIX"/bin/notepad "$OUTPUT_DIR/bin/"
    cp -r "$STAGED_PREFIX"/lib/wine "$OUTPUT_DIR/lib/"
    cp -r "$STAGED_PREFIX"/share/wine "$OUTPUT_DIR/share/"
    test -f "$deps/lib/libandroid-sysvshm.so" || { echo "Android SysVSHM runtime library missing from TermuxFS" >&2; exit 1; }
    cp -f "$deps/lib/libandroid-sysvshm.so" "$OUTPUT_DIR/lib/"
    rm -rf "$install_stage_dir"'''
if old_install_block not in s:
    if new_install_block not in s:
        raise SystemExit("unrecognized Android install/copy block; refusing unsafe install")
else:
    s = s.replace(old_install_block, new_install_block, 1)

s = s.replace('    ln -sf ../lib/wine/aarch64-unix/wine "$install_dir/bin/wine"\n', '')
s = s.replace('    ln -sf ../lib/wine/aarch64-unix/wine-preloader "$install_dir/bin/wine-preloader"\n', '')
for forbidden in ('rm -rf $install_dir', 'mkdir -p $install_dir', 'make install -j$(nproc)', '$install_dir/bin/wine*', '$install_dir/lib/wine'):
    if forbidden in s:
        raise SystemExit(f"unsafe direct runtime-prefix filesystem operation remains: {forbidden}")
for required in ('make install DESTDIR="$install_stage_dir"', 'STAGED_PREFIX="$install_stage_dir$install_dir"', 'ln -sf ../lib/wine/aarch64-unix/wine "$OUTPUT_DIR/bin/wine"'):
    if required not in s:
        raise SystemExit(f"missing staged installation invariant: {required}")

# TermuxFS is a build sysroot, not the runtime library location. At runtime,
# Winlator provides its Bionic/X11 libraries under imagefs/usr/lib.
old_runtime = 'export RUNTIME_PATH="/data/data/com.termux/files/usr"'
new_runtime = 'export RUNTIME_PATH="/data/data/com.winlator.cmod/files/imagefs/usr"'
if old_runtime in s:
    s = s.replace(old_runtime, new_runtime, 1)
elif new_runtime not in s:
    raise SystemExit("unrecognized runtime library path; refusing to guess")

old_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-z,max-page-size=16384"'
new_ldflags = r'export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-rpath,\\\$\$ORIGIN/../.. -Wl,-z,max-page-size=16384 -Wl,--build-id=sha1"'
if old_ldflags in s:
    s = s.replace(old_ldflags, new_ldflags, 1)
elif new_ldflags not in s:
    raise SystemExit("unrecognized Android LDFLAGS; refusing to guess component RUNPATH")
if new_ldflags not in s:
    raise SystemExit("Android target component-relative RUNPATH is missing")
# OpenXR is not part of Winlator's runtime graphics path. The TermuxFS sysroot
# advertises OpenXR pkg-config metadata but does not ship the loader library,
# so leave the optional Wine OpenXR module out of this Android component.
openxr_disable = "export enable_wineopenxr=no"
if openxr_disable not in s:
    s = s.replace(new_ldflags, new_ldflags + "\n" + openxr_disable, 1)
if openxr_disable not in s:
    raise SystemExit("failed to disable the unavailable optional OpenXR module")
if "/data/data/com.termux/files/usr/lib" in s:
    raise SystemExit("Termux absolute runtime library path remains")
if "--with-gstreamer" in s or "--without-gstreamer" in s0 or "GSTREAMER_" in s:
    raise SystemExit("obsolete GStreamer configure options remain in Wine 11.19 build scripts")

for required in (
    "--prefix $install_dir",
    "--bindir $install_dir/bin",
    "--libdir $install_dir/lib",
    "--exec-prefix $install_dir",
):
    if required not in s:
        raise SystemExit(f"Android target does not use the Winlator install prefix: {required}")

arm64ec.write_text(s, encoding="utf-8")
print("Android ARM64EC target configuration checked:")
print("- obsolete GStreamer configure flags removed from Wine 11.19 scripts")
print("- runtime RPATH points to Winlator imagefs/usr/lib")
print("- compiled Wine prefix matches ContentsManager Proton profile path")
PY
