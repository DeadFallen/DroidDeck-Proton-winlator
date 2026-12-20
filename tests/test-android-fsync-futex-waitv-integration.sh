#!/usr/bin/env bash
set -euo pipefail

WINE="${1:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../wine" && pwd)}"
SERVER="$WINE/server/fsync.c"
NTDLL="$WINE/dlls/ntdll/unix/fsync.c"
SERVER_INPROC="$WINE/server/inproc_sync.c"
SERVER_THREAD="$WINE/server/thread.c"
NTDLL_SYNC="$WINE/dlls/ntdll/unix/sync.c"
PRIVATE="$WINE/dlls/ntdll/unix/unix_private.h"

for file in "$SERVER" "$NTDLL" "$SERVER_INPROC" "$SERVER_THREAD" "$NTDLL_SYNC" "$PRIVATE"; do
  [[ -f "$file" ]] || { echo "missing FSYNC integration file: $file" >&2; exit 2; }
done

grep -Fq 'shm_idx_free_map[0] &= ~(uint64_t)1' "$SERVER"
grep -Fq 'int shm_idx = 0;' "$SERVER"
grep -Fq "couldn't expand shm_addrs array" "$SERVER"
grep -Fq 'addr == MAP_FAILED' "$SERVER"
grep -Fq 'addr == MAP_FAILED' "$NTDLL"
! grep -Fq 'addr == (void *)-1' "$SERVER" "$NTDLL"
grep -Fq 'android_fsync_notify_waiters' "$SERVER"
grep -Fq 'android_fsync_notify_waiters' "$NTDLL"
grep -Fq 'android_futex_wait_multiple' "$NTDLL"
grep -Fq 'FUTEX_WAIT_BITSET' "$NTDLL"
grep -Fq 'FUTEX_BITSET_MATCH_ANY' "$NTDLL"
grep -Fq 'FUTEX_WAIT_BITSET' "$SERVER"
grep -Fq 'reply->sync_shm_idx' "$NTDLL"
grep -Fq 'reply->sync_shm_idx' "$SERVER_INPROC"
grep -Fq 'reply->sync_shm_idx' "$SERVER_THREAD"
grep -Fq "Android FSYNC: upstream shared-futex emulation" "$WINE/../android-patch-application.txt"

# Single-object waits must use their own futex word, not the global broadcast.
grep -Fq 'if (count == 1)' "$NTDLL"
grep -Fq 'futexes[0].uaddr' "$NTDLL"

# The FSYNC path must not depend on DRM syncobjs or the blocked waitv syscall.
if grep -R -nE 'drmsync_|DRMSYNC_IOCTL|fsync_drm_export_fd|fsync_import_drm_fd|fsync_destroy_drm_handle|fsync_apc_drm_handle' \
    "$WINE/server" "$WINE/dlls/ntdll"; then
  echo "unexpected DRM syncobj dependency remains in Android FSYNC path" >&2
  exit 1
fi

# All object wake sites are routed through the shared sequence notifier.
if [[ "$(grep -c 'android_fsync_notify_waiters' "$SERVER")" -lt 3 ]]; then
  echo "server event/abandoned-mutex notification hooks are incomplete" >&2
  exit 1
fi
grep -A5 -F 'static inline int futex_wake(' "$NTDLL" | grep -Fq 'android_fsync_notify_waiters();'

# Compile the exact Android wait helper extracted from the patched Wine source
# against Linux futex headers, with a tiny stand-in for Wine's shared mapper.
python3 - "$NTDLL" <<'PY'
import pathlib
import subprocess
import sys

source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
start = source.find("#ifdef __ANDROID__\\nstatic uint32_t *android_fsync_waitv_sequence(void)")
if start < 0:
    raise SystemExit("could not locate Android futex helper block")
end = source.find("\\n#endif", start)
if end < 0:
    raise SystemExit("could not locate end of Android futex helper block")
helper = source[start:end + len("\\n#endif")]

harness = r"""
#define _GNU_SOURCE
#define __ANDROID__ 1
#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <stdint.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#ifndef FUTEX_32
#define FUTEX_32 2
#endif
struct wine_futex_waitv { uint64_t val; uint64_t uaddr; uint32_t flags; uint32_t __reserved; };
#define futex_waitv wine_futex_waitv
struct timespec64 { long long tv_sec; long long tv_nsec; };
static uint32_t object_word;
static void *get_shm(unsigned int idx) { static uint32_t sequence; (void)idx; return &sequence; }
""" + helper + r"""
int main(void)
{
    struct futex_waitv waiter = { .val = 0, .uaddr = (uintptr_t)&object_word, .flags = FUTEX_32 };
    android_fsync_notify_waiters();
    return android_futex_wait_multiple(&waiter, 1, NULL, CLOCK_MONOTONIC);
}
"""
subprocess.run(
    ["cc", "-x", "c", "-std=c11", "-Wall", "-Wextra", "-Werror", "-fsyntax-only", "-"],
    input=harness, text=True, check=True
)
PY

echo "Android FSYNC non-DRM source integration: PASS"
