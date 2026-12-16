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
if "--without-gstreamer" in s0:
    s0 = s0.replace(" --without-gstreamer", "")
step0.write_text(s0, encoding="utf-8")

s = arm64ec.read_text(encoding="utf-8")
s = s.replace("      --with-gstreamer \\\n", "")
old_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=$RUNTIME_PATH/lib -Wl,-z,max-page-size=16384"'
new_ldflags = 'export LDFLAGS="-L$deps/lib -Wl,-rpath=\\$ORIGIN -Wl,-z,max-page-size=16384"'
if old_ldflags in s:
    s = s.replace(old_ldflags, new_ldflags, 1)
elif new_ldflags not in s:
    raise SystemExit("could not safely replace the Termux-specific runtime RPATH")
arm64ec.write_text(s, encoding="utf-8")

if "--without-gstreamer" in s0 or "--with-gstreamer" in s:
    raise SystemExit("obsolete GStreamer configure switches remain")
if "-Wl,-rpath=\\$ORIGIN" not in s:
    raise SystemExit("Winlator-relative RPATH was not installed")
if "-Wl,-rpath=$RUNTIME_PATH/lib" in s:
    raise SystemExit("Termux app-private RPATH remains in the Winlator build")

print("Prepared Android build scripts for Winlator:")
print("- Removed stale GStreamer configure switches unsupported by pinned Wine")
print("- Replaced Termux absolute runtime RPATH with relative $ORIGIN")
print("- Kept 16 KiB ELF max-page-size linker setting")
PY
