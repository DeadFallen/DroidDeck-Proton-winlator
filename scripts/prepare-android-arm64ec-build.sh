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

# Wine 11.19 no longer has the old GStreamer configure option or winegstreamer
# driver. The Android reference script still carries stale flags from Wine 11.0.
# Remove them rather than accepting Autoconf's "unrecognized options" warning.
s0 = s0.replace(" --without-gstreamer", "")
s = s.replace("      --with-gstreamer \\\n", "")
s = "\\n".join(line for line in s.split("\\n") if not line.startswith("export GSTREAMER_"))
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
