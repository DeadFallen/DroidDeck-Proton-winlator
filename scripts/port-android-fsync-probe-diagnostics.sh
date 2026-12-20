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


python3 - "$SOURCE" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text(encoding="utf-8")
signature = "static int drmsync_open_device(void)"
if signature not in source:
    raise SystemExit("missing Android drmsync_open_device(); refusing an unsafe edit")

def function_span(text, signature):
    start = text.index(signature)
    brace = text.index("{", start)
    depth = 0
    for pos in range(brace, len(text)):
        if text[pos] == "{":
            depth += 1
        elif text[pos] == "}":
            depth -= 1
            if depth == 0:
                return start, pos + 1
    raise SystemExit("unterminated drmsync_open_device()")

new = r'''static int drmsync_open_device(void)
{
    struct dirent *entry;
    unsigned long best_priority = ULONG_MAX;
    DIR *dir;
    int best_fd = -1;

    if (!(dir = opendir( "/dev/dri" )))
    {
        fprintf( stderr, "droiddeck-fsync: cannot open /dev/dri: %s\n", strerror(errno) );
        return -1;
    }

    while ((entry = readdir( dir )))
    {
        const char *suffix;
        unsigned long number, priority;
        char *end;
        char path[PATH_MAX];
        int fd, len, is_render;

        if (!strncmp( entry->d_name, "renderD", 7 ))
        {
            suffix = entry->d_name + 7;
            is_render = 1;
        }
        else if (!strncmp( entry->d_name, "card", 4 ))
        {
            suffix = entry->d_name + 4;
            is_render = 0;
        }
        else continue;

        if (!*suffix) continue;
        errno = 0;
        number = strtoul( suffix, &end, 10 );
        if (errno || *end) continue;
        if (is_render)
        {
            if (number < 128) continue;
            priority = number;             /* Prefer render nodes. */
        }
        else
        {
            priority = (1UL << (sizeof(unsigned long) * CHAR_BIT - 2)) + number;
        }
        if (priority >= best_priority) continue;

        len = snprintf( path, sizeof(path), "/dev/dri/%s", entry->d_name );
        if (len < 0 || (size_t)len >= sizeof(path)) continue;

        if ((fd = open( path, O_RDWR | O_CLOEXEC )) == -1)
        {
            fprintf( stderr, "droiddeck-fsync: open %s failed: %s\n", path, strerror(errno) );
            continue;
        }
        if (!drmsync_caps_ok( fd ))
        {
            fprintf( stderr, "droiddeck-fsync: %s lacks usable syncobj timeline capabilities\n", path );
            close( fd );
            continue;
        }

        fprintf( stderr, "droiddeck-fsync: selected DRM node %s\n", path );
        if (best_fd >= 0) close( best_fd );
        best_fd = fd;
        best_priority = priority;
    }

    closedir( dir );
    if (best_fd == -1)
        fprintf( stderr, "droiddeck-fsync: no accessible DRM node with syncobj timeline support\n" );
    return best_fd;
}'''

start, end = function_span(source, signature)
old = source[start:end]
if "droiddeck-fsync: selected DRM node" in old:
    if old != new:
        raise SystemExit("DRM discovery diagnostics marker exists but implementation differs")
    print("DRM renderD/card fallback already applied.")
else:
    source = source[:start] + new + source[end:]
    path.write_text(source, encoding="utf-8")
    print("DRM discovery now prefers renderD* and falls back to card*.")
PY
