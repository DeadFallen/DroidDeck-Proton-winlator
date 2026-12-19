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

# Do not bake the Termux installation prefix into Android ELF files.
old_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-z,max-page-size=16384"'
new_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=\\$ORIGIN -Wl,-z,max-page-size=16384"'
if old_ldflags in s:
    s = s.replace(old_ldflags, new_ldflags, 1)
elif new_ldflags not in s:
    raise SystemExit("unrecognized LDFLAGS; refusing to guess at the target RPATH")

if "-Wl,-rpath=$RUNTIME_PATH/lib" in s or "/data/data/com.termux/files/usr/lib" in s:
    raise SystemExit("Termux absolute runtime RPATH remains")
if "--with-gstreamer" not in s or "--without-gstreamer" in s:
    raise SystemExit("Android GStreamer configure setting is inconsistent")

arm64ec.write_text(s, encoding="utf-8")
print("Android build configuration checked:")
print("- native host helper build keeps --without-gstreamer")
print("- Android ARM64EC target keeps --with-gstreamer and its flags")
print("- Termux absolute RPATH replaced; relative RPATH still requires per-ELF audit")
PY
