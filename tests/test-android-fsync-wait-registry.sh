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
    ("__sync_fetch_and_add( &semaphore->count, 1 );",
     "futex_wake( &semaphore->count, INT_MAX, obj->shm_idx );"),
    ("__atomic_store_n( &event->signaled, 1, __ATOMIC_SEQ_CST );",
     "futex_wake( &event->signaled, INT_MAX, obj->shm_idx );"),
):
    if restored not in source or wake not in source:
        raise SystemExit("wait-all rollback patch is missing a restored-resource wake")
for required in (
    "while ((current = __atomic_load_n( &mutex->tid, __ATOMIC_SEQ_CST )) && current != ~0)",
    "unsigned char mutex_rollback[MAXIMUM_WAIT_OBJECTS] = {0};",
    "mutex_rollback[i] = 0;",
    "mutex_rollback[i] = (tid == ~0) ? 2 : 1;",
    "if (mutex_rollback[i])",
    "int restored_tid = mutex_rollback[i] == 2 ? ~0 : 0;",
    "futex_wake( &mutex->tid, INT_MAX, obj->shm_idx );",
):
    if required not in source:
        raise SystemExit("wait-all mutex rollback patch is missing ownership preservation: " + required)
print("Android FSYNC wait-all rollback source wiring: PASS")
PY

python3 - "$ROOT/android-fsync-waitv.h" <<'PY'
import pathlib
import sys

header = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
start = header.find("static inline int wine_fsync_waitv_fallback_active(")
end = header.find("\n}", start)
if start < 0 or end < 0:
    raise SystemExit("fallback active helper not found")
body = header[start:end + 2]
if "wine_fsync_waitv_thread_dead" in body or "syscall(" in body:
    raise SystemExit("fallback notification hot path must not perform owner-liveness syscalls")
if "fallback_used[word]" not in body:
    raise SystemExit("fallback notification hot path must inspect the published bitmap")
print("Android FSYNC fallback notifier hot-path check: PASS")
PY

python3 - "$ROOT/android-fsync-waitv.h" <<'PY'
import pathlib
import sys

header = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
fallback = header[header.index("static inline int wine_fsync_waitv_fallback_register("):
                  header.index("static inline void wine_fsync_waitv_fallback_unregister(")]
if fallback.index("fallback_used[index >> 6]") > fallback.index("fallback_words_seen"):
    raise SystemExit("fallback summary must be published after its bitmap bit")
wait = header[header.index("static inline int wine_fsync_waitv_wait("):]
if wait.index("buckets[bucket].slots[word]") > wait.index("buckets[bucket].words_seen"):
    raise SystemExit("bucket summary must be published after its slot bit")
print("Android FSYNC bitmap-summary publication ordering: PASS")
PY
