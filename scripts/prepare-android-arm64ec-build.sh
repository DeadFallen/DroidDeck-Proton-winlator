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

# Native helper tools are built on the Linux host and must not probe or link
# Android GStreamer. The Android ARM64EC target, however, must retain it.
if "--without-gstreamer" not in s0:
    raise SystemExit("native build-step0 must keep --without-gstreamer")
if "--with-gstreamer" not in s:
    raise SystemExit("Android ARM64EC target lost --with-gstreamer")
for variable in ("GSTREAMER_CFLAGS", "GSTREAMER_LIBS"):
    if f"export {variable}=" not in s:
        raise SystemExit(f"Android target is missing {variable}")

# The imported component lives in Winlator's ContentsManager directory. Wine's
# compiled-in prefix must match the exact profile identifier (name + versionCode).
old_install = "export install_dir=$deps/../opt/wine"
new_install = "export install_dir=/data/data/com.winlator.cmod/files/contents/Proton/11-14.8-arm64ec-111408"
if old_install in s:
    s = s.replace(old_install, new_install, 1)
elif new_install not in s:
    raise SystemExit("unrecognized Wine install_dir; refusing to build a non-relocatable component")

# TermuxFS is a build sysroot, not the runtime library location. At runtime,
# Winlator provides its Bionic/X11 libraries under imagefs/usr/lib.
old_runtime = 'export RUNTIME_PATH="/data/data/com.termux/files/usr"'
new_runtime = 'export RUNTIME_PATH="/data/data/com.winlator.cmod/files/imagefs/usr"'
if old_runtime in s:
    s = s.replace(old_runtime, new_runtime, 1)
elif new_runtime not in s:
    raise SystemExit("unrecognized runtime library path; refusing to guess")

expected_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-z,max-page-size=16384"'
if expected_ldflags not in s:
    raise SystemExit("Android target RPATH/page-size flags differ from the audited reference")
if "/data/data/com.termux/files/usr/lib" in s:
    raise SystemExit("Termux absolute runtime library path remains")
if "--with-gstreamer" not in s or "--without-gstreamer" in s:
    raise SystemExit("Android GStreamer configure setting is inconsistent")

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
print("- native host helper build keeps --without-gstreamer")
print("- Android target keeps --with-gstreamer and its flags")
print("- runtime RPATH points to Winlator imagefs/usr/lib")
print("- compiled Wine prefix matches ContentsManager Proton profile path")
PY
