#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WINE="${1:-$ROOT/wine}"
EXPECTED_WINE_COMMIT="d234818bb65b8dd15b5225025cc4f38839543b07"

[[ -d "$WINE/.git" || -f "$WINE/.git" ]] || { echo "Wine source is missing: $WINE" >&2; exit 2; }
actual="$(git -C "$WINE" rev-parse HEAD)"
[[ "$actual" == "$EXPECTED_WINE_COMMIT" ]] || {
  echo "Unexpected Wine source: $actual (expected $EXPECTED_WINE_COMMIT)" >&2
  exit 2
}

# The Android reference's FSYNC patches require DRM timeline syncobjs. Restore
# the pinned upstream Wine FSYNC implementation and add only the Android
# shared-futex compatibility layer. The surrounding Android/Winlator patches
# remain in place.
git -C "$WINE" show HEAD:server/fsync.c > "$WINE/server/fsync.c"
git -C "$WINE" show HEAD:dlls/ntdll/unix/fsync.c > "$WINE/dlls/ntdll/unix/fsync.c"

python3 - "$WINE" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
server = root / "server/fsync.c"
ntdll = root / "dlls/ntdll/unix/fsync.c"
server_inproc = root / "server/inproc_sync.c"
server_thread = root / "server/thread.c"
ntdll_sync = root / "dlls/ntdll/unix/sync.c"
private = root / "dlls/ntdll/unix/unix_private.h"
server_header = root / "server/fsync.h"
ntdll_header = root / "dlls/ntdll/unix/fsync.h"

def replace_once(text, old, new, label):
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"{label}: expected one exact anchor, found {count}")
    return text.replace(old, new, 1)

def function_span(text, signature):
    start = text.find(signature)
    if start < 0:
        raise SystemExit(f"missing function: {signature}")
    brace = text.find("{", start)
    if brace < 0:
        raise SystemExit(f"missing function body: {signature}")
    depth = 0
    for pos in range(brace, len(text)):
        if text[pos] == "{":
            depth += 1
        elif text[pos] == "}":
            depth -= 1
            if depth == 0:
                return start, pos + 1
    raise SystemExit(f"unterminated function: {signature}")

def replace_function(text, signature, new, label):
    start, end = function_span(text, signature)
    return text[:start] + new + text[end:]

# Strip only the DRM FD handoff from the Android-specific glue. The shared
# FSYNC memory index remains the protocol payload, as in upstream Wine.
text = server_inproc.read_text(encoding="utf-8")
drm_block = """    else if (do_fsync())
    {
#ifdef __ANDROID__
        int syncobj_fd;
        if ((syncobj_fd = fsync_drm_export_fd( fd )) < 0) set_error( STATUS_NOT_SUPPORTED );
        else
        {
            reply->sync_shm_idx = fsync_grab_shm_idx( fd );
            send_client_fd( current->process, syncobj_fd, req->handle );
            close( syncobj_fd );
        }
#else
        reply->sync_shm_idx = fsync_grab_shm_idx( fd );
#endif
    }
"""
plain_block = "    else if (do_fsync()) reply->sync_shm_idx = fsync_grab_shm_idx( fd );\n"
if drm_block in text:
    text = text.replace(drm_block, plain_block, 1)
elif plain_block not in text:
    raise SystemExit("server/inproc_sync.c: unrecognized FSYNC DRM handoff")
server_inproc.write_text(text, encoding="utf-8")

text = server_thread.read_text(encoding="utf-8")
drm_block = """    else if (do_fsync())
    {
        reply->sync_shm_idx = fd;
#ifdef __ANDROID__
        {
            int syncobj_fd;
            reply->handle = get_thread_id( current ) | 1;
            if ((syncobj_fd = fsync_drm_export_fd( fd )) < 0) set_error( STATUS_NOT_SUPPORTED );
            else
            {
                send_client_fd( current->process, syncobj_fd, reply->handle );
                close( syncobj_fd );
            }
        }
#endif
    }
"""
plain_block = "    else if (do_fsync()) reply->sync_shm_idx = fd;\n"
if drm_block in text:
    text = text.replace(drm_block, plain_block, 1)
elif plain_block not in text:
    raise SystemExit("server/thread.c: unrecognized FSYNC APC DRM handoff")
server_thread.write_text(text, encoding="utf-8")

text = ntdll_sync.read_text(encoding="utf-8")
drm_block = """                if (do_fsync())
                {
                    data->alert_fd = fd = reply->sync_shm_idx;
#ifdef __ANDROID__
                    {
                        int syncobj_fd = wine_server_receive_fd( &token );
                        assert( token == reply->handle );
                        if (syncobj_fd < 0 || !(data->fsync_apc_drm_handle = fsync_import_drm_fd( syncobj_fd )))
                        {
                            if (syncobj_fd >= 0) close( syncobj_fd );
                            ERR( "Failed to import fsync APC DRM syncobj.\\n" );
                            abort();
                        }
                        close( syncobj_fd );
                    }
#endif
                }
                else
"""
plain_block = """                if (do_fsync()) data->alert_fd = fd = reply->sync_shm_idx;
                else
"""
if drm_block in text:
    text = text.replace(drm_block, plain_block, 1)
elif plain_block not in text:
    raise SystemExit("ntdll sync.c: unrecognized FSYNC APC DRM import")
ntdll_sync.write_text(text, encoding="utf-8")

text = private.read_text(encoding="utf-8")
text = text.replace("#ifdef __ANDROID__\n    unsigned int              fsync_apc_drm_handle;\n#endif\n", "")
private.write_text(text, encoding="utf-8")

for header in (server_header, ntdll_header):
    if not header.is_file():
        continue
    text = header.read_text(encoding="utf-8")
    text = text.replace("#ifdef __ANDROID__\nextern int fsync_drm_export_fd( unsigned int shm_idx );\n#endif\n", "")
    text = text.replace("#ifdef __ANDROID__\nextern unsigned int fsync_import_drm_fd( int fd );\nextern void fsync_destroy_drm_handle( unsigned int handle );\n#endif\n", "")
    header.write_text(text, encoding="utf-8")

# Server side: use ordinary futex availability instead of probing the blocked
# futex_waitv syscall. The shared sequence lives in reserved FSYNC index 0.
text = server.read_text(encoding="utf-8")
text = replace_once(
    text,
    """        if (!(shm_addrs = realloc( shm_addrs, new_size * sizeof(shm_addrs[0]) )))
            fprintf( stderr, "fsync: couldn't expand shm_addrs array to size %d\\n", entry + 1 );
""",
    """        if (!(shm_addrs = realloc( shm_addrs, new_size * sizeof(shm_addrs[0]) )))
            fatal_error( "fsync: couldn't expand shm_addrs array to size %d\\n", entry + 1 );
""",
    "server FSYNC shared-map allocation failure",
)
text = replace_once(
    text,
    """        if (addr == (void *)-1)
        {
            fprintf( stderr, "fsync: failed to map page %d (offset %#zx): ",
                     entry, (size_t)entry * FSYNC_SHM_PAGE_SIZE );
            perror( "mmap" );
        }
""",
    """        if (addr == MAP_FAILED)
            fatal_error( "fsync: failed to map page %d (offset %#zx): %s\\n",
                         entry, (size_t)entry * FSYNC_SHM_PAGE_SIZE, strerror(errno) );
""",
    "server FSYNC mmap failure handling",
)
text = replace_once(text, "    int shm_idx;\n    int *shm;\n", "    int shm_idx = 0;\n    int *shm;\n", "server FSYNC shm index initialization")
text = replace_once(
    text,
    "#include <stdint.h>\n",
    "#include <stdint.h>\n#include <string.h>\n#ifdef __ANDROID__\n#include <linux/futex.h>\n#include \"../android/shm_utils/shm_utils.h\"\n#endif\n",
    "server FSYNC Android includes",
)
new_support = """int fsync_check_support(void)
{
#ifdef __ANDROID__
    const char *env = getenv( "WINEFSYNC" );
    long ret;
    int saved_errno;

    if (!env || !atoi( env ))
    {
        fprintf( stderr, "droiddeck-fsync: disabled (WINEFSYNC=%s)\\n", env ? env : "unset" );
        return 0;
    }

    /*
     * Android may block futex_waitv, but this port uses ordinary
     * FUTEX_WAIT_BITSET. Probe that exact operation with a mismatched value:
     * EAGAIN proves the syscall reached the kernel without sleeping.
     */
    errno = 0;
    ret = syscall( __NR_futex, &(int){0}, FUTEX_WAIT_BITSET, 1, NULL, NULL, FUTEX_BITSET_MATCH_ANY );
    saved_errno = errno;
    if (ret == -1 && saved_errno == EAGAIN)
    {
        fprintf( stderr, "droiddeck-fsync: enabled (WINEFSYNC=1, FUTEX_WAIT_BITSET probe passed)\\n" );
        return 1;
    }

    fprintf( stderr, "droiddeck-fsync: disabled (FUTEX_WAIT_BITSET probe failed: ret=%ld errno=%d: %s)\\n",
             ret, saved_errno, strerror( saved_errno ) );
    return 0;
#elif defined(__linux__)
    syscall( __NR_futex_waitv, 0, 0, 0, 0, 0 );
    return getenv( "WINEFSYNC" ) && atoi(getenv( "WINEFSYNC" )) && errno != ENOSYS && errno != EPERM;
#else
    return 0;
#endif
}"""
text = replace_function(text, "int fsync_check_support(void)", new_support, "server fsync_check_support")

server_notify = """#ifdef __ANDROID__
/* Shared sequence word in reserved FSYNC shared-memory slot 0. */
static void android_fsync_notify_waiters(void)
{
    uint32_t *sequence = get_shm( 0 );
    __atomic_add_fetch( sequence, 1, __ATOMIC_RELEASE );
    syscall( __NR_futex, sequence, FUTEX_WAKE, INT_MAX, NULL, NULL, 0 );
}
#endif
"""
_, get_shm_end = function_span(text, "static void *get_shm( unsigned int idx )")
text = text[:get_shm_end] + "\n\n" + server_notify + text[get_shm_end:]

text = replace_once(
    text,
    """    if (!__atomic_exchange_n( &event->signaled, 1, __ATOMIC_SEQ_CST ))
        futex_wake( &event->signaled, INT_MAX );
""",
    """    if (!__atomic_exchange_n( &event->signaled, 1, __ATOMIC_SEQ_CST ))
    {
#ifdef __ANDROID__
        android_fsync_notify_waiters();
#endif
        futex_wake( &event->signaled, INT_MAX );
    }
""",
    "server event notification",
)
text = replace_once(
    text,
    """    mutex->tid = ~0;
    mutex->count = 0;
    futex_wake( &mutex->tid, INT_MAX );
""",
    """    mutex->tid = ~0;
    mutex->count = 0;
#ifdef __ANDROID__
    android_fsync_notify_waiters();
#endif
    futex_wake( &mutex->tid, INT_MAX );
""",
    "server abandoned-mutex notification",
)
server.write_text(text, encoding="utf-8")

# Client side: use the same shared sequence to emulate waitv with one ordinary
# process-shared FUTEX_WAIT_BITSET. The original Wine wait/acquire logic stays.
text = ntdll.read_text(encoding="utf-8")
text = replace_once(
    text,
    """        if (addr == (void *)-1)
            ERR("Failed to map page %d (offset %s).\\n", entry,
                 wine_dbgstr_longlong((off_t)entry * FSYNC_SHM_PAGE_SIZE));
""",
    """        if (addr == MAP_FAILED)
        {
            ERR("Failed to map page %d (offset %s): %s.\\n", entry,
                wine_dbgstr_longlong((off_t)entry * FSYNC_SHM_PAGE_SIZE), strerror(errno));
            abort();
        }
""",
    "ntdll FSYNC mmap failure handling",
)
text = replace_once(
    text,
    "#include <stdint.h>\n",
    "#include <stdint.h>\n#ifdef __ANDROID__\n#include <linux/futex.h>\n#include \"../../../android/shm_utils/shm_utils.h\"\n#endif\n",
    "ntdll FSYNC Android includes",
)

# The reference patch renamed this protocol member for its Android sync path.
text = text.replace("reply->fsync_shm_idx", "reply->sync_shm_idx")

# Skip the futex_waitv capability probe on Android; the server has already
# selected the FSYNC path and this port emulates waitv using ordinary futex.
probe = """    syscall( __NR_futex_waitv, NULL, 0, 0, NULL, 0 );
    if (errno == ENOSYS || errno == EPERM)
    {
        ERR("Server is running with WINEFSYNC but this process can't use __NR_futex_waitv.\\n");
        exit(1);
    }
"""
if probe not in text:
    raise SystemExit("ntdll fsync_init: missing expected futex_waitv probe")
text = text.replace(probe, "#ifndef __ANDROID__\n" + probe + "#endif\n", 1)

# Android's libc/kernel headers expose the futex syscall but not necessarily
# the futex_waitv userspace structure on every NDK revision.
waitv_guard = """#ifndef __NR_futex_waitv

# define __NR_futex_waitv 449
# define FUTEX_32 2
struct futex_waitv {
    uint64_t   val;
    uint64_t   uaddr;
    uint32_t   flags;
    uint32_t __reserved;
};

#endif
"""
if waitv_guard not in text:
    raise SystemExit("ntdll FSYNC: unexpected futex_waitv ABI declaration")
text = text.replace(
    waitv_guard,
    """#ifdef __ANDROID__
# ifndef FUTEX_32
#  define FUTEX_32 2
# endif
struct wine_futex_waitv {
    uint64_t   val;
    uint64_t   uaddr;
    uint32_t   flags;
    uint32_t __reserved;
};
# define futex_waitv wine_futex_waitv
#else
""" + waitv_guard + "#endif\n",
    1,
)

prototype = """#ifdef __ANDROID__
static int android_futex_wait_multiple( const struct futex_waitv *futexes, int count,
                                        const struct timespec64 *end, clockid_t clock_id );
static void android_fsync_notify_waiters(void);
#endif

"""
anchor = "static inline int futex_wait_multiple("
if anchor not in text:
    raise SystemExit("ntdll FSYNC: missing futex_wait_multiple insertion point")
text = text.replace(anchor, prototype + anchor, 1)

new_wait_multiple = """static inline int futex_wait_multiple( const struct futex_waitv *futexes,
        int count, const struct timespec64 *end, clockid_t clock_id )
{
#ifdef __ANDROID__
    return android_futex_wait_multiple( futexes, count, end, clock_id );
#else
   if (end)
        return syscall( __NR_futex_waitv, futexes, count, 0, end, clock_id );
   else
        return syscall( __NR_futex_waitv, futexes, count, 0, NULL, 0 );
#endif
}"""
text = replace_function(text, "static inline int futex_wait_multiple(", new_wait_multiple, "ntdll futex_wait_multiple")

new_wake = """static inline int futex_wake( int *addr, int val )
{
#ifdef __ANDROID__
    android_fsync_notify_waiters();
#endif
    return syscall( __NR_futex, addr, 1, val, NULL, 0, 0 );
}"""
text = replace_function(text, "static inline int futex_wake(", new_wake, "ntdll futex_wake")

ntdll_notify_and_wait = """#ifdef __ANDROID__
static uint32_t *android_fsync_waitv_sequence(void)
{
    return (uint32_t *)get_shm( 0 );
}

static void android_fsync_notify_waiters(void)
{
    uint32_t *sequence = android_fsync_waitv_sequence();
    __atomic_add_fetch( sequence, 1, __ATOMIC_RELEASE );
    syscall( __NR_futex, sequence, FUTEX_WAKE, INT_MAX, NULL, NULL, 0 );
}

static int android_futex_wait_multiple( const struct futex_waitv *futexes, int count,
                                        const struct timespec64 *end, clockid_t clock_id )
{
    uint32_t *sequence = android_fsync_waitv_sequence();
    int i;

    if (!sequence || !futexes || count < 1 || count > 128 ||
        (clock_id != CLOCK_MONOTONIC && clock_id != CLOCK_REALTIME))
    {
        errno = EINVAL;
        return -1;
    }

    for (i = 0; i < count; ++i)
        if (!futexes[i].uaddr || (futexes[i].uaddr & 3) ||
            futexes[i].flags != FUTEX_32 || futexes[i].__reserved)
        {
            errno = EINVAL;
            return -1;
        }

    /* Preserve the ordinary low-overhead path for a single futex. */
    if (count == 1)
    {
        int operation = FUTEX_WAIT_BITSET;
        if (end && clock_id == CLOCK_REALTIME) operation |= FUTEX_CLOCK_REALTIME;
        return syscall( __NR_futex, (uint32_t *)(uintptr_t)futexes[0].uaddr, operation,
                        (uint32_t)futexes[0].val, end, NULL, FUTEX_BITSET_MATCH_ANY );
    }

    for (;;)
    {
        uint32_t expected = __atomic_load_n( sequence, __ATOMIC_ACQUIRE );
        long ret;
        int operation = FUTEX_WAIT_BITSET;

        for (i = 0; i < count; ++i)
        {
            const uint32_t *address = (const uint32_t *)(uintptr_t)futexes[i].uaddr;
            if (__atomic_load_n( address, __ATOMIC_SEQ_CST ) != (uint32_t)futexes[i].val)
                return i;
        }

        if (end && clock_id == CLOCK_REALTIME) operation |= FUTEX_CLOCK_REALTIME;
        ret = syscall( __NR_futex, sequence, operation, expected, end, NULL, FUTEX_BITSET_MATCH_ANY );
        if (ret == -1 && errno != EAGAIN) return -1;
        /* A sequence mismatch requires a fresh vector scan; preserve EINTR. */
    }
}
#endif
"""
_, get_shm_end = function_span(text, "static void *get_shm( unsigned int idx )")
text = text[:get_shm_end] + "\n\n" + ntdll_notify_and_wait + text[get_shm_end:]
ntdll.write_text(text, encoding="utf-8")

print("Applied Android non-DRM FSYNC waitv emulation.")
print("- Restored upstream Wine FSYNC object implementation")
print("- Reserved shared-memory index 0 carries the process-shared sequence")
print("- futex_waitv replaced by FUTEX_WAIT_BITSET + vector rescans")
print("- FSYNC notifications are published by server and ntdll wake paths")
print("- DRM syncobj FD handoff removed; shared FSYNC indices remain")
PY

REPORT="$ROOT/android-patch-application.txt"
if [[ -f "$REPORT" ]] && ! grep -Fq "Android FSYNC: upstream shared-futex emulation" "$REPORT"; then
  printf '%s\n' "PORT_NOTE              Android FSYNC: upstream shared-futex emulation; no DRM syncobj or futex_waitv syscall required." >> "$REPORT"
fi

echo "Android FSYNC non-DRM integration applied."
