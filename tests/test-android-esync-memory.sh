#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

WINE="$TMP/wine"
mkdir -p "$WINE/server" "$WINE/dlls/ntdll/unix"

cat > "$WINE/server/esync.c" <<'EOF'
#include <errno.h>
#include <unistd.h>
static int shm_fd = -1;
static unsigned int shm_chunks;
static void *chunks[8];
static void *free_map;
static unsigned int free_words;
static int map_chunk(unsigned int chunk)
{
    if (chunk >= shm_chunks)
    {
        if (ftruncate( shm_fd, (off_t)(chunk + 1) * ESYNC_CHUNK_SIZE ) == -1)
        {
            perror( "droiddeck-esync: ftruncate" );
            return NULL;
        }
        shm_chunks = chunk + 1;
    }
    return chunks[chunk];
}
int esync_init(void)
{
    const char *env = getenv( "WINEESYNC" );
    struct rlimit limit;
    int probe;
    if (!env || !atoi( env )) return 0;
    if ((shm_fd = memfd_create( "droiddeck-esync", MFD_CLOEXEC )) == -1)
        return 0;
    free_words = 64;
    if (!(free_map = malloc( free_words * sizeof(*free_map) )) || !map_chunk( 0 ))
    {
        free( free_map );
        free_map = NULL;
        free_words = 0;
        close( shm_fd );
        shm_fd = -1;
        return 0;
    }
    memset( free_map, 0xff, free_words * sizeof(*free_map) );
    return 1;
}
EOF

cat > "$WINE/dlls/ntdll/unix/esync.c" <<'EOF'
#include <errno.h>
#include <sys/mman.h>
#include <unistd.h>
#define ESYNC_CHUNK_SIZE 0x10000
#define ESYNC_PER_CHUNK 4096
#define ESYNC_CHUNKS 8192
static int shm_fd = -1;
static void *chunks[ESYNC_CHUNKS];
void esync_init( int fd )
{
    shm_fd = fd;
}
static struct esync_slot *get_slot( unsigned int idx )
{
    unsigned int chunk = idx / ESYNC_PER_CHUNK;
    void *base, *addr;
    if (!idx || chunk >= ESYNC_CHUNKS) return NULL;
    if (!(base = __atomic_load_n( &chunks[chunk], __ATOMIC_ACQUIRE )))
    {
        addr = mmap( NULL, ESYNC_CHUNK_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd,
                     (off_t)chunk * ESYNC_CHUNK_SIZE );
        if (addr == MAP_FAILED) return NULL;
        base = addr;
    }
    return (struct esync_slot *)((char *)base + (idx % ESYNC_PER_CHUNK) * 16);
}
EOF

bash "$ROOT/scripts/port-android-esync-bionic-fixes.sh" "$WINE"

grep -Fq 'MFD_CLOEXEC | MFD_ALLOW_SEALING' "$WINE/server/esync.c"
grep -Fq 'F_ADD_SEALS, F_SEAL_SHRINK' "$WINE/server/esync.c"
grep -Fq 'PROTON_NO_ESYNC' "$WINE/server/esync.c"
grep -Fq 'fstat( shm_fd, &st )' "$WINE/server/esync.c"
grep -Fq 'fstat( fd, &st )' "$WINE/dlls/ntdll/unix/esync.c"
grep -Fq 'shared memfd truncated before slot' "$WINE/dlls/ntdll/unix/esync.c"

# Verify the host kernel supports the exact grow-only memfd invariant used by
# the Android port: shrinking is rejected, while the initial mapped size stays.
cat > "$TMP/seal-test.c" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
int main(void)
{
    struct stat st;
    int fd = memfd_create("esync-seal-test", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (fd < 0 || ftruncate(fd, 65536) || fcntl(fd, F_ADD_SEALS, F_SEAL_SHRINK))
        return 1;
    errno = 0;
    if (!ftruncate(fd, 0) || errno != EPERM) return 2;
    if (fstat(fd, &st) || st.st_size != 65536) return 3;
    close(fd);
    return 0;
}
EOF
cc -Wall -Wextra -Werror "$TMP/seal-test.c" -o "$TMP/seal-test"
"$TMP/seal-test"

echo "Android ESYNC memfd hardening tests passed."
