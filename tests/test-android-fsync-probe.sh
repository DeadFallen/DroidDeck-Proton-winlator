#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
WINE="$TMP/wine"
mkdir -p "$WINE/server"

cat > "$WINE/server/fsync.c" <<'EOF'
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/types.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/syscall.h>
#ifndef __NR_futex_waitv
#define __NR_futex_waitv 449
#endif
static int drmsync_caps_ok(int fd) { (void)fd; return 0; }
static int drmsync_open_device(void)
{
    struct dirent *entry;
    unsigned long best_minor = ULONG_MAX;
    DIR *dir;
    int best_fd = -1;
    if (!(dir = opendir("/dev/dri"))) return -1;
    while ((entry = readdir(dir)))
    {
        if (strncmp(entry->d_name, "renderD", 7)) continue;
        if (best_minor == 0) continue;
    }
    closedir(dir);
    return best_fd;
}
int drmsync_probe_support(void) { int fd = drmsync_open_device(); if (fd >= 0) close(fd); return fd >= 0; }
int fsync_check_support(void)
{
#if defined(__ANDROID__)
    return getenv( "WINEFSYNC" ) && atoi(getenv( "WINEFSYNC" )) && drmsync_probe_support();
#elif defined(__linux__)
    syscall( __NR_futex_waitv, 0, 0, 0, 0, 0 );
    return getenv( "WINEFSYNC" ) && atoi(getenv( "WINEFSYNC" )) && errno != ENOSYS && errno != EPERM;
#else
    return 0;
#endif
}

static char shm_name[29];
int main(void) { return shm_name[0]; }
EOF

bash "$ROOT/scripts/port-android-fsync-probe-diagnostics.sh" "$WINE"

grep -Fq 'DROIDDECK_FSYNC_PROBE' "$WINE/server/fsync.c"
grep -Fq 'drmsync_probe_support()' "$WINE/server/fsync.c"
grep -Fq 'Android DRM syncobj timeline probe' "$WINE/server/fsync.c"
grep -Fq 'futex_waitv unavailable' "$WINE/server/fsync.c"
grep -Fq 'saved_errno == EACCES' "$WINE/server/fsync.c"
grep -Fq 'card' "$WINE/server/fsync.c"
grep -Fq 'droiddeck-fsync: selected DRM node' "$WINE/server/fsync.c"
grep -Fq 'open %s failed' "$WINE/server/fsync.c"

cc -Wall -Wextra -Werror -D__ANDROID__ "$WINE/server/fsync.c" -o "$TMP/fsync-android-probe"
WINEFSYNC=0 "$TMP/fsync-android-probe"
WINEFSYNC=1 "$TMP/fsync-android-probe"
cc -Wall -Wextra -Werror -fsyntax-only "$WINE/server/fsync.c"
bash "$ROOT/scripts/port-android-fsync-probe-diagnostics.sh" "$WINE"
echo "Android FSYNC probe diagnostics tests passed."
