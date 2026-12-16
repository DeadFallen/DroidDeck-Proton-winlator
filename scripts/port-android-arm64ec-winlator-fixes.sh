#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WINE="$ROOT/wine"

python3 - "$WINE" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
loader = root / "dlls/ntdll/unix/loader.c"
private = root / "dlls/ntdll/unix/unix_private.h"
protocol = root / "server/protocol.def"
shm_utils = root / "android/shm_utils/shm_utils.h"
server_inproc = root / "server/inproc_sync.c"
server_thread = root / "server/thread.c"
ntdll_sync = root / "dlls/ntdll/unix/sync.c"
signal = root / "dlls/ntdll/unix/signal_arm64.c"
thread = root / "dlls/ntdll/unix/thread.c"

for path in (loader, private, protocol, shm_utils, server_inproc, server_thread, ntdll_sync, signal, thread):
    if not path.is_file():
        raise SystemExit(f"missing expected Wine source file: {path}")

text = loader.read_text(encoding="utf-8")
old_arch = '    case IMAGE_FILE_MACHINE_AMD64: return "/x86_64-windows";'
new_arch = '''    case IMAGE_FILE_MACHINE_AMD64:
#ifdef __aarch64__
        /* Winlator ARM64EC stores the 64-bit Windows builtins in aarch64-windows. */
        return "/aarch64-windows";
#else
        return "/x86_64-windows";
#endif'''
if old_arch in text:
    text = text.replace(old_arch, new_arch, 1)
elif new_arch not in text:
    raise SystemExit("could not safely adapt get_pe_dir() for Winlator ARM64EC")

for value in ("0xff", "0"):
    old = f"    mallopt( M_PERTURB, {value} );"
    new = f"#ifdef M_PERTURB\n{old}\n#endif"
    if old in text:
        if text.count(old) != 1:
            raise SystemExit(f"unexpected number of mallopt(M_PERTURB, {value}) calls")
        text = text.replace(old, new, 1)
    elif new not in text:
        raise SystemExit(f"could not safely guard mallopt(M_PERTURB, {value})")

loader.write_text(text, encoding="utf-8")

# The Android FSYNC implementation carries a per-thread DRM sync handle.
# The pinned Proton source already has the newer thread-data layout, so port
# this one Android-only field without replacing the surrounding structure.
private_text = private.read_text(encoding="utf-8")
old_field = "    int                      *fsync_apc_futex;\n"
new_field = old_field + "#ifdef __ANDROID__\n    unsigned int              fsync_apc_drm_handle;\n#endif\n"
if old_field in private_text:
    if private_text.count(old_field) != 1:
        raise SystemExit("unexpected ntdll_thread_data fsync field count")
    private_text = private_text.replace(old_field, new_field, 1)
    private.write_text(private_text, encoding="utf-8")
elif "unsigned int              fsync_apc_drm_handle;" not in private_text:
    raise SystemExit("could not safely add Android FSYNC DRM handle to ntdll_thread_data")

# The Android protocol patch renames fsync_shm_idx to sync_shm_idx.
# The pinned Proton tree already has modern ESYNC handling; only adapt the
# shared field name and the Android DRM-syncobj FD handoff for FSYNC.
server_inproc_text = server_inproc.read_text(encoding="utf-8")
old_fsync_reply = "    else if (do_fsync()) reply->fsync_shm_idx = fsync_grab_shm_idx( fd );\n"
new_fsync_reply = """    else if (do_fsync())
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
if old_fsync_reply in server_inproc_text:
    server_inproc_text = server_inproc_text.replace(old_fsync_reply, new_fsync_reply, 1)
elif "fsync_drm_export_fd( fd )" not in server_inproc_text:
    raise SystemExit("could not safely port Android FSYNC syncobj export in server/inproc_sync.c")
server_inproc_text = server_inproc_text.replace("reply->fsync_shm_idx", "reply->sync_shm_idx")
server_inproc.write_text(server_inproc_text, encoding="utf-8")

server_thread_text = server_thread.read_text(encoding="utf-8")
old_alert_reply = "    else if (do_fsync()) reply->fsync_shm_idx = fd;\n"
new_alert_reply = """    else if (do_fsync())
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
if old_alert_reply in server_thread_text:
    server_thread_text = server_thread_text.replace(old_alert_reply, new_alert_reply, 1)
elif "fsync_drm_export_fd( fd )" not in server_thread_text:
    raise SystemExit("could not safely port Android FSYNC APC-alert syncobj export")
server_thread_text = server_thread_text.replace("reply->fsync_shm_idx", "reply->sync_shm_idx")
server_thread.write_text(server_thread_text, encoding="utf-8")

ntdll_sync_text = ntdll_sync.read_text(encoding="utf-8")
ntdll_sync_text = ntdll_sync_text.replace("reply->fsync_shm_idx", "reply->sync_shm_idx")
old_alert_client = """                if (do_fsync()) fd = reply->sync_shm_idx;
                else
"""
new_alert_client = """                if (do_fsync())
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
if old_alert_client in ntdll_sync_text:
    ntdll_sync_text = ntdll_sync_text.replace(old_alert_client, new_alert_client, 1)
elif "fsync_import_drm_fd( syncobj_fd )" not in ntdll_sync_text:
    raise SystemExit("could not safely port Android FSYNC APC-alert syncobj import")
ntdll_sync.write_text(ntdll_sync_text, encoding="utf-8")

# The older Android reference patch has an ESYNC marker from Wine 11.0.
# DroidDeck Proton 11.14 uses 0x7eadeeef in ntdll; keep the server protocol
# marker identical or the in-process ESYNC handshake will not match.
protocol_text = protocol.read_text(encoding="utf-8")
old_marker = "#define ESYNC_USED_BY_SERVER 0x7eadeeee"
new_marker = "#define ESYNC_USED_BY_SERVER 0x7eadeeef"
if old_marker in protocol_text:
    if protocol_text.count(old_marker) != 1:
        raise SystemExit("unexpected ESYNC server marker count")
    protocol_text = protocol_text.replace(old_marker, new_marker, 1)
    protocol.write_text(protocol_text, encoding="utf-8")
elif new_marker not in protocol_text:
    raise SystemExit("could not safely align the Android ESYNC server marker")

esync_header = (root / "dlls/ntdll/unix/esync.h").read_text(encoding="utf-8")
if new_marker not in protocol_text or "0x7eadeeef" not in esync_header:
    raise SystemExit("ESYNC client/server marker mismatch remains")

# TermuxFS headers enable nullability warnings; these pointers can be const.
shm_text = shm_utils.read_text(encoding="utf-8")
if shm_text.count("    char *tmpdir;") == 2:
    shm_text = shm_text.replace("    char *tmpdir;", "    const char *tmpdir;")
elif shm_text.count("    const char *tmpdir;") != 2:
    raise SystemExit("unexpected shm_utils tmpdir declarations")
shm_utils.write_text(shm_text, encoding="utf-8")

# These Android ARM64 context protections are already present in the pinned
# Proton Wine source. Fail closed if a future Wine pin drops them.
private_text = private.read_text(encoding="utf-8")
signal_text = signal.read_text(encoding="utf-8")
thread_text = thread.read_text(encoding="utf-8")
required = {
    "unix_private.h CPSR user mask": "static const ULONG cpsr_user_mask = 0xf620fc30;" in private_text,
    "Android FSYNC per-thread DRM handle": "unsigned int              fsync_apc_drm_handle;" in private_text,
    "ESYNC client/server marker aligned": "#define ESYNC_USED_BY_SERVER 0x7eadeeef" in protocol_text,
    "Winlator FSYNC protocol field and DRM handoff": "reply->sync_shm_idx" in server_inproc_text and "fsync_drm_export_fd( fd )" in server_inproc_text and "fsync_drm_export_fd( fd )" in server_thread_text and "fsync_import_drm_fd( syncobj_fd )" in ntdll_sync_text,
    "No stale FSYNC protocol field names": all("fsync_shm_idx" not in p.read_text(encoding="utf-8") for p in (server_inproc, server_thread, ntdll_sync, root / "dlls/ntdll/unix/fsync.c")),
    "signal context masks PSTATE": "PSTATE_sig(sigcontext) & cpsr_user_mask" in signal_text,
    "thread context masks ARM64 PSTATE": "to->ctl.arm64_regs.pstate = from->Cpsr & cpsr_user_mask;" in thread_text,
}
missing = [name for name, present in required.items() if not present]
if missing:
    raise SystemExit("Required Android ARM64 protections are absent: " + ", ".join(missing))

if 'case IMAGE_FILE_MACHINE_AMD64:\n#ifdef __aarch64__' not in text:
    raise SystemExit("Winlator ARM64EC PE directory adaptation did not persist")
if text.count("#ifdef M_PERTURB") < 2:
    raise SystemExit("Android M_PERTURB guards did not persist")

print("Applied/verified Winlator Android fixes:")
print("- ARM64EC AMD64 builtins resolve from aarch64-windows on AArch64")
print("- glibc-only M_PERTURB calls are guarded for Bionic")
print("- ARM64 CPSR/PSTATE user-mask protections are present in pinned Wine")
print("- Android FSYNC thread handle, ESYNC marker and DRM syncobj handoff are ported")
print("- Android shared-memory temp path pointers use const-correct types")
PY
