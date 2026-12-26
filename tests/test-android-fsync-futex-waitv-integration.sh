#!/usr/bin/env bash
set -euo pipefail

DEFAULT_WINE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../wine" && pwd)"
case "${1:-}" in
  layout|registry|hooks|hooks-server|hooks-ntdll|wiring|no-drm|compile|all)
    CHECK="${1:-all}"
    WINE="${2:-$DEFAULT_WINE}"
    ;;
  *)
    # Backward compatibility: a lone argument is the Wine source path.
    CHECK=all
    WINE="${1:-$DEFAULT_WINE}"
    ;;
esac
SERVER="$WINE/server/fsync.c"
NTDLL="$WINE/dlls/ntdll/unix/fsync.c"
SERVER_INPROC="$WINE/server/inproc_sync.c"
SERVER_THREAD="$WINE/server/thread.c"
NTDLL_SYNC="$WINE/dlls/ntdll/unix/sync.c"
PRIVATE="$WINE/dlls/ntdll/unix/unix_private.h"
HEADER="$WINE/android/fsync_waitv.h"

for file in "$SERVER" "$NTDLL" "$SERVER_INPROC" "$SERVER_THREAD" "$NTDLL_SYNC" "$PRIVATE" "$HEADER"; do
  [[ -f "$file" ]] || { echo "missing FSYNC integration file: $file" >&2; exit 2; }
done

check_layout() {
  grep -Fq 'shm_idx_free_map[0] &= ~(uint64_t)1' "$SERVER"
  grep -Fq 'int shm_idx = 0;' "$SERVER"
  grep -Fq "couldn't expand shm_addrs array" "$SERVER"
  grep -Fq 'addr == MAP_FAILED' "$SERVER"
  grep -Fq 'addr == MAP_FAILED' "$NTDLL"
  ! grep -Fq 'addr == (void *)-1' "$SERVER" "$NTDLL"
  echo "PASS: FSYNC shared-memory layout and mmap safety"
}

check_registry() {
  local file pattern
  for pair in \
    "$SERVER|wine_fsync_waitv_registry_init" \
    "$SERVER|waitv_shm_name" \
    "$NTDLL|waitv_registry = mmap( NULL, sizeof(*waitv_registry)" \
    "$NTDLL|waitv_shm_name" \
    "$NTDLL|wine_fsync_waitv_wait" \
    "$SERVER|wine_fsync_waitv_wake" \
    "$NTDLL|wine_fsync_waitv_wake" \
    "$NTDLL|unsigned int shm_idx;" \
    "$NTDLL|wait_keys[MAXIMUM_WAIT_OBJECTS + 1]" \
    "$NTDLL|obj->shm_idx" \
    "$NTDLL|futex_wait_multiple( futexes, waitcount, wait_keys," \
    "$NTDLL|wine_fsync_waitv_fallback_register" \
    "$NTDLL|wine_fsync_waitv_fallback_unregister" \
    "$NTDLL_SYNC|fd = reply->fsync_shm_idx" \
    "$WINE/../android-patch-application.txt|Android FSYNC: upstream shared-futex emulation"; do
    file="${pair%%|*}"
    pattern="${pair#*|}"
    grep -Fq "$pattern" "$file" || { echo "missing registry integration marker '$pattern' in $file" >&2; exit 1; }
  done
  python3 - "$SERVER" "$NTDLL" <<'PY'
import pathlib
import re
import sys

server = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
ntdll = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")

def body(source, signature):
    start = source.find(signature)
    if start < 0:
        raise SystemExit("missing function: " + signature)
    brace = source.find("{", start)
    if brace < 0:
        raise SystemExit("missing body: " + signature)
    depth = 0
    for pos in range(brace, len(source)):
        if source[pos] == "{":
            depth += 1
        elif source[pos] == "}":
            depth -= 1
            if depth == 0:
                return source[brace:pos + 1]
    raise SystemExit("unterminated function: " + signature)

cleanup = body(server, "static void shm_cleanup(void)")
for token in ("munmap( waitv_registry", "close( waitv_shm_fd )",
              "shm_unlink( waitv_shm_name )"):
    if token not in cleanup:
        raise SystemExit("server registry cleanup missing: " + token)
if "atexit( shm_cleanup );" not in server:
    raise SystemExit("server registry cleanup is not registered at exit")

# The server must publish a fully initialized companion mapping before it
# registers normal-exit cleanup. This does not claim crash/SIGKILL recovery.
server_init = body(server, "void fsync_init(void)")
for token in ("shm_open( waitv_shm_name", "ftruncate( waitv_shm_fd",
              "waitv_registry = mmap", "wine_fsync_waitv_registry_init( waitv_registry )"):
    if token not in server_init:
        raise SystemExit("server wait registry initialization missing: " + token)
if server_init.index("wine_fsync_waitv_registry_init( waitv_registry )") > server_init.index("atexit( shm_cleanup );"):
    raise SystemExit("server registers cleanup before registry initialization")

cleanup_order = [cleanup.index(token) for token in
                 ("munmap( waitv_registry", "close( waitv_shm_fd )",
                  "shm_unlink( waitv_shm_name )")]
if cleanup_order != sorted(cleanup_order):
    raise SystemExit("server registry cleanup order is unsafe")

init = body(ntdll, "void fsync_init( DWORD pid )")
for token in ("shm_open( waitv_shm_name, O_RDWR, 0600 )",
              "fstat( waitv_shm_fd", "st.st_size != sizeof(*waitv_registry)",
              "waitv_registry = mmap( NULL, sizeof(*waitv_registry)",
              "wine_fsync_waitv_registry_valid( waitv_registry )"):
    if token not in init:
        raise SystemExit("ntdll registry attachment missing: " + token)

# Verify the actual server signaler functions, rather than regex-matching
# arbitrary text around the notifier name. Both paths must wake all keyed
# waiters and carry the object's stable shared-memory index.
def server_function(signature):
    start = server.find(signature)
    if start < 0:
        raise SystemExit("missing server signaler: " + signature)
    brace = server.find("{", start)
    depth = 0
    for pos in range(brace, len(server)):
        if server[pos] == "{":
            depth += 1
        elif server[pos] == "}":
            depth -= 1
            if depth == 0:
                return server[brace:pos + 1]
    raise SystemExit("unterminated server signaler: " + signature)

for signature in ("void fsync_set_event(", "void fsync_abandon_mutex("):
    signaler = server_function(signature)
    if "android_fsync_notify_waiters( shm_idx, INT_MAX );" not in signaler:
        raise SystemExit("server signaler must notify keyed waiters with INT_MAX: " + signature)

# All object futex wake callsites in ntdll must carry the stable shared index.
object_wakes = re.findall(
    r"futex_wake\s*\(\s*&(?:semaphore->count|event->signaled|mutex->tid)\s*,[^;]*\);",
    ntdll)
if not object_wakes or ntdll.count("futex_wake( &semaphore->count, INT_MAX, obj.shm_idx );") != 1:
    raise SystemExit("semaphore wake is not keyed or missing")
for expr in object_wakes:
    # Direct object signal paths use obj.shm_idx; wait-all rollback is inside
    # the indexed loop and correctly uses obj->shm_idx.
    if not re.search(r"obj(?:\.|->)shm_idx", expr):
        raise SystemExit("ntdll object wake is missing its stable shared-memory key")
print("PASS: server registry cleanup, ntdll mapping, and keyed wake capacity")
PY
  grep -Fq 'wine_fsync_waitv_fallback_active( waitv_registry )' "$NTDLL" || {
    echo "missing dead-owner-aware ntdll fallback notification check" >&2; exit 1;
  }
  grep -Fq 'wine_fsync_waitv_fallback_active( waitv_registry )' "$SERVER" || {
    echo "missing dead-owner-aware wineserver fallback notification check" >&2; exit 1;
  }
  grep -Fq 'fallback_overflow' "$WINE/android/fsync_waitv.h" || {
    echo "missing bounded fallback overflow mode" >&2; exit 1;
  }
  echo "PASS: selective waiter registry lifecycle, object keys, and recoverable fallback tracking"
}

check_hooks_server() {
  local count
  count="$(grep -c 'android_fsync_notify_waiters' "$SERVER" || true)"
  [[ "$count" -ge 3 ]] || { echo "server notifier definition/call count: $count" >&2; exit 1; }
  python3 - "$SERVER" <<'PY'
import pathlib
import sys

source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")

def function_body(signature):
    start = source.find(signature)
    if start < 0:
        raise SystemExit("missing server function: " + signature)
    brace = source.find("{", start)
    if brace < 0:
        raise SystemExit("missing function body: " + signature)
    depth = 0
    for pos in range(brace, len(source)):
        if source[pos] == "{":
            depth += 1
        elif source[pos] == "}":
            depth -= 1
            if depth == 0:
                return source[brace:pos + 1]
    raise SystemExit("unterminated function: " + signature)

hook = "android_fsync_notify_waiters( shm_idx, INT_MAX );"
for signature in ("void fsync_set_event(", "void fsync_abandon_mutex("):
    if hook not in function_body(signature):
        raise SystemExit("missing object-keyed notifier in " + signature)
print("PASS: event and abandoned-mutex functions notify by their shared FSYNC index")
PY
  echo "PASS: wineserver event and abandoned-mutex notifier hooks"
}

check_hooks_ntdll() {
  grep -A8 -F 'static inline int futex_wake(' "$NTDLL" | grep -Fq 'android_fsync_notify_waiters( shm_idx, val );'
  grep -Fq 'futex_wake( &semaphore->count, INT_MAX, obj.shm_idx );' "$NTDLL"
  grep -Fq 'futex_wake( &event->signaled, INT_MAX, obj.shm_idx );' "$NTDLL"
  grep -Fq 'futex_wake( &mutex->tid, INT_MAX, obj.shm_idx );' "$NTDLL"
  echo "PASS: ntdll object-specific wake hooks"
}

check_wiring() {
  python3 - "$NTDLL" "$WINE/dlls/ntdll/unix/sync.c" <<'PY'
import pathlib
import re
import sys

source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
sync_source = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
def calls(name):
    return [m.start() for m in re.finditer(r"(?<![A-Za-z0-9_])" + re.escape(name) + r"\s*\(", source)]

if len(calls("futex_wait_multiple")) != 4:
    raise SystemExit("ntdll futex_wait_multiple declaration/call-site count mismatch")
if len(calls("futex_wake")) != 8:
    raise SystemExit("ntdll futex_wake declaration/call-site count mismatch")
if len(calls("do_single_wait")) != 3:
    raise SystemExit("ntdll do_single_wait declaration/call-site count mismatch")

def function_body(signature):
    start = source.find(signature)
    if start < 0:
        raise SystemExit("missing function: " + signature)
    brace = source.find("{", start)
    depth = 0
    for pos in range(brace, len(source)):
        if source[pos] == "{":
            depth += 1
        elif source[pos] == "}":
            depth -= 1
            if depth == 0:
                return source[brace:pos + 1]
    raise SystemExit("unterminated function: " + signature)

wait_body = function_body("NTSTATUS fsync_wait_objects(")
rollback = wait_body.split("tooslow:", 1)[1] if "tooslow:" in wait_body else ""
for restored, wake in (
    ("__sync_fetch_and_add( &semaphore->count, 1 );",
     "futex_wake( &semaphore->count, INT_MAX, obj->shm_idx );"),
    ("__atomic_store_n( &event->signaled, 1, __ATOMIC_SEQ_CST );",
     "futex_wake( &event->signaled, INT_MAX, obj->shm_idx );"),
):
    if restored not in rollback or wake not in rollback or rollback.index(restored) > rollback.index(wake):
        raise SystemExit("wait-all rollback must wake waiters after restoring each resource")
for required in (
    "if (alertable && __atomic_load_n( ntdll_get_thread_data()->fsync_apc_futex, __ATOMIC_SEQ_CST ))",
    "goto userapc;",
    "while ((current = __atomic_load_n( &mutex->tid, __ATOMIC_SEQ_CST )) && current != ~0)",
    "unsigned char mutex_rollback[MAXIMUM_WAIT_OBJECTS] = {0};",
    "mutex_rollback[i] = 0;",
    "mutex_rollback[i] = (tid == ~0) ? 2 : 1;",
    "if (mutex_rollback[i])",
    "int restored_tid = mutex_rollback[i] == 2 ? ~0 : 0;",
    "__atomic_store_n( &mutex->tid, restored_tid, __ATOMIC_SEQ_CST );",
    "futex_wake( &mutex->tid, INT_MAX, obj->shm_idx );",
):
    if required not in wait_body:
        raise SystemExit("wait-all mutex rollback loses prior ownership state: " + required)
mixed = re.search(r"if\s*\(has_fsync && has_server\)\s*\{(.*?)\}\s*else if", wait_body, re.S)
if not mixed or "put_objects( objs, count );" not in mixed.group(1) or "return STATUS_NOT_IMPLEMENTED;" not in mixed.group(1):
    raise SystemExit("mixed FSYNC/server waits must release FSYNC refs and fall back to wineserver")
if wait_body.index("if (alertable && __atomic_load_n( ntdll_get_thread_data()->fsync_apc_futex") > wait_body.index("/* Yep, still signaled. Now quick, grab everything. */"):
    raise SystemExit("wait-all must check a pending APC before consuming resources")
if "if ((ret = inproc_wait( count, handles, type, alertable, timeout )) != STATUS_NOT_IMPLEMENTED)" not in sync_source or "ret = server_wait(" not in sync_source:
    raise SystemExit("sync.c must route STATUS_NOT_IMPLEMENTED waits to wineserver")

for required in (
    "obj->shm_idx = cache.shm_idx;",
    "obj->shm_idx = shm_idx;",
    "wait_keys[i] = obj->type && obj->shm_idx ? obj->shm_idx : WINE_FSYNC_WAITV_NO_KEY;",
    "futex_wait_multiple( futexes, waitcount, wait_keys,",
    "wait_keys[i] = WINE_FSYNC_WAITV_NO_KEY;",
    "keys[1] = WINE_FSYNC_WAITV_NO_KEY;",
    "do_single_wait( &mutex->tid, current, obj->shm_idx,",
    "do_single_wait( &event->signaled, 0, obj->shm_idx,",
):
    if required not in source:
        raise SystemExit("missing ntdll FSYNC key propagation: " + required)
print("PASS: all ntdll wait/wake call sites carry the expected FSYNC object keys")

# Object indices used as registry keys must remain allocated for the entire
# wait. get_object_for_wait obtains a reference, and put_objects releases it
# only after the wait helper has returned.
get_wait = function_body("static NTSTATUS get_object_for_wait(")
get_obj = function_body("static NTSTATUS get_object(")
get_cached = function_body("static BOOL get_cached_object(")
put_wait = function_body("static void put_objects(")
put_one = function_body("static void put_object_from_wait(")
put_ref = function_body("static void put_object(")
wait_body = function_body("NTSTATUS fsync_wait_objects(")
if "get_object( handle, obj )" not in get_wait:
    raise SystemExit("wait object lookup must acquire the FSYNC object reference")
if "grab_object( obj );" not in get_cached or "get_fsync_idx server request increments shared mem refcount" not in get_obj:
    raise SystemExit("cached and uncached FSYNC lookups must retain a shared object reference")
if "put_object_from_wait( &objs[i] )" not in put_wait:
    raise SystemExit("wait completion must release each retained FSYNC object reference")
if "put_object( obj );" not in put_one:
    raise SystemExit("wait completion must release its retained object reference")
if "__atomic_sub_fetch( &shm[2], 1, __ATOMIC_SEQ_CST )" not in put_ref or "fsync_free_shm_idx" not in put_ref:
    raise SystemExit("shared object release must decrement or free the shared index")
if "get_object_for_wait( handles[i], &objs[i], &prev_pids[i] )" not in wait_body:
    raise SystemExit("FSYNC wait must acquire object references before using shared-index keys")
wait_call = wait_body.find("futex_wait_multiple( futexes, waitcount, wait_keys,")
release_call = wait_body.find("put_objects( objs, count );", wait_call)
if wait_call < 0 or release_call < wait_call:
    raise SystemExit("wait-any must retain object references until after the keyed wait returns")
if "do_single_wait( &mutex->tid, current, obj->shm_idx," not in wait_body or "do_single_wait( &event->signaled, 0, obj->shm_idx," not in wait_body:
    raise SystemExit("wait-all sequential waits must use keys from retained object references")
print("PASS: FSYNC object references pin shared-index keys through wait completion")
PY
}

check_probe() {
  python3 - "$SERVER" "$NTDLL" <<'PY'
import pathlib
import sys

server = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
ntdll = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")

def body(source, signature):
    start = source.find(signature)
    if start < 0:
        raise SystemExit("missing function: " + signature)
    brace = source.find("{", start)
    depth = 0
    for pos in range(brace, len(source)):
        if source[pos] == "{":
            depth += 1
        elif source[pos] == "}":
            depth -= 1
            if depth == 0:
                return source[brace:pos + 1]
    raise SystemExit("unterminated function: " + signature)

support = body(server, "int fsync_check_support(void)")
for token in ("#ifdef __ANDROID__", "FUTEX_WAIT_BITSET", "FUTEX_BITSET_MATCH_ANY",
              "saved_errno == EAGAIN", "FUTEX_WAIT_BITSET probe passed",
              "FUTEX_WAIT_BITSET probe failed"):
    if token not in support:
        raise SystemExit("Android FSYNC probe missing expected check: " + token)
if "__NR_futex_waitv" in support.split("#elif defined(__linux__)", 1)[0]:
    raise SystemExit("Android FSYNC support check still probes futex_waitv")

init = body(ntdll, "void fsync_init( DWORD pid )")
probe = init.find("syscall( __NR_futex_waitv")
if probe < 0:
    raise SystemExit("expected non-Android futex_waitv probe missing")
guard = init.rfind("#ifndef __ANDROID__", 0, probe)
close = init.find("#endif", probe)
if guard < 0 or close < 0:
    raise SystemExit("ntdll futex_waitv probe is not excluded on Android")
print("PASS: Android FSYNC checks the ordinary futex operation used by its waiter")
PY
  echo "PASS: Android server/ntdll FSYNC capability probes"
}

check_no_drm() {
  if grep -R -nE 'drmsync_|DRMSYNC_IOCTL|fsync_drm_export_fd|fsync_import_drm_fd|fsync_destroy_drm_handle|fsync_apc_drm_handle' \
      "$WINE/server" "$WINE/dlls/ntdll"; then
    echo "unexpected DRM syncobj dependency remains in Android FSYNC path" >&2
    exit 1
  fi
  echo "PASS: no DRM syncobj dependencies"
}

check_compile_helper() {
  python3 - "$NTDLL" "$WINE/android" <<'PY'
import pathlib
import subprocess
import sys
import tempfile

source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
start = source.find("#ifdef __ANDROID__\nstatic int android_futex_wait_multiple_sequence")
if start < 0:
    raise SystemExit("could not locate Android selective wait helper block")
end = source.find("\n#endif", start)
if end < 0:
    raise SystemExit("could not locate end of Android selective wait helper block")
helper = source[start:end + len("\n#endif")]

harness = r"""
#define _GNU_SOURCE
#define __ANDROID__ 1
#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#ifndef FUTEX_32
#define FUTEX_32 2
#endif
static volatile uint32_t sequence_hook_target;
static volatile uint32_t sequence_hook_seen;
static volatile uint32_t sequence_hook_release;
static void test_sequence_hook(unsigned int stage);
#define WINE_FSYNC_WAITV_TEST_HOOK(stage) test_sequence_hook(stage)
#include "fsync_waitv.h"
static void test_sequence_hook(unsigned int stage)
{
    if (stage != __atomic_load_n(&sequence_hook_target, __ATOMIC_ACQUIRE)) return;
    __atomic_store_n(&sequence_hook_seen, 1, __ATOMIC_RELEASE);
    while (!__atomic_load_n(&sequence_hook_release, __ATOMIC_ACQUIRE)) usleep(1000);
}
struct wine_futex_waitv { uint64_t val; uint64_t uaddr; uint32_t flags; uint32_t __reserved; };
#define futex_waitv wine_futex_waitv
#define u64_to_ptr(value) ((void *)(uintptr_t)(value))
struct timespec64 { long long tv_sec; long long tv_nsec; };
static struct wine_fsync_waitv_registry registry_storage;
static struct wine_fsync_waitv_registry *waitv_registry = &registry_storage;
static uint32_t sequence_word;
static uint32_t object_word;
static uint32_t apc_word;
static uint32_t mutex_word;
static uint32_t second_word;
static void *get_shm(unsigned int index) { (void)index; return &sequence_word; }
""" + helper + r"""
static int sequence_wait_result = -99;
static int sequence_wait_error;
static int fallback_timeout_result = -99;
static int fallback_timeout_error;
static volatile sig_atomic_t fallback_signal_seen;
static int fallback_eintr_result = -99;
static int fallback_eintr_error;
static void fallback_test_signal_handler(int signal_number)
{
    (void)signal_number;
    fallback_signal_seen = 1;
}
static void *fallback_eintr_waiter(void *unused)
{
    struct wine_futex_waitv futexes[2] = {
        { .val = 0, .uaddr = (uintptr_t)&object_word, .flags = FUTEX_32 },
        { .val = 0, .uaddr = (uintptr_t)&apc_word, .flags = FUTEX_32 }
    };
    uint32_t keys[2] = { WINE_FSYNC_WAITV_NO_KEY, WINE_FSYNC_WAITV_NO_KEY };
    (void)unused;
    {
        int result = android_futex_wait_multiple(futexes, 2, keys, NULL, CLOCK_MONOTONIC);
        int error = errno;
        __atomic_store_n(&fallback_eintr_error, error, __ATOMIC_RELEASE);
        __atomic_store_n(&fallback_eintr_result, result, __ATOMIC_RELEASE);
    }
    return NULL;
}
static void *fallback_timeout_waiter(void *unused)
{
    struct wine_futex_waitv futexes[2] = {
        { .val = 0, .uaddr = (uintptr_t)&object_word, .flags = FUTEX_32 },
        { .val = 0, .uaddr = (uintptr_t)&apc_word, .flags = FUTEX_32 }
    };
    uint32_t keys[2] = { WINE_FSYNC_WAITV_NO_KEY, WINE_FSYNC_WAITV_NO_KEY };
    struct timespec now;
    struct timespec64 deadline;
    (void)unused;
    clock_gettime(CLOCK_MONOTONIC, &now);
    deadline.tv_sec = now.tv_sec;
    deadline.tv_nsec = now.tv_nsec + 100000000;
    if (deadline.tv_nsec >= 1000000000)
    {
        ++deadline.tv_sec;
        deadline.tv_nsec -= 1000000000;
    }
    fallback_timeout_result = android_futex_wait_multiple(futexes, 2, keys, &deadline, CLOCK_MONOTONIC);
    fallback_timeout_error = errno;
    return NULL;
}
static void *sequence_fallback_waiter(void *unused)
{
    struct wine_futex_waitv futexes[2] = {
        { .val = 0, .uaddr = (uintptr_t)&object_word, .flags = FUTEX_32 },
        { .val = 0, .uaddr = (uintptr_t)&apc_word, .flags = FUTEX_32 }
    };
    uint32_t keys[2] = { WINE_FSYNC_WAITV_NO_KEY, WINE_FSYNC_WAITV_NO_KEY };
    (void)unused;
    sequence_wait_result = android_futex_wait_multiple(futexes, 2, keys, NULL, CLOCK_MONOTONIC);
    sequence_wait_error = errno;
    return NULL;
}
static void wait_for_sequence_hook(void)
{
    unsigned int attempt;
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (__atomic_load_n(&sequence_hook_seen, __ATOMIC_ACQUIRE)) return;
        usleep(1000);
    }
    fprintf(stderr, "FAIL: timed out waiting for sequence race hook\\n");
    exit(30);
}
static void run_sequence_fallback_races(void)
{
    pthread_t thread;

    /* Notification after fallback registration but before sequence snapshot. */
    wine_fsync_waitv_registry_init(waitv_registry);
    sequence_word = object_word = apc_word = 0;
    sequence_wait_result = -99;
    __atomic_store_n(&sequence_hook_target, WINE_FSYNC_WAITV_TEST_FALLBACK_PUBLISHED, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_seen, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_release, 0, __ATOMIC_RELEASE);
    if (pthread_create(&thread, NULL, sequence_fallback_waiter, NULL)) exit(31);
    wait_for_sequence_hook();
    __atomic_store_n(&object_word, 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(31, INT_MAX);
    __atomic_store_n(&sequence_hook_release, 1, __ATOMIC_RELEASE);
    if (pthread_join(thread, NULL) || sequence_wait_result != 0) exit(32);
    puts("PASS: sequence fallback catches notification before sequence snapshot");

    /* Notification after sequence snapshot but before the object-state recheck. */
    wine_fsync_waitv_registry_init(waitv_registry);
    sequence_word = object_word = apc_word = 0;
    sequence_wait_result = -99;
    __atomic_store_n(&sequence_hook_target, WINE_FSYNC_WAITV_TEST_SEQUENCE_SNAPSHOT, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_seen, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_release, 0, __ATOMIC_RELEASE);
    if (pthread_create(&thread, NULL, sequence_fallback_waiter, NULL)) exit(33);
    wait_for_sequence_hook();
    __atomic_store_n(&object_word, 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(31, INT_MAX);
    __atomic_store_n(&sequence_hook_release, 1, __ATOMIC_RELEASE);
    if (pthread_join(thread, NULL) || sequence_wait_result != 0) exit(34);
    puts("PASS: sequence fallback catches notification after snapshot during state recheck");

    /* Notification after state recheck but before FUTEX_WAIT_BITSET. The old
     * expected sequence must make the real futex syscall return EAGAIN. */
    wine_fsync_waitv_registry_init(waitv_registry);
    sequence_word = object_word = apc_word = 0;
    sequence_wait_result = -99;
    __atomic_store_n(&sequence_hook_target, WINE_FSYNC_WAITV_TEST_SEQUENCE_BEFORE_WAIT, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_seen, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_release, 0, __ATOMIC_RELEASE);
    if (pthread_create(&thread, NULL, sequence_fallback_waiter, NULL)) exit(35);
    wait_for_sequence_hook();
    __atomic_store_n(&object_word, 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(31, INT_MAX);
    __atomic_store_n(&sequence_hook_release, 1, __ATOMIC_RELEASE);
    if (pthread_join(thread, NULL) || sequence_wait_result != 0) exit(36);
    puts("PASS: sequence fallback closes snapshot-to-futex lost-wake window");
    __atomic_store_n(&sequence_hook_target, 0, __ATOMIC_RELEASE);
}
static int wait_result = -99;
static int wait_error;
static int mutex_result = -99;
static uint32_t wait_all_words[2];
static int wait_all_stage;
static int wait_all_result = -99;
static int wait_all_error;
static void *abandoned_mutex_waiter(void *unused)
{
    struct wine_futex_waitv futexes[2] = {
        { .val = 123, .uaddr = (uintptr_t)&mutex_word, .flags = FUTEX_32 },
        { .val = 0, .uaddr = (uintptr_t)&second_word, .flags = FUTEX_32 }
    };
    uint32_t keys[2] = { 11, 12 };
    (void)unused;
    mutex_result = android_futex_wait_multiple(futexes, 2, keys, NULL, CLOCK_MONOTONIC);
    return NULL;
}
static void *waiter(void *unused)
{
    struct wine_futex_waitv futexes[2] = {
        { .val = 0, .uaddr = (uintptr_t)&object_word, .flags = FUTEX_32 },
        { .val = 0, .uaddr = (uintptr_t)&apc_word, .flags = FUTEX_32 }
    };
    uint32_t keys[2] = { 7, WINE_FSYNC_WAITV_NO_KEY };
    (void)unused;
    wait_result = android_futex_wait_multiple(futexes, 2, keys, NULL, CLOCK_MONOTONIC);
    wait_error = errno;
    return NULL;
}
static void *wait_all_sequential_waiter(void *unused)
{
    unsigned int i;
    (void)unused;
    for (i = 0; i < 2; ++i)
    {
        struct wine_futex_waitv futex = {
            .val = 0, .uaddr = (uintptr_t)&wait_all_words[i], .flags = FUTEX_32
        };
        uint32_t key = 13 + i;
        if (!i) __atomic_store_n(&wait_all_stage, 1, __ATOMIC_RELEASE);
        else __atomic_store_n(&wait_all_stage, 2, __ATOMIC_RELEASE);
        while (!__atomic_load_n(&wait_all_words[i], __ATOMIC_SEQ_CST))
        {
            int ret = android_futex_wait_multiple(&futex, 1, &key, NULL, CLOCK_MONOTONIC);
            if (ret == -1 && errno != EAGAIN && errno != EINTR)
            {
                wait_all_error = errno;
                wait_all_result = -1;
                return NULL;
            }
        }
    }
    wait_all_result = 0;
    return NULL;
}
static void signal_wait_all_object(unsigned int index)
{
    __atomic_store_n(&wait_all_words[index], 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(13 + index, INT_MAX);
    syscall(SYS_futex, &wait_all_words[index], FUTEX_WAKE, INT_MAX, NULL, NULL, 0);
}
int main(void)
{
    pthread_t thread;
    unsigned int attempt;
    wine_fsync_waitv_registry_init(waitv_registry);
    run_sequence_fallback_races();

    /* Model fsync_abandon_mutex(): owner tid becomes the abandoned sentinel. */
    mutex_word = 123;
    second_word = 0;
    if (pthread_create(&thread, NULL, abandoned_mutex_waiter, NULL)) return 2;
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (__atomic_load_n(&waitv_registry->used[0], __ATOMIC_ACQUIRE)) break;
        usleep(1000);
    }
    if (attempt == 3000) return 3;
    __atomic_store_n(&mutex_word, UINT32_MAX, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(11, INT_MAX);
    if (pthread_join(thread, NULL)) return 4;
    if (mutex_result != 0) return 5;
    if (__atomic_load_n(&waitv_registry->used[0], __ATOMIC_ACQUIRE)) return 6;
    puts("PASS: abandoned-mutex sentinel wakes its keyed waiter");

    object_word = 0;
    apc_word = 0;
    if (pthread_create(&thread, NULL, waiter, NULL)) return 7;
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (wine_fsync_waitv_fallback_active(waitv_registry)) break;
        usleep(1000);
    }
    if (attempt == 3000) return 8;
    __atomic_store_n(&apc_word, 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(7, INT_MAX);
    if (pthread_join(thread, NULL)) return 9;
    if (wait_result != 1 || wait_error == ETIMEDOUT) return 10;
    if (wine_fsync_waitv_fallback_active(waitv_registry)) return 11;
    puts("PASS: APC/no-key fallback wakes through shared sequence futex");

    /* Timeout must unregister the fallback owner even when no object is signaled. */
    wine_fsync_waitv_registry_init(waitv_registry);
    object_word = 0;
    apc_word = 0;
    fallback_timeout_result = -99;
    fallback_timeout_error = 0;
    if (pthread_create(&thread, NULL, fallback_timeout_waiter, NULL)) return 17;
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (wine_fsync_waitv_fallback_active(waitv_registry)) break;
        usleep(1000);
    }
    if (attempt == 3000) return 18;
    if (pthread_join(thread, NULL)) return 19;
    if (fallback_timeout_result != -1 || fallback_timeout_error != ETIMEDOUT) return 20;
    if (wine_fsync_waitv_fallback_active(waitv_registry)) return 21;
    puts("PASS: fallback timeout unregisters its owner slot");

    /* A saturated fallback table must retain broad wakeups after registration fails. */
    wine_fsync_waitv_registry_init(waitv_registry);
    {
        uint64_t live_owner = wine_fsync_waitv_owner();
        for (attempt = 0; attempt < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++attempt)
        {
            __atomic_store_n(&waitv_registry->fallback_slots[attempt].owner,
                             live_owner, __ATOMIC_RELEASE);
            __atomic_or_fetch(&waitv_registry->fallback_used[attempt >> 6],
                              1ull << (attempt & 63), __ATOMIC_RELEASE);
        }
        __atomic_store_n(&waitv_registry->fallback_words_seen,
                         (1u << WINE_FSYNC_WAITV_FALLBACK_WORDS) - 1, __ATOMIC_SEQ_CST);
    }
    sequence_word = object_word = apc_word = 0;
    sequence_wait_result = -99;
    __atomic_store_n(&sequence_hook_target, WINE_FSYNC_WAITV_TEST_SEQUENCE_BEFORE_WAIT, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_seen, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&sequence_hook_release, 0, __ATOMIC_RELEASE);
    if (pthread_create(&thread, NULL, sequence_fallback_waiter, NULL)) return 29;
    wait_for_sequence_hook();
    if (!__atomic_load_n(&waitv_registry->fallback_overflow, __ATOMIC_ACQUIRE)) return 30;
    /* Remove every synthetic owner: overflow alone must keep broad wakeups enabled. */
    for (attempt = 0; attempt < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++attempt)
        __atomic_store_n(&waitv_registry->fallback_slots[attempt].owner, 0, __ATOMIC_RELEASE);
    for (attempt = 0; attempt < WINE_FSYNC_WAITV_FALLBACK_WORDS; ++attempt)
        __atomic_store_n(&waitv_registry->fallback_used[attempt], 0, __ATOMIC_RELEASE);
    if (!wine_fsync_waitv_fallback_active(waitv_registry)) return 31;
    __atomic_store_n(&object_word, 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(31, INT_MAX);
    __atomic_store_n(&sequence_hook_release, 1, __ATOMIC_RELEASE);
    if (pthread_join(thread, NULL) || sequence_wait_result != 0) return 32;
    if (!wine_fsync_waitv_fallback_active(waitv_registry)) return 33;
    puts("PASS: saturated fallback overflow remains sticky after all tracked slots clear");
    __atomic_store_n(&sequence_hook_target, 0, __ATOMIC_RELEASE);

    /* A directed signal must interrupt the real fallback futex wait and unregister. */
    {
        struct sigaction action = {0};
        action.sa_handler = fallback_test_signal_handler;
        sigemptyset(&action.sa_mask);
        if (sigaction(SIGUSR1, &action, NULL)) return 22;
        wine_fsync_waitv_registry_init(waitv_registry);
        object_word = 0;
        apc_word = 0;
        fallback_eintr_result = -99;
        fallback_eintr_error = 0;
        fallback_signal_seen = 0;
        if (pthread_create(&thread, NULL, fallback_eintr_waiter, NULL)) return 23;
        for (attempt = 0; attempt < 3000; ++attempt)
        {
            if (wine_fsync_waitv_fallback_active(waitv_registry)) break;
            usleep(1000);
        }
        if (attempt == 3000) return 24;
        for (attempt = 0; attempt < 3000; ++attempt)
        {
            if (__atomic_load_n(&fallback_eintr_result, __ATOMIC_ACQUIRE) != -99) break;
            if (pthread_kill(thread, SIGUSR1)) return 25;
            usleep(1000);
        }
        if (pthread_join(thread, NULL)) return 26;
        if (fallback_eintr_result != -1 || fallback_eintr_error != EINTR) return 27;
        if (!fallback_signal_seen || wine_fsync_waitv_fallback_active(waitv_registry)) return 28;
        puts("PASS: fallback EINTR unregisters its owner slot");
    }

    /*
     * Wine wait-all waits on each object in sequence. A one-entry vector uses
     * the object's futex directly, so the ordinary futex_wake after the
     * registry notification must wake it even though no registry slot exists.
     */
    wait_all_words[0] = wait_all_words[1] = 0;
    wait_all_stage = 0;
    wait_all_result = -99;
    wait_all_error = 0;
    if (pthread_create(&thread, NULL, wait_all_sequential_waiter, NULL)) return 12;
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (__atomic_load_n(&wait_all_stage, __ATOMIC_ACQUIRE) == 1) break;
        usleep(1000);
    }
    if (attempt == 3000) return 13;
    signal_wait_all_object(0);
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (__atomic_load_n(&wait_all_stage, __ATOMIC_ACQUIRE) == 2) break;
        usleep(1000);
    }
    if (attempt == 3000) return 14;
    signal_wait_all_object(1);
    if (pthread_join(thread, NULL)) return 15;
    if (wait_all_result != 0 || wait_all_error) return 16;
    puts("PASS: wait-all sequential single-object futex waits wake in order");
    return 0;
}
"""
with tempfile.TemporaryDirectory() as directory:
    binary = pathlib.Path(directory) / "fsync-fallback-test"
    subprocess.run(
        ["cc", "-x", "c", "-std=c11", "-Wall", "-Wextra", "-Werror",
         "-pthread", "-I", sys.argv[2], "-o", str(binary), "-"],
        input=harness, text=True, check=True
    )
    subprocess.run([str(binary)], check=True)
PY
  echo "PASS: extracted Wine Android futex helper compiles and APC fallback executes"
}
case "$CHECK" in
  probe) check_probe ;;
  layout) check_layout ;;
  registry) check_registry ;;
  hooks|hooks-server) check_hooks_server ;;
  hooks-ntdll) check_hooks_ntdll ;;
  wiring) check_wiring ;;
  no-drm) check_no_drm ;;
  compile) check_compile_helper ;;
  all)
    check_probe
    check_layout
    check_registry
    check_hooks_server
    check_hooks_ntdll
    check_wiring
    check_no_drm
    check_compile_helper
    ;;
  *)
    echo "unknown FSYNC integration check: $CHECK" >&2
    exit 2
    ;;
esac
