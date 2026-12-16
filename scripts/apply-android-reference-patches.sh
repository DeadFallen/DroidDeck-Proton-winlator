#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WINE_DIR="$ROOT/wine"
REFERENCE="$ROOT/android-reference"
PATCH_SCRIPT="$REFERENCE/build-scripts/build-step-apply-patches.sh"
EXPECTED_WINE_COMMIT="23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8"
REPORT="$ROOT/android-patch-application.txt"

[[ -d "$WINE_DIR/.git" || -f "$WINE_DIR/.git" ]] || { echo "Wine submodule is missing" >&2; exit 2; }
[[ -f "$PATCH_SCRIPT" ]] || { echo "Android reference patch list is missing" >&2; exit 2; }
actual="$(git -C "$WINE_DIR" rev-parse HEAD)"
[[ "$actual" == "$EXPECTED_WINE_COMMIT" ]] || {
  echo "Unexpected Wine source: $actual (expected $EXPECTED_WINE_COMMIT)" >&2
  exit 2
}

python3 - "$PATCH_SCRIPT" "$REFERENCE/android/patches" "$WINE_DIR" "$REPORT" <<'PY'
import pathlib, re, subprocess, sys

script, patch_dir, wine_dir, report_path = map(pathlib.Path, sys.argv[1:])
names = re.findall(r'"([^"]+\\.patch)"', script.read_text(encoding="utf-8"))
if not names:
    raise SystemExit("No Android patch list found")

rows = []
for name in names:
    patch = patch_dir / name
    if not patch.is_file():
        rows.append((name, "MISSING"))
        continue
    check = subprocess.run(
        ["git", "-C", str(wine_dir), "apply", "--check", str(patch)],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    if check.returncode == 0:
        subprocess.run(["git", "-C", str(wine_dir), "apply", str(patch)], check=True)
        rows.append((name, "APPLIED"))
        continue
    reverse = subprocess.run(
        ["git", "-C", str(wine_dir), "apply", "--reverse", "--check", str(patch)],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    rows.append((name, "ALREADY_PRESENT" if reverse.returncode == 0 else "MANUAL_PORT_REQUIRED"))

counts = {}
for _, status in rows:
    counts[status] = counts.get(status, 0) + 1
lines = [
    "Android patch application against pinned DroidDeck-Proton 11-14.8 Wine",
    "Wine commit: 23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8",
    f"Reference patches: {len(names)}",
    "",
]
lines.extend(f"{status:22} {name}" for name, status in rows)
lines.extend(["", "Summary: " + ", ".join(f"{key}={value}" for key, value in sorted(counts.items()))])
report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
print("\n".join(lines))

expected = {"APPLIED": 48, "ALREADY_PRESENT": 3, "MANUAL_PORT_REQUIRED": 29}
if counts != expected:
    raise SystemExit(f"Patch compatibility changed unexpectedly: {counts}; expected {expected}")
if counts.get("MISSING", 0):
    raise SystemExit("One or more Android reference patches are missing")
PY
