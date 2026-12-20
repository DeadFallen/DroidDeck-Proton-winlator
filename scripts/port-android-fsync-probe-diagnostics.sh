#!/usr/bin/env bash
set -euo pipefail

WINE="${1:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../wine" && pwd)}"
SOURCE="$WINE/server/fsync.c"

[[ -f "$SOURCE" ]] || { echo "missing FSYNC source: $SOURCE" >&2; exit 2; }

python3 - "$SOURCE" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text(encoding="utf-8")

start = "int fsync_check_support(void)\n{"
end = "\n}\n\nstatic char shm_name[29];"
if start not in source or end not in source:
    raise SystemExit("unrecognized fsync_check_support() layout; refusing an unsafe edit")

old = source[source.index(start):source.index(end, source.index(start)) + 2]
new = r'''int fsync_check_support(void)
{
#ifdef __linux__
    const char *env = getenv( "WINEFSYNC" );
    long ret;
    int saved_errno;

    if (!env || !atoi( env ))
    {
        fprintf( stderr, "droiddeck-fsync: disabled (WINEFSYNC=%s)\\n", env ? env : "unset" );
        return 0;
    }

    /* A zero-waiter call must fail with EINVAL on a kernel that implements
     * futex_waitv. ENOSYS means absent; EPERM/EACCES usually means seccomp. */
    errno = 0;
    ret = syscall( __NR_futex_waitv, NULL, 0, 0, NULL, 0 );
    saved_errno = errno;

    if (ret == -1 && (saved_errno == ENOSYS || saved_errno == EPERM || saved_errno == EACCES))
    {
        fprintf( stderr, "droiddeck-fsync: unavailable (futex_waitv errno=%d)\\n", saved_errno );
        return 0;
    }

    fprintf( stderr, "droiddeck-fsync: probe passed (futex_waitv ret=%ld errno=%d); enabling\\n",
             ret, saved_errno );
    return 1;
#else
    fprintf( stderr, "droiddeck-fsync: unavailable (non-Linux target)\\n" );
    return 0;
#endif
}'''
if "DROIDDECK_FSYNC_PROBE" in source:
    if new not in source:
        raise SystemExit("FSYNC diagnostics marker exists but implementation differs")
    print("Android FSYNC probe diagnostics already applied.")
else:
    source = source.replace(old, new, 1)
    source = source.replace("int fsync_check_support(void)", "/* DROIDDECK_FSYNC_PROBE */\nint fsync_check_support(void)", 1)
    path.write_text(source, encoding="utf-8")
    print("Android FSYNC probe diagnostics applied.")
PY
