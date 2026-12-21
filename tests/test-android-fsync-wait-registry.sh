#!/usr/bin/env bash
set -euo pipefail

# Standalone CI check; does not build Proton or package a WCP.
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cc -std=c11 -O2 -Wall -Wextra -Werror -pthread \
  "$ROOT/tests/android-fsync-wait-registry-prototype.c" -o "$TMP/prototype"
timeout 15s "$TMP/prototype"

cc -std=c11 -O2 -Wall -Wextra -Werror -pthread \
  "$ROOT/tests/test-android-fsync-wait-registry-header.c" -o "$TMP/header-test"
timeout 15s "$TMP/header-test"

cc -std=c11 -O2 -Wall -Wextra -Werror -pthread \
  "$ROOT/tests/test-android-fsync-wait-registry-owner-recovery.c" -o "$TMP/owner-recovery-test"
timeout 15s "$TMP/owner-recovery-test"
