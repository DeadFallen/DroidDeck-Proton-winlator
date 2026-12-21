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
  "$ROOT/tests/test-android-fsync-wait-registry-stress.c" -o "$TMP/stress-test"
timeout 60s "$TMP/stress-test"

cc -std=c11 -O2 -Wall -Wextra -Werror -pthread \
  "$ROOT/tests/test-android-fsync-waitv-lifecycle.c" -o "$TMP/lifecycle-test"
timeout 30s "$TMP/lifecycle-test"
