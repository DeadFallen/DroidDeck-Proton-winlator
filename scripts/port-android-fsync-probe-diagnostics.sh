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
end = "\n#endif\n}"
if start not in source or end not in source:
    raise SystemExit("unrecognized fsync_check_support() layout; refusing an unsafe edit")

new = r'''/* DROIDDECK_FSYNC_PROBE */
int fsync_check_support(void)
{
#if defined(__ANDROID__)
    const char *env = getenv( "WINEFSYNC" );
    int supported;
    int saved_errno;

    if (!env || !atoi( env ))
    {
        fprintf( stderr, "droiddeck-fsync: disabled (WINEFSYNC=%s)\n", env ? env : "unset" );
        return 0;
    }

    /* Android's Wine port waits through DRM timeline syncobjs, not futex_waitv. */
    errno = 0;
    supported = drmsync_probe_support();
    saved_errno = errno;
    fprintf( stderr, "droiddeck-fsync: Android DRM syncobj timeline probe %s (errno=%d)\n",
             supported ? "passed" : "failed", saved_errno );
    return supported;
#elif defined(__linux__)
    const char *env = getenv( "WINEFSYNC" );
    long ret;
    int saved_errno;

    if (!env || !atoi( env ))
    {
        fprintf( stderr, "droiddeck-fsync: disabled (WINEFSYNC=%s)\n", env ? env : "unset" );
        return 0;
    }

    errno = 0;
    ret = syscall( __NR_futex_waitv, NULL, 0, 0, NULL, 0 );
    saved_errno = errno;
    if (ret == -1 && (saved_errno == ENOSYS || saved_errno == EPERM || saved_errno == EACCES))
    {
        fprintf( stderr, "droiddeck-fsync: futex_waitv unavailable (errno=%d)\n", saved_errno );
        return 0;
    }

    fprintf( stderr, "droiddeck-fsync: futex_waitv probe passed (ret=%ld errno=%d)\n", ret, saved_errno );
    return 1;
#else
    fprintf( stderr, "droiddeck-fsync: unavailable (non-Linux target)\n" );
    return 0;
#endif
}'''
if "DROIDDECK_FSYNC_PROBE" in source:
    if new not in source:
        raise SystemExit("FSYNC diagnostics marker exists but implementation differs")
    print("Android FSYNC probe diagnostics already applied.")
else:
    start_at = source.index(start)
    end_at = source.index(end, start_at) + len(end)
    old = source[start_at:end_at]
    source = source.replace(old, new, 1)
    path.write_text(source, encoding="utf-8")
    print("Android FSYNC probe diagnostics applied.")
PY
