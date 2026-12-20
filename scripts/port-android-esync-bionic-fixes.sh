#!/usr/bin/env bash
set -euo pipefail

WINE="${1:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../wine" && pwd)}"
python3 - "$WINE" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
server = root / "server/esync.c"
client = root / "dlls/ntdll/unix/esync.c"
for path in (server, client):
    if not path.is_file():
        raise SystemExit(f"missing ESYNC source: {path}")

s = server.read_text(encoding="utf-8")
c = client.read_text(encoding="utf-8")

def add_include(source, include):
    if include not in source:
        anchor = "#include <errno.h>\n"
        if anchor not in source:
            raise SystemExit(f"cannot safely add {include}: errno include anchor missing")
        source = source.replace(anchor, anchor + include + "\n", 1)
    return source

s = add_include(s, "#include <fcntl.h>")
s = add_include(s, "#include <sys/stat.h>")
c = add_include(c, "#include <sys/stat.h>")

# ESYNC's shared memfd is a grow-only object. Sealing against shrink prevents
# a stale/truncated backing object from turning a valid mmap into SIGBUS.
for name, value in (("MFD_ALLOW_SEALING", "0x0002U"),
                    ("F_ADD_SEALS", "1033"),
                    ("F_SEAL_SHRINK", "0x0002")):
    define = f"#ifndef {name}\n#define {name} {value}\n#endif\n"
    if f"#define {name} " not in s:
        anchor = "#include <unistd.h>\n"
        if anchor not in s:
            raise SystemExit(f"cannot add compatibility definition for {name}")
        s = s.replace(anchor, anchor + "\n" + define, 1)

old_env = '    const char *env = getenv( "WINEESYNC" );\n'
new_env = '''    const char *env = getenv( "WINEESYNC" );
    const char *disable = getenv( "PROTON_NO_ESYNC" );
'''
if old_env in s:
    s = s.replace(old_env, new_env, 1)
elif new_env not in s:
    raise SystemExit("cannot safely add PROTON_NO_ESYNC handling")

old_guard = '    if (!env || !atoi( env )) return 0;\n'
new_guard = '''    if (!env || !atoi( env )) return 0;
    if (disable && atoi( disable ))
    {
        fprintf( stderr, "droiddeck-esync: disabled by PROTON_NO_ESYNC.\\n" );
        return 0;
    }
'''
if old_guard in s:
    s = s.replace(old_guard, new_guard, 1)
elif new_guard not in s:
    raise SystemExit("cannot safely add ESYNC disable guard")

old_memfd = 'memfd_create( "droiddeck-esync", MFD_CLOEXEC )'
new_memfd = 'memfd_create( "droiddeck-esync", MFD_CLOEXEC | MFD_ALLOW_SEALING )'
if old_memfd in s:
    s = s.replace(old_memfd, new_memfd, 1)
elif new_memfd not in s:
    raise SystemExit("cannot safely enable memfd sealing")

old_init = '''    if (!(free_map = malloc( free_words * sizeof(*free_map) )) || !map_chunk( 0 ))
    {
        free( free_map );
        free_map = NULL;
        free_words = 0;
        close( shm_fd );
        shm_fd = -1;
        return 0;
    }
'''
new_init = old_init + '''    if (fcntl( shm_fd, F_ADD_SEALS, F_SEAL_SHRINK ) == -1)
    {
        perror( "droiddeck-esync: cannot seal shared memory against shrink" );
        free( free_map );
        free_map = NULL;
        free_words = 0;
        close( shm_fd );
        shm_fd = -1;
        return 0;
    }
'''
if old_init in s:
    s = s.replace(old_init, new_init, 1)
elif new_init not in s:
    raise SystemExit("cannot safely seal the initialized ESYNC memfd")

# Verify the server's backing object really covers every mapped chunk before
# publishing it to clients. A short memfd otherwise produces SIGBUS on access.
old_map = '''    if (chunk >= shm_chunks)
    {
        if (ftruncate( shm_fd, (off_t)(chunk + 1) * ESYNC_CHUNK_SIZE ) == -1)
        {
            perror( "droiddeck-esync: ftruncate" );
            return NULL;
        }
        shm_chunks = chunk + 1;
    }
'''
new_map = old_map + '''    {
        struct stat st;
        off_t required = (off_t)(chunk + 1) * ESYNC_CHUNK_SIZE;
        if (fstat( shm_fd, &st ) == -1)
        {
            perror( "droiddeck-esync: fstat after extending memfd" );
            return NULL;
        }
        if (st.st_size < required)
        {
            fprintf( stderr, "droiddeck-esync: invalid memfd size for chunk %u (required %lld, actual %lld)\\n",
                     chunk, (long long)required, (long long)st.st_size );
            return NULL;
        }
    }
'''
if old_map in s:
    s = s.replace(old_map, new_map, 1)
elif new_map not in s:
    raise SystemExit("cannot safely validate server ESYNC memfd size")

# Validate the received SCM_RIGHTS descriptor before the client maps it.
old_client_init = '''void esync_init( int fd )
{
    shm_fd = fd;
'''
new_client_init = '''void esync_init( int fd )
{
    struct stat st;
    if (fd < 0)
    {
        ERR( "droiddeck-esync: received invalid shared-memory fd %d\\n", fd );
        shm_fd = -1;
        return;
    }
    if (fstat( fd, &st ) == -1)
    {
        ERR( "droiddeck-esync: fstat on received shared-memory fd %d failed: %s\\n", fd, strerror( errno ) );
        shm_fd = -1;
        return;
    }
    if (st.st_size < ESYNC_CHUNK_SIZE)
    {
        ERR( "droiddeck-esync: received undersized shared-memory fd %d (size %lld)\\n",
             fd, (long long)st.st_size );
        shm_fd = -1;
        return;
    }
    shm_fd = fd;
    TRACE( "droiddeck-esync: received memfd %d, size %lld\\n", fd, (long long)st.st_size );
'''
if old_client_init in c:
    c = c.replace(old_client_init, new_client_init, 1)
elif new_client_init not in c:
    raise SystemExit("cannot safely validate the client ESYNC descriptor")

old_client_map = '''    if (!idx || chunk >= ESYNC_CHUNKS) return NULL;
    if (!(base = __atomic_load_n( &chunks[chunk], __ATOMIC_ACQUIRE )))
'''
new_client_map = '''    if (!idx || chunk >= ESYNC_CHUNKS || shm_fd < 0) return NULL;
    if (!(base = __atomic_load_n( &chunks[chunk], __ATOMIC_ACQUIRE )))
    {
        struct stat st;
        off_t required = (off_t)(chunk + 1) * ESYNC_CHUNK_SIZE;
        if (fstat( shm_fd, &st ) == -1)
        {
            ERR( "droiddeck-esync: fstat failed before slot %u: %s\\n", idx, strerror( errno ) );
            return NULL;
        }
        if (st.st_size < required)
        {
            ERR( "droiddeck-esync: shared memfd truncated before slot %u (required %lld, actual %lld)\\n",
                 idx, (long long)required, (long long)st.st_size );
            return NULL;
        }

if old_client_map in c:
    c = c.replace(old_client_map, new_client_map, 1)
elif new_client_map not in c:
    raise SystemExit("cannot safely validate client ESYNC mappings")

server.write_text(s, encoding="utf-8")
client.write_text(c, encoding="utf-8")
print("Android ESYNC hardening applied:")
print("- PROTON_NO_ESYNC now disables ESYNC and selects Wine server-side synchronization")
print("- ESYNC memfd is created with sealing enabled and protected against shrinking")
print("- server validates memfd size before publishing/mapping chunks")
print("- client validates the received memfd and every mapped chunk before dereferencing")
PY
