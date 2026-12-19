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

# build-step0 builds native host-side Wine tools. Its no-GStreamer setting is
# intentional and must not leak into the Android target configuration.
if "--without-gstreamer" not in s0:
    raise SystemExit("native build-step0 must keep --without-gstreamer")

# The Android ARM64EC runtime uses the TermuxFS GStreamer libraries exported
# by the reference build script. Keep the target feature enabled.
if "--with-gstreamer" not in s:
    raise SystemExit("Android ARM64EC target must keep --with-gstreamer")
if "GSTREAMER_CFLAGS=" not in s or "GSTREAMER_LIBS=" not in s:
    raise SystemExit("Android target GStreamer dependency flags are missing")

old_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-z,max-page-size=16384"'
new_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=\\$ORIGIN -Wl,-z,max-page-size=16384"'
if old_ldflags in s:
    s = s.replace(old_ldflags, new_ldflags, 1)
elif new_ldflags not in s:
    raise SystemExit("could not safely locate Android runtime RPATH setting")
arm64ec.write_text(s, encoding="utf-8")

if "-Wl,-rpath=$RUNTIME_PATH/lib" in s:
    raise SystemExit("Termux absolute runtime RPATH remains")
if "-Wl,-rpath=\\$ORIGIN" not in s:
    raise SystemExit("Winlator-relative RPATH was not installed")

print("Prepared Android ARM64EC build:")
print("- native host tools retain --without-gstreamer")
print("- Android target retains --with-gstreamer and its TermuxFS flags")
print("- target RPATH no longer points at an absolute Termux installation")
PY
