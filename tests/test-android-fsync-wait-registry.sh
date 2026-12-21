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

cc -std=c11 -O2 -Wall -Wextra -Werror -pthread \
  "$ROOT/tests/test-android-fsync-wait-all-rollback.c" -o "$TMP/wait-all-rollback-test"
timeout 10s "$TMP/wait-all-rollback-test"

python3 - "$ROOT/scripts/port-android-fsync-wait-registry.sh" <<'PY'
import pathlib
import sys

source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
for restored, wake in (
    ("__atomic_store_n( &mutex->tid, 0, __ATOMIC_SEQ_CST );",
     "futex_wake( &mutex->tid, INT_MAX, obj->shm_idx );"),
    ("__sync_fetch_and_add( &semaphore->count, 1 );",
     "futex_wake( &semaphore->count, INT_MAX, obj->shm_idx );"),
    ("__atomic_store_n( &event->signaled, 1, __ATOMIC_SEQ_CST );",
     "futex_wake( &event->signaled, INT_MAX, obj->shm_idx );"),
):
    if restored not in source or wake not in source:
        raise SystemExit("wait-all rollback patch is missing a restored-resource wake")
print("Android FSYNC wait-all rollback source wiring: PASS")
PY
