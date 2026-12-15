#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WINE_DIR="$ROOT/wine"
REFERENCE="$ROOT/android-reference"
PATCH_SCRIPT="$REFERENCE/build-scripts/build-step-apply-patches.sh"
EXPECTED_WINE_COMMIT="23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8"
WORKTREE="${RUNNER_TEMP:-/tmp}/wine-android-patch-audit"

[[ -d "$WINE_DIR/.git" || -f "$WINE_DIR/.git" ]] || { echo "Wine submodule is missing" >&2; exit 2; }
[[ -f "$PATCH_SCRIPT" ]] || { echo "Android reference patch list is missing" >&2; exit 2; }

actual="$(git -C "$WINE_DIR" rev-parse HEAD)"
[[ "$actual" == "$EXPECTED_WINE_COMMIT" ]] || {
  echo "Unexpected Wine source: $actual (expected $EXPECTED_WINE_COMMIT)" >&2
  exit 2
}

git -C "$WINE_DIR" worktree add --detach "$WORKTREE" "$EXPECTED_WINE_COMMIT"
cleanup() { git -C "$WINE_DIR" worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true; }
trap cleanup EXIT

python3 - "$PATCH_SCRIPT" "$REFERENCE/android/patches" "$WORKTREE" "$ROOT/android-patch-audit.txt" <<'PY'
import pathlib, re, subprocess, sys

script, patch_dir, worktree, report_path = map(pathlib.Path, sys.argv[1:])
names = re.findall(r'"([^"]+\\.patch)"', script.read_text(encoding="utf-8"))
if not names:
    raise SystemExit("No patch list found in Android reference script")

rows = []
for name in names:
    patch = patch_dir / name
    if not patch.is_file():
        rows.append((name, "MISSING"))
        continue
    normal = subprocess.run(
        ["git", "-C", str(worktree), "apply", "--check", str(patch)],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    if normal.returncode == 0:
        subprocess.run(["git", "-C", str(worktree), "apply", str(patch)], check=True)
        rows.append((name, "CLEAN"))
        continue
    threeway = subprocess.run(
        ["git", "-C", str(worktree), "apply", "--3way", "--check", str(patch)],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    if threeway.returncode == 0:
        applied = subprocess.run(
            ["git", "-C", str(worktree), "apply", "--3way", str(patch)],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )
        rows.append((name, "THREE_WAY" if applied.returncode == 0 else "CONFLICT"))
    else:
        rows.append((name, "CONFLICT"))

lines = [
    "Android patch compatibility audit",
    "Target Wine commit: 23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8",
    f"Reference patch count: {len(names)}",
    "",
]
for name, status in rows:
    lines.append(f"{status:12} {name}")
counts = {}
for _, status in rows:
    counts[status] = counts.get(status, 0) + 1
lines += ["", "Summary: " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items()))]
report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
print("\n".join(lines))
PY
