#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CC="${CC:-cc}"
"$CC" -std=c11 -O2 -Wall -Wextra -Werror -pthread \
  "$ROOT/tests/test-android-fsync-futex-waitv.c" -o "$TMP/fsync-waitv-test"
"$TMP/fsync-waitv-test"
