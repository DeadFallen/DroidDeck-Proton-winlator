#!/usr/bin/env bash
set -euo pipefail

# CI fixture for the Winlator WCP archive contract.

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FILES="$TMP/files"
mkdir -p "$FILES/bin-arm64" \
    "$FILES/lib/wine/aarch64-unix" \
    "$FILES/lib/wine/aarch64-windows" \
    "$FILES/lib/wine/i386-windows" \
    "$FILES/lib/wine/x86_64-windows" \
    "$FILES/share/default_pfx_arm64/drive_c/windows/system32"
printf '#!/bin/sh\nexit 0\n' > "$FILES/bin-arm64/wine"
printf '#!/bin/sh\nexit 0\n' > "$FILES/bin-arm64/wineserver"
chmod +x "$FILES/bin-arm64/wine" "$FILES/bin-arm64/wineserver"
touch "$FILES/lib/wine/aarch64-unix/ntdll.so" "$FILES/lib/wine/aarch64-unix/winedmo.so"
touch "$FILES/lib/wine/aarch64-windows/ntdll.dll" "$FILES/lib/wine/aarch64-windows/winedmo.dll"
touch "$FILES/lib/wine/aarch64-windows/kernel32.dll" "$FILES/lib/wine/aarch64-windows/shell32.dll"
touch "$FILES/lib/wine/i386-windows/ntdll.dll" "$FILES/lib/wine/i386-windows/shell32.dll"
touch "$FILES/lib/wine/x86_64-windows/shell32.dll"
touch "$FILES/share/default_pfx_arm64/system.reg"
touch "$FILES/share/default_pfx_arm64/user.reg"
ln -s ../../../../../lib/wine/aarch64-windows/kernel32.dll "$FILES/share/default_pfx_arm64/drive_c/windows/system32/kernel32.dll"
ln -s bin-arm64 "$FILES/bin"

python3 - "$TMP/build-info.json" "$FILES" <<'PY'
import hashlib, json, os, sys
files = sys.argv[2]
paths = [
    "files/lib/wine/aarch64-unix/ntdll.so",
    "files/bin-arm64/wineserver",
    "files/lib/wine/aarch64-windows/shell32.dll",
    "files/lib/wine/i386-windows/shell32.dll",
    "files/lib/wine/x86_64-windows/shell32.dll",
]
info = {
    "version": "11-14.6",
    "proton_wine_repo": "https://github.com/The412Banner/proton-wine",
    "proton_wine_branch": "banner-proton/11.14",
    "proton_wine_commit": "23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8",
    "sha256": {},
}
for rel in paths:
    with open(os.path.join(files, rel[len("files/"):]), "rb") as f:
        info["sha256"][rel] = hashlib.sha256(f.read()).hexdigest()
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(info, f)
PY
SKIP_ELF_CHECK=1 bash "$ROOT/scripts/package-winlator-wcp.sh" "$FILES" "$TMP/out" "11-14.6" "$TMP/build-info.json"

python3 - "$TMP/out/proton-11-14.6-arm64ec.wcp" <<'PY'
import json, subprocess, sys, tarfile, tempfile, os
archive = sys.argv[1]
with tarfile.open(archive, "r:xz") as tf:
    names = set(tf.getnames())
    profile_name = next(n for n in names if n.endswith("profile.json"))
    profile = json.load(tf.extractfile(profile_name))
    assert profile["type"] == "Proton"
    assert profile["versionName"] == "11-14.6-arm64ec"
    import re
    match = re.fullmatch(r"(wine|proton)-([0-9.]+)-?([0-9.]+)?-(x86|x86_64|arm64ec)", "proton-" + profile["versionName"])
    assert match and match.groups() == ("proton", "11", "14.6", "arm64ec")
    assert profile["wine"]["binPath"] == "bin"
    assert profile["wine"]["libPath"] == "lib"
    assert profile["wine"]["prefixPack"] == "prefixPack.txz"
    assert any(n.endswith("prefixPack.txz") for n in names)
    assert any(n.endswith("bin-arm64/wine") for n in names)
    bin_link = next(n for n in names if n.rstrip("/").endswith("/bin") or n == "./bin")
    assert tf.getmember(bin_link).issym() and tf.getmember(bin_link).linkname == "bin-arm64"
    assert not any("default_pfx_arm64" in n for n in names)
    assert any(n.endswith("build-info.json") for n in names)
    build_info_name = next(n for n in names if n.endswith("build-info.json"))
    build_info = json.load(tf.extractfile(build_info_name))
    assert build_info["proton_wine_commit"] == "23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8"
    prefix_name = next(n for n in names if n.endswith("prefixPack.txz"))
    prefix_bytes = tf.extractfile(prefix_name).read()
with tempfile.NamedTemporaryFile() as f:
    f.write(prefix_bytes); f.flush()
    with tarfile.open(f.name, "r:xz") as pt:
        pnames = set(pt.getnames())
        assert any(n.endswith(".wine/system.reg") for n in pnames)
        assert any(n.endswith(".wine/user.reg") for n in pnames)
        assert not any(m.issym() and "lib/wine/" in m.linkname for m in pt.getmembers())
print("Winlator WCP packaging self-test passed")
PY
