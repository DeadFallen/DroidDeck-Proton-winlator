#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
WINE="$TMP/wine"
mkdir -p "$WINE/server"

cat > "$WINE/server/fsync.c" <<'EOF'
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/syscall.h>
#ifndef __NR_futex_waitv
#define __NR_futex_waitv 449
#endif
int fsync_check_support(void)
{
#ifdef __linux__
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
grep -Fq 'getenv( "WINEFSYNC" )' "$WINE/server/fsync.c"
grep -Fq 'errno = 0;' "$WINE/server/fsync.c"
grep -Fq '__NR_futex_waitv, NULL, 0, 0, NULL, 0' "$WINE/server/fsync.c"
grep -Fq 'saved_errno == ENOSYS' "$WINE/server/fsync.c"
grep -Fq 'saved_errno == EPERM' "$WINE/server/fsync.c"
grep -Fq 'saved_errno == EACCES' "$WINE/server/fsync.c"
grep -Fq 'droiddeck-fsync: probe passed' "$WINE/server/fsync.c"

cc -Wall -Wextra -Werror -fsyntax-only "$WINE/server/fsync.c"
bash "$ROOT/scripts/port-android-fsync-probe-diagnostics.sh" "$WINE"
echo "Android FSYNC probe diagnostics tests passed."
