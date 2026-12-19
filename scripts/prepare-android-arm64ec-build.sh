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

# OpenXR's Android loader is not part of the current target sysroot. Do not
# accidentally link the host Linux libopenxr_loader into the Android runtime.
if "--without-openxr" not in s:
    marker = "      --with-vulkan \\\n"
    if marker not in s:
        raise SystemExit("could not locate Vulkan configure switch for OpenXR exclusion")
    s = s.replace(marker, marker + "      --without-openxr \\\n", 1)

arm64ec.write_text(s, encoding="utf-8")

if "--with-gstreamer" in s or "--with-gstreamer" in s0:
    raise SystemExit("unsupported GStreamer configure switch remains")
if "-Wl,-rpath=\\$ORIGIN" not in s:
    raise SystemExit("Winlator-relative RPATH was not installed")
if "-Wl,-rpath=$RUNTIME_PATH/lib" in s:
    raise SystemExit("Termux absolute runtime RPATH remains")
if "--without-openxr" not in s:
    raise SystemExit("OpenXR was not explicitly disabled for Android target")

print("Prepared Android-only Wine build:")
print("- Bionic target preserved; Linux is host-only")
print("- Termux absolute RPATH replaced with escaped $ORIGIN")
print("- OpenXR disabled until an Android-target loader is supplied")
print("- Unsupported GStreamer configure option removed")
PY
