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

mkdir -p "$WINE/android"
cp "$ROOT/android-fsync-waitv.h" "$WINE/android/fsync_waitv.h"

python3 - "$WINE" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
server = root / "server/fsync.c"
ntdll = root / "dlls/ntdll/unix/fsync.c"
server_inproc = root / "server/inproc_sync.c"
server_thread = root / "server/thread.c"
ntdll_sync = root / "dlls/ntdll/unix/sync.c"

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

def patch_function(text, signature, old, new, label):
    start, end = function_span(text, signature)
    body = replace_once(text[start:end], old, new, label)
    return text[:start] + body + text[end:]

# Server mapping: wineserver creates one registry file alongside the normal
# FSYNC shared-memory file. All clients derive the same name from config_dir.
text = server.read_text(encoding="utf-8")
text = replace_once(
    text,
    '#include "fsync.h"\n',
    '#include "fsync.h"\n#include "../android/fsync_waitv.h"\n',
    "server shared wait registry include",
)
text = replace_once(
    text,
    "static char shm_name[29];\nstatic int shm_fd;\n",
    """static char shm_name[29];
#ifdef __ANDROID__
static char waitv_shm_name[64];
static int waitv_shm_fd = -1;
static struct wine_fsync_waitv_registry *waitv_registry;
#endif
static int shm_fd;
""",
    "server wait registry globals",
)

new_cleanup = """static void shm_cleanup(void)
{
#ifdef __ANDROID__
    if (waitv_registry && waitv_registry != MAP_FAILED)
        munmap( waitv_registry, sizeof(*waitv_registry) );
    if (waitv_shm_fd != -1) close( waitv_shm_fd );
    if (waitv_shm_name[0] && shm_unlink( waitv_shm_name ) == -1)
        perror( "waitv shm_unlink" );
#endif
    close( shm_fd );
    if (shm_unlink( shm_name ) == -1)
        perror( "shm_unlink" );
}"""
text = replace_function(text, "static void shm_cleanup(void)", new_cleanup, "server shm_cleanup")

anchor = """    shm_fd = shm_open( shm_name, O_RDWR | O_CREAT | O_EXCL, 0644 );
    if (shm_fd == -1)
        perror( "shm_open" );

"""
insert = """    shm_fd = shm_open( shm_name, O_RDWR | O_CREAT | O_EXCL, 0644 );
    if (shm_fd == -1)
        perror( "shm_open" );

#ifdef __ANDROID__
    snprintf( waitv_shm_name, sizeof(waitv_shm_name), "%s-waitv", shm_name );
    if (!shm_unlink( waitv_shm_name ))
        fprintf( stderr, "fsync: warning: a previous wait registry %s was not removed\\n", waitv_shm_name );
    waitv_shm_fd = shm_open( waitv_shm_name, O_RDWR | O_CREAT | O_EXCL, 0600 );
    if (waitv_shm_fd == -1)
        fatal_error( "fsync: cannot create wait registry: %s\\n", strerror(errno) );
    if (ftruncate( waitv_shm_fd, (off_t)sizeof(*waitv_registry) ) == -1)
        fatal_error( "fsync: cannot size wait registry: %s\\n", strerror(errno) );
    waitv_registry = mmap( NULL, sizeof(*waitv_registry), PROT_READ | PROT_WRITE,
                           MAP_SHARED, waitv_shm_fd, 0 );
    if (waitv_registry == MAP_FAILED)
        fatal_error( "fsync: cannot map wait registry: %s\\n", strerror(errno) );
    wine_fsync_waitv_registry_init( waitv_registry );
#endif

"""
text = replace_once(text, anchor, insert, "server wait registry creation")
text = replace_once(
    text,
    """static inline int futex_wake( int *addr, int val )
{
    return syscall( __NR_futex, addr, 1, val, NULL, 0, 0 );
}""",
    """static inline int futex_wake( int *addr, int val )
{
    return syscall( __NR_futex, addr, 1, val, NULL, 0, 0 );
}

static void android_fsync_notify_waiters(unsigned int shm_idx, int max_wake)
{
    wine_fsync_waitv_wake( waitv_registry, shm_idx, max_wake );
    if (__atomic_load_n( &waitv_registry->fallback_waiters, __ATOMIC_ACQUIRE ))
    {
        uint32_t *sequence = get_shm( 0 );
        __atomic_add_fetch( sequence, 1, __ATOMIC_RELEASE );
        syscall( __NR_futex, sequence, FUTEX_WAKE, INT_MAX, NULL, NULL, 0 );
    }
}""",
    "server selective FSYNC notifier insertion",
)
text = patch_function(
    text,
    "void fsync_set_event( unsigned int shm_idx )",
    """    if (!__atomic_exchange_n( &event->signaled, 1, __ATOMIC_SEQ_CST ))
        futex_wake( &event->signaled, INT_MAX );""",
    """    if (!__atomic_exchange_n( &event->signaled, 1, __ATOMIC_SEQ_CST ))
    {
        futex_wake( &event->signaled, INT_MAX );
        android_fsync_notify_waiters( shm_idx, INT_MAX );
    }""",
    "server event selective notification",
)
text = patch_function(
    text,
    "void fsync_abandon_mutex( unsigned int shm_idx, thread_id_t tid )",
    "    futex_wake( &mutex->tid, INT_MAX );",
    "    futex_wake( &mutex->tid, INT_MAX );\n    android_fsync_notify_waiters( shm_idx, INT_MAX );",
    "server abandoned mutex selective notification",
)
server.write_text(text, encoding="utf-8")

# Ntdll maps the same registry and carries each object's shared-memory index
# beside the futex vector. No process-local pointer hashing is needed.
text = ntdll.read_text(encoding="utf-8")
# Mixed FSYNC/server waits are not supported by the in-process path. Release
# acquired FSYNC references and return STATUS_NOT_IMPLEMENTED so sync.c falls
# back to wineserver for the complete original handle set.
text = replace_once(
    text,
    """    if (has_fsync && has_server)
        FIXME(\"Can't wait on fsync and server objects at the same time!\\n\");
    else if (has_server)
    {
        put_objects( objs, count );
        WARN( \"has unimplemented objects.\\n\" );
        return STATUS_NOT_IMPLEMENTED;
    }""",
    """    if (has_fsync && has_server)
    {
        FIXME(\"Can't wait on fsync and server objects at the same time; falling back to wineserver.\\n\");
        put_objects( objs, count );
        return STATUS_NOT_IMPLEMENTED;
    }
    else if (has_server)
    {
        put_objects( objs, count );
        WARN( \"has unimplemented objects.\\n\" );
        return STATUS_NOT_IMPLEMENTED;
    }""",
    "mixed FSYNC/server wait fallback",
)
text = replace_once(
    text,
    '#include "fsync.h"\n',
    '#include "fsync.h"\n#include "../../../android/fsync_waitv.h"\n',
    "ntdll shared wait registry include",
)
text = replace_once(
    text,
    "static int current_pid;\n",
    """static int current_pid;
#ifdef __ANDROID__
static char waitv_shm_name[64];
static int waitv_shm_fd = -1;
static struct wine_fsync_waitv_registry *waitv_registry;
#endif
""",
    "ntdll wait registry globals",
)

# The global sequence is retained only as a rare fallback when a wait vector
# contains an unknown key or all registry slots are occupied.
registry_helpers = """#ifdef __ANDROID__
static int android_futex_wait_multiple_sequence( const struct futex_waitv *futexes, int count,
                                                  const struct timespec64 *end, clockid_t clock_id )
{
    uint32_t *sequence = get_shm( 0 );

    for (;;)
    {
        uint32_t expected = __atomic_load_n( sequence, __ATOMIC_ACQUIRE );
        int i, operation = FUTEX_WAIT_BITSET;
        long ret;

        for (i = 0; i < count; ++i)
        {
            const uint32_t *address = u64_to_ptr( futexes[i].uaddr );
            if (__atomic_load_n( address, __ATOMIC_SEQ_CST ) != (uint32_t)futexes[i].val)
                return i;
        }

        if (end && clock_id == CLOCK_REALTIME) operation |= FUTEX_CLOCK_REALTIME;
        ret = syscall( __NR_futex, sequence, operation, expected, end, NULL, FUTEX_BITSET_MATCH_ANY );
        if (ret == -1 && errno != EAGAIN) return -1; /* Preserve EINTR and timeout. */
    }
}

static int android_futex_wait_multiple( const struct futex_waitv *futexes, int count,
                                        const uint32_t *keys, const struct timespec64 *end,
                                        clockid_t clock_id )
{
    struct wine_fsync_waitv_entry entries[WINE_FSYNC_WAITV_KEYS];
    int i, ret;

    if (!keys || count < 1 || count > (int)WINE_FSYNC_WAITV_KEYS)
    {
        errno = EINVAL;
        return -1;
    }

    for (i = 0; i < count; ++i)
    {
        entries[i].address = u64_to_ptr( futexes[i].uaddr );
        entries[i].expected = (uint32_t)futexes[i].val;
        entries[i].key = keys[i];
    }

    ret = wine_fsync_waitv_wait( waitv_registry, entries, count,
                                 (const struct timespec *)end, clock_id );
    if (ret == -1 && (errno == ENOTSUP || errno == ENOSPC))
    {
        __atomic_add_fetch( &waitv_registry->fallback_waiters, 1, __ATOMIC_ACQ_REL );
        ret = android_futex_wait_multiple_sequence( futexes, count, end, clock_id );
        __atomic_sub_fetch( &waitv_registry->fallback_waiters, 1, __ATOMIC_ACQ_REL );
    }
    return ret;
}

static void android_fsync_notify_waiters(unsigned int shm_idx, int max_wake)
{
    wine_fsync_waitv_wake( waitv_registry, shm_idx, max_wake );
    if (__atomic_load_n( &waitv_registry->fallback_waiters, __ATOMIC_ACQUIRE ))
    {
        uint32_t *sequence = get_shm( 0 );
        __atomic_add_fetch( sequence, 1, __ATOMIC_RELEASE );
        syscall( __NR_futex, sequence, FUTEX_WAKE, INT_MAX, NULL, NULL, 0 );
    }
}
#endif
"""
start = text.find("#ifdef __ANDROID__\nstatic uint32_t *android_fsync_waitv_sequence")
if start < 0:
    raise SystemExit("ntdll old global-sequence helper block not found")
end = text.find("\n#endif", start)
if end < 0:
    raise SystemExit("ntdll old global-sequence helper block is unterminated")
text = text[:start] + registry_helpers + text[end + len("\n#endif"):]

# Forward declarations are needed because the futex wrappers precede get_shm().
prototype = """#ifdef __ANDROID__
static int android_futex_wait_multiple( const struct futex_waitv *futexes, int count,
                                        const uint32_t *keys, const struct timespec64 *end,
                                        clockid_t clock_id );
static void android_fsync_notify_waiters(unsigned int shm_idx, int max_wake);
#endif

"""
old_prototype = """#ifdef __ANDROID__
static int android_futex_wait_multiple( const struct futex_waitv *futexes, int count,
                                        const struct timespec64 *end, clockid_t clock_id );
static void android_fsync_notify_waiters(void);
#endif

"""
new_prototype = """#ifdef __ANDROID__
static int android_futex_wait_multiple( const struct futex_waitv *futexes, int count,
                                        const uint32_t *keys, const struct timespec64 *end,
                                        clockid_t clock_id );
static void android_fsync_notify_waiters(unsigned int shm_idx, int max_wake);
#endif

"""
if old_prototype not in text:
    raise SystemExit("old Android FSYNC forward declarations not found")
text = text.replace(old_prototype, new_prototype, 1)

new_wait_multiple = """static inline int futex_wait_multiple( const struct futex_waitv *futexes, int count,
        const uint32_t *keys, const struct timespec64 *end, clockid_t clock_id )
{
#ifdef __ANDROID__
    return android_futex_wait_multiple( futexes, count, keys, end, clock_id );
#else
    (void)keys;
    if (end)
        return syscall( __NR_futex_waitv, futexes, count, 0, end, clock_id );
    else
        return syscall( __NR_futex_waitv, futexes, count, 0, NULL, 0 );
#endif
}"""
text = replace_function(text, "static inline int futex_wait_multiple(", new_wait_multiple,
                        "ntdll futex_wait_multiple wrapper")

new_wake = """static inline int futex_wake( int *addr, int val, unsigned int shm_idx )
{
#ifdef __ANDROID__
    android_fsync_notify_waiters( shm_idx, val );
#else
    (void)shm_idx;
#endif
    return syscall( __NR_futex, addr, 1, val, NULL, 0, 0 );
}"""
text = replace_function(text, "static inline int futex_wake(", new_wake, "ntdll futex_wake wrapper")

# Add the shared index to the local object representation and cache paths.
text = replace_once(
    text,
    """struct fsync
{
    enum fsync_type type;
    void *shm;              /* pointer to shm section */
};""",
    """struct fsync
{
    enum fsync_type type;
    unsigned int shm_idx;
    void *shm;              /* pointer to shm section */
};""",
    "ntdll fsync object structure",
)
text = replace_once(text, "    obj->type = cache.type;\n    obj->shm = get_shm( cache.shm_idx );",
                    "    obj->type = cache.type;\n    obj->shm_idx = cache.shm_idx;\n    obj->shm = get_shm( cache.shm_idx );",
                    "ntdll cached object shm index")
text = replace_once(text, "    obj->type = type;\n    obj->shm = get_shm( shm_idx );",
                    "    obj->type = type;\n    obj->shm_idx = shm_idx;\n    obj->shm = get_shm( shm_idx );",
                    "ntdll fetched object shm index")

# Open and validate the server-created wait registry during FSYNC initialization.
fsync_init_anchor = """    current_pid = pid;
    assert( current_pid );
"""
fsync_init_insert = """#ifdef __ANDROID__
    snprintf( waitv_shm_name, sizeof(waitv_shm_name), "%s-waitv", shm_name );
    if ((waitv_shm_fd = shm_open( waitv_shm_name, O_RDWR, 0600 )) == -1)
    {
        ERR("Failed to open FSYNC wait registry: %s\\n", strerror(errno));
        exit(1);
    }
    if (fstat( waitv_shm_fd, &st ) == -1 || st.st_size < (off_t)sizeof(*waitv_registry))
    {
        ERR("FSYNC wait registry has an invalid size.\\n");
        exit(1);
    }
    waitv_registry = mmap( NULL, sizeof(*waitv_registry), PROT_READ | PROT_WRITE,
                           MAP_SHARED, waitv_shm_fd, 0 );
    if (waitv_registry == MAP_FAILED || !wine_fsync_waitv_registry_valid( waitv_registry ))
    {
        ERR("Failed to map or validate FSYNC wait registry: %s\\n", strerror(errno));
        exit(1);
    }
#endif

    current_pid = pid;
    assert( current_pid );
"""
text = replace_once(text, fsync_init_anchor, fsync_init_insert, "ntdll wait registry attach")

# Each wait vector carries the shared object key corresponding to its futex.
new_single_wait = """static NTSTATUS do_single_wait( int *addr, int val, unsigned int shm_idx,
                                const struct timespec64 *end, clockid_t clock_id,
                                BOOLEAN alertable )
{
    struct futex_waitv futexes[2];
    uint32_t keys[2];
    int ret;

    futex_vector_set( &futexes[0], addr, val );
    keys[0] = shm_idx ? shm_idx : WINE_FSYNC_WAITV_NO_KEY;

    if (alertable)
    {
        int *apc_futex = ntdll_get_thread_data()->fsync_apc_futex;

        if (__atomic_load_n( apc_futex, __ATOMIC_SEQ_CST ))
            return STATUS_USER_APC;

        futex_vector_set( &futexes[1], apc_futex, 0 );
        /* APC alert notifications are not keyed by an FSYNC shm index. */
        keys[1] = WINE_FSYNC_WAITV_NO_KEY;
        ret = futex_wait_multiple( futexes, 2, keys, end, clock_id );

        if (__atomic_load_n( apc_futex, __ATOMIC_SEQ_CST ))
            return STATUS_USER_APC;
    }
    else
    {
        ret = futex_wait_multiple( futexes, 1, keys, end, clock_id );
    }

    if (!ret)
        return 0;
    else if (ret < 0 && errno == ETIMEDOUT)
        return STATUS_TIMEOUT;
    else
        return STATUS_PENDING;
}"""
text = replace_function(text, "static NTSTATUS do_single_wait(", new_single_wait, "ntdll do_single_wait")

text = replace_once(
    text,
    "    struct futex_waitv futexes[MAXIMUM_WAIT_OBJECTS + 1];\n",
    "    struct futex_waitv futexes[MAXIMUM_WAIT_OBJECTS + 1];\n    uint32_t wait_keys[MAXIMUM_WAIT_OBJECTS + 1];\n",
    "ntdll wait vector key array",
)
text = replace_once(
    text,
    """                struct fsync *obj = &objs[i];

                if (obj->type)
""",
    """                struct fsync *obj = &objs[i];
                wait_keys[i] = obj->type && obj->shm_idx ? obj->shm_idx : WINE_FSYNC_WAITV_NO_KEY;

                if (obj->type)
""",
    "ntdll wait-any object key",
)
text = replace_once(
    text,
    """                futex_vector_set( &futexes[i++], ntdll_get_thread_data()->fsync_apc_futex, 0 );
""",
    """                /* APC alert notifications require the global-sequence fallback. */
                wait_keys[i] = WINE_FSYNC_WAITV_NO_KEY;
                futex_vector_set( &futexes[i++], ntdll_get_thread_data()->fsync_apc_futex, 0 );
""",
    "ntdll APC wait key",
)
text = replace_once(
    text,
    "futex_wait_multiple( futexes, waitcount, timeout ? &end : NULL, clock_id )",
    "futex_wait_multiple( futexes, waitcount, wait_keys, timeout ? &end : NULL, clock_id )",
    "ntdll wait-any registry keys",
)

# Wait-all's sequential waits each carry the index of the object being waited on.
text = text.replace(
    "do_single_wait( &mutex->tid, current, timeout ? &end : NULL, clock_id, alertable )",
    "do_single_wait( &mutex->tid, current, obj->shm_idx, timeout ? &end : NULL, clock_id, alertable )"
)
text = text.replace(
    "do_single_wait( &event->signaled, 0, timeout ? &end : NULL, clock_id, alertable )",
    "do_single_wait( &event->signaled, 0, obj->shm_idx, timeout ? &end : NULL, clock_id, alertable )"
)

# Client-side object signaling wakes registry slots for the same shared object.
for old, new in [
    ("futex_wake( &semaphore->count, INT_MAX );", "futex_wake( &semaphore->count, INT_MAX, obj.shm_idx );"),
    ("futex_wake( &event->signaled, INT_MAX );", "futex_wake( &event->signaled, INT_MAX, obj.shm_idx );"),
    ("futex_wake( &mutex->tid, INT_MAX );", "futex_wake( &mutex->tid, INT_MAX, obj.shm_idx );"),
]:
    if old not in text:
        raise SystemExit(f"missing ntdll wake callsite: {old}")
    text = text.replace(old, new)
# Wait-all may speculatively consume resources before discovering that a later
# object is unavailable. Its rollback must wake any thread already sleeping
# on a resource that is being restored.
start, end = function_span(text, "NTSTATUS fsync_wait_objects(")
wait_body = text[start:end]
# Alertable wait-all must give an already-pending APC priority before it
# starts consuming resources. do_single_wait() checks APC while blocking,
# but an APC can arrive after the final sequential wait has returned.
wait_body = replace_once(
    wait_body,
    "            /* Yep, still signaled. Now quick, grab everything. */",
    "            if (alertable && __atomic_load_n( ntdll_get_thread_data()->fsync_apc_futex, __ATOMIC_SEQ_CST ))\n                goto userapc;\n\n            /* Yep, still signaled. Now quick, grab everything. */",
    "wait-all APC priority before resource acquisition",
)
# An abandoned mutex is signaled for wait-all just like a free mutex. Waiting
# on the already-present ~0 sentinel would otherwise sleep forever.
wait_body = replace_once(
    wait_body,
    "                    while ((current = __atomic_load_n( &mutex->tid, __ATOMIC_SEQ_CST )))",
    "                    while ((current = __atomic_load_n( &mutex->tid, __ATOMIC_SEQ_CST )) && current != ~0)",
    "wait-all abandoned mutex is already signaled",
)
# Track only mutexes actually acquired by this wait-all attempt. A mutex already
# owned recursively by the current thread must not be released on rollback.
wait_body = replace_once(
    wait_body,
    "        NTSTATUS status = STATUS_SUCCESS;\n        int current;",
    "        NTSTATUS status = STATUS_SUCCESS;\n        int current;\n        /* 0: not acquired here, 1: normal, 2: abandoned. */\n        unsigned char mutex_rollback[MAXIMUM_WAIT_OBJECTS] = {0};",
    "wait-all mutex rollback state",
)
wait_body = replace_once(
    wait_body,
    "                    struct mutex *mutex = obj->shm;\n                    int tid = __atomic_load_n( &mutex->tid, __ATOMIC_SEQ_CST );",
    "                    struct mutex *mutex = obj->shm;\n                    int tid;\n                    mutex_rollback[i] = 0;\n                    tid = __atomic_load_n( &mutex->tid, __ATOMIC_SEQ_CST );",
    "wait-all mutex rollback state reset",
)
wait_body = replace_once(
    wait_body,
    "                    if (__sync_val_compare_and_swap( &mutex->tid, tid, CURRENT_TID ) != tid)\n                        goto tooslow;\n                    if (tid == ~0)",
    "                    if (__sync_val_compare_and_swap( &mutex->tid, tid, CURRENT_TID ) != tid)\n                        goto tooslow;\n                    mutex_rollback[i] = (tid == ~0) ? 2 : 1;\n                    if (tid == ~0)",
    "wait-all mutex acquisition tracking",
)
wait_body = replace_once(
    wait_body,
    "                    /* HACK: This won't do the right thing with abandoned\n                     * mutexes, but fixing it is probably more trouble than it's worth. */\n                    __atomic_store_n( &mutex->tid, 0, __ATOMIC_SEQ_CST );",
    "                    /* Undo only ownership acquired by this attempt. Preserve\n                     * an abandoned mutex's sentinel when rolling back. */\n                    if (mutex_rollback[i])\n                    {\n                        int restored_tid = mutex_rollback[i] == 2 ? ~0 : 0;\n                        __atomic_store_n( &mutex->tid, restored_tid, __ATOMIC_SEQ_CST );\n                        futex_wake( &mutex->tid, INT_MAX, obj->shm_idx );\n                    }",
    "wait-all mutex ownership-safe rollback",
)
for old, new, label in [
    ("__sync_fetch_and_add( &semaphore->count, 1 );",
     "__sync_fetch_and_add( &semaphore->count, 1 );\n                    futex_wake( &semaphore->count, INT_MAX, obj->shm_idx );",
     "wait-all semaphore rollback wake"),
    ("__atomic_store_n( &event->signaled, 1, __ATOMIC_SEQ_CST );",
     "__atomic_store_n( &event->signaled, 1, __ATOMIC_SEQ_CST );\n                    futex_wake( &event->signaled, INT_MAX, obj->shm_idx );",
     "wait-all auto-event rollback wake"),
]:
    wait_body = replace_once(wait_body, old, new, label)
text = text[:start] + wait_body + text[end:]
ntdll.write_text(text, encoding="utf-8")

print("Applied Android FSYNC selective wait registry.")
print("- Shared registry is created by wineserver and mapped by ntdll")
print("- Wait vectors carry FSYNC shm indices as stable object keys")
print("- Multi-object waits register in per-object hash buckets")
print("- Signalers wake only matching wait slots; single waits remain direct futex")
print("- Global sequence remains only as an ENOSPC/unknown-key fallback")
PY

echo "Android FSYNC selective wait registry applied."
