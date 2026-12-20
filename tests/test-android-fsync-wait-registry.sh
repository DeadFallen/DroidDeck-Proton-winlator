#!/usr/bin/env bash
set -euo pipefail

# Standalone CI check; does not build Proton or package a WCP.

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$(mktemp)"
trap 'rm -f "$BIN"' EXIT

cc -std=c11 -O2 -Wall -Wextra -Werror -pthread \
  "$ROOT/tests/android-fsync-wait-registry-prototype.c" -o "$BIN"
timeout 15s "$BIN"
