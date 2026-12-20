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
pulse = root / "dlls/winepulse.drv/pulse.c"
keyboard = root / "dlls/winex11.drv/keyboard.c"
x11drv_h = root / "dlls/winex11.drv/x11drv.h"
x11drv_main = root / "dlls/winex11.drv/x11drv_main.c"
virtual = root / "dlls/ntdll/unix/virtual.c"
signal = root / "dlls/ntdll/unix/signal_arm64.c"
thread = root / "dlls/ntdll/unix/thread.c"
configure = root / "configure.ac"
mmdevapi = root / "dlls/mmdevapi/main.c"
aaudio_makefile = root / "dlls/wineaaudio.drv/Makefile.in"
opengl = root / "dlls/win32u/opengl.c"

for path in (loader, private, protocol, shm_utils, server_inproc, server_thread, ntdll_sync, pulse, keyboard, x11drv_h, x11drv_main, virtual, signal, thread, configure, mmdevapi, aaudio_makefile, opengl):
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

# Wine 11.19 moved past the old Android configure patch context. Port its
# AAudio detection explicitly so the already-present wineaaudio driver is built
# against the NDK's AAudio API instead of silently disappearing.
configure_text = configure.read_text(encoding="utf-8")
aaudio_makefile_text = aaudio_makefile.read_text(encoding="utf-8")
android_case = "    enable_wineandroid_drv=${enable_wineandroid_drv:-yes}\n"
aaudio_case = android_case + "    enable_wineaaudio_drv=${enable_wineaaudio_drv:-yes}\n"
if android_case in configure_text:
    configure_text = configure_text.replace(android_case, aaudio_case, 1)
elif aaudio_case not in configure_text:
    raise SystemExit("could not enable the AAudio driver for Android targets")

default_audio = "enable_winecoreaudio_drv=${enable_winecoreaudio_drv:-no}\n"
aaudio_default = "enable_wineaaudio_drv=${enable_wineaaudio_drv:-no}\n" + default_audio
if default_audio in configure_text and "enable_wineaaudio_drv=${enable_wineaaudio_drv:-no}" not in configure_text:
    configure_text = configure_text.replace(default_audio, aaudio_default, 1)

pulse_anchor = "dnl **** Check for PulseAudio ****\n"
aaudio_check = """dnl **** Check for Android AAudio ****
AAUDIO_LIBS=""
case $host_os in
  linux-android*)
    AC_CHECK_HEADER([aaudio/AAudio.h],
        [AC_CHECK_LIB(aaudio, AAudio_createStreamBuilder,
            [AAUDIO_LIBS="-laaudio"],
            [enable_wineaaudio_drv=no])],
        [enable_wineaaudio_drv=no])
    ;;
esac
AC_SUBST(AAUDIO_LIBS)

"""
if pulse_anchor in configure_text and "dnl **** Check for Android AAudio ****" not in configure_text:
    configure_text = configure_text.replace(pulse_anchor, aaudio_check + pulse_anchor, 1)

old_sound_vars = "$enable_winealsa_drv$enable_winecoreaudio_drv$enable_winepulse_drv$enable_wineoss_drv$enable_wineandroid_drv$enable_winepipewire_drv"
new_sound_vars = "$enable_wineaaudio_drv" + old_sound_vars
old_sound_gate = 'if test "x' + old_sound_vars + '" = xnononononono -a'
new_sound_gate = 'if test "x' + new_sound_vars + '" = xnonononononono -a'
if old_sound_gate in configure_text:
    configure_text = configure_text.replace(old_sound_gate, new_sound_gate, 1)
elif new_sound_gate not in configure_text:
    raise SystemExit("could not include AAudio in Wine's sound-system availability check")

makefile_anchor = "WINE_CONFIG_MAKEFILE(dlls/winealsa.drv)\n"
makefile_add = makefile_anchor + "WINE_CONFIG_MAKEFILE(dlls/wineaaudio.drv)\n"
if makefile_anchor in configure_text and "WINE_CONFIG_MAKEFILE(dlls/wineaaudio.drv)" not in configure_text:
    configure_text = configure_text.replace(makefile_anchor, makefile_add, 1)
if "WINE_CONFIG_MAKEFILE(dlls/wineaaudio.drv)" not in configure_text or "AAUDIO_LIBS" not in configure_text:
    raise SystemExit("Android AAudio configure integration is incomplete")
configure.write_text(configure_text, encoding="utf-8")

# The 11.19 branch already supports WINE_AUDIO_DRIVER, but lacks the
# Android reference's explicit "none" handling and overlong-value warning.
mmdevapi_text = mmdevapi.read_text(encoding="utf-8")
env_start = mmdevapi_text.find('    env_len = GetEnvironmentVariableW(L"WINE_AUDIO_DRIVER", reg_list, ARRAY_SIZE(reg_list));')
trace_start = mmdevapi_text.find('    TRACE("Loading driver list %s\\n", wine_dbgstr_w(driver_list));', env_start)
if env_start < 0 or trace_start < 0:
    raise SystemExit("could not locate Wine 11.19 WINE_AUDIO_DRIVER selection block")
new_audio_selection = """    env_len = GetEnvironmentVariableW(L"WINE_AUDIO_DRIVER", reg_list, ARRAY_SIZE(reg_list));
    if (env_len && env_len < ARRAY_SIZE(reg_list))
    {
        if (!wcscmp(reg_list, L"none"))
        {
            TRACE("WINE_AUDIO_DRIVER explicitly disabled audio\\n");
            return TRUE;
        }
        driver_list = reg_list;
    }
    else
    {
        if (env_len >= ARRAY_SIZE(reg_list))
            WARN("Ignoring overlong WINE_AUDIO_DRIVER value\\n");

        if (RegOpenKeyW(HKEY_CURRENT_USER, drv_keyW, &key) == ERROR_SUCCESS)
        {
            DWORD size = sizeof(reg_list);

            if (RegQueryValueExW(key, L"Audio", 0, NULL, (BYTE *)reg_list, &size) == ERROR_SUCCESS)
            {
                if (reg_list[0] == L'\\0')
                {
                    TRACE("User explicitly chose no driver\\n");
                    RegCloseKey(key);
                    return TRUE;
                }
                driver_list = reg_list;
            }
            RegCloseKey(key);
        }
    }

"""
if "WINE_AUDIO_DRIVER explicitly disabled audio" not in mmdevapi_text:
    mmdevapi_text = mmdevapi_text[:env_start] + new_audio_selection + mmdevapi_text[trace_start:]
    mmdevapi.write_text(mmdevapi_text, encoding="utf-8")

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

# Bionic does not implement the robust/priority-inheritance mutex behavior
# used by WinePulse's Linux path. Keep the ordinary mutex fallback on Android.
pulse_text = pulse.read_text(encoding="utf-8")
old_mutex_attrs = """    pthread_mutexattr_init(&attr);
    pthread_mutexattr_setprotocol(&attr, PTHREAD_PRIO_INHERIT);
    pthread_mutexattr_setrobust(&attr, PTHREAD_MUTEX_ROBUST);
"""
new_mutex_attrs = """    pthread_mutexattr_init(&attr);
#ifndef __ANDROID__
    pthread_mutexattr_setprotocol(&attr, PTHREAD_PRIO_INHERIT);
    pthread_mutexattr_setrobust(&attr, PTHREAD_MUTEX_ROBUST);
#endif
"""
if old_mutex_attrs in pulse_text:
    pulse_text = pulse_text.replace(old_mutex_attrs, new_mutex_attrs, 1)
elif new_mutex_attrs not in pulse_text:
    raise SystemExit("could not safely port Android WinePulse mutex attributes")

old_pulse_loop = """    pthread_cleanup_push(pulse_main_loop_thread_cleanup, NULL);
    pa_mainloop_run(pulse_ml, &ret);
    pthread_cleanup_pop(0);
"""
new_pulse_loop = """#ifdef __ANDROID__
    pa_mainloop_run(pulse_ml, &ret);
#else
    pthread_cleanup_push(pulse_main_loop_thread_cleanup, NULL);
    pa_mainloop_run(pulse_ml, &ret);
    pthread_cleanup_pop(0);
#endif
"""
if old_pulse_loop in pulse_text:
    pulse_text = pulse_text.replace(old_pulse_loop, new_pulse_loop, 1)
elif new_pulse_loop not in pulse_text:
    raise SystemExit("could not safely port Android WinePulse main loop")

old_period_event = """    period->time_event = pa_context_rttime_new(pulse_ctx, period->timer_last_time,
            pa_streams_timer_cb, period);
    api = pa_mainloop_get_api(pulse_ml);
"""
new_period_event = """    period->time_event = pa_context_rttime_new(pulse_ctx, period->timer_last_time,
            pa_streams_timer_cb, period);
    if (!period->time_event)
    {
        WARN("Failed to create PulseAudio timer event; disabling period callbacks for this stream\\n");
        list_remove(&stream->period_entry);
        list_remove(&period->entry);
        stream->period = NULL;
        free(period->device);
        free(period);
        return;
    }
    api = pa_mainloop_get_api(pulse_ml);
"""
if old_period_event in pulse_text:
    pulse_text = pulse_text.replace(old_period_event, new_period_event, 1)
elif "Failed to create PulseAudio timer event" not in pulse_text:
    raise SystemExit("could not safely add WinePulse timer-event failure handling")
pulse.write_text(pulse_text, encoding="utf-8")

# Port the generic EGL/OpenGL fixes from the Android reference without its
# unrelated native Android direct-present bridge.
opengl_text = opengl.read_text(encoding="utf-8")
if "#include <stdlib.h>" not in opengl_text:
    include_anchor = "#include <dlfcn.h>\n"
    if include_anchor not in opengl_text:
        raise SystemExit("could not locate win32u OpenGL include insertion point")
    opengl_text = opengl_text.replace(include_anchor, include_anchor + "#include <stdlib.h>\n", 1)

old_egl_vars = "    const char *extensions, *env;\n"
new_egl_vars = "    const char *extensions, *env, *library;\n"
if old_egl_vars in opengl_text:
    opengl_text = opengl_text.replace(old_egl_vars, new_egl_vars, 1)
elif new_egl_vars not in opengl_text:
    raise SystemExit("could not locate win32u EGL library selection variables")

old_egl_load = '''    if (!(funcs->egl_handle = dlopen( SONAME_LIBEGL, RTLD_NOW | RTLD_GLOBAL )))
    {
        ERR( "Failed to load %s: %s\\n", SONAME_LIBEGL, dlerror() );
        return FALSE;
    }
'''
new_egl_load = '''    library = getenv( "WINE_EGL_LIBRARY" );
    if (!library || !*library) library = SONAME_LIBEGL;
    if (!(funcs->egl_handle = dlopen( library, RTLD_NOW | RTLD_GLOBAL )))
    {
        ERR( "Failed to load EGL library %s: %s\\n", library, dlerror() );
        return FALSE;
    }
'''
if old_egl_load in opengl_text:
    opengl_text = opengl_text.replace(old_egl_load, new_egl_load, 1)
elif 'library = getenv( "WINE_EGL_LIBRARY" );' not in opengl_text:
    raise SystemExit("could not safely add optional WINE_EGL_LIBRARY selection")

old_make_current = '''    TRACE( "draw %s, read %s, context %p\\n", debugstr_opengl_drawable( draw ), debugstr_opengl_drawable( read ), context );

    ret = funcs->p_eglMakeCurrent( egl->display, context ? draw->surface : EGL_NO_SURFACE, context ? read->surface : EGL_NO_SURFACE, context );
'''
new_make_current = '''    TRACE( "draw %s, read %s, context %p\\n", debugstr_opengl_drawable( draw ), debugstr_opengl_drawable( read ), context );

    if (!funcs->p_eglBindAPI( EGL_OPENGL_API ))
        return FALSE;

    ret = funcs->p_eglMakeCurrent( egl->display, context ? draw->surface : EGL_NO_SURFACE, context ? read->surface : EGL_NO_SURFACE, context );
'''
if old_make_current in opengl_text:
    opengl_text = opengl_text.replace(old_make_current, new_make_current, 1)
elif "if (!funcs->p_eglBindAPI( EGL_OPENGL_API ))" not in opengl_text:
    raise SystemExit("could not safely bind the OpenGL API before EGL make-current")

old_texture_query = "                funcs->p_glGetIntegerv( GL_TEXTURE_2D, &prev_texture );"
new_texture_query = "                funcs->p_glGetIntegerv( GL_TEXTURE_BINDING_2D, &prev_texture );"
if old_texture_query in opengl_text:
    opengl_text = opengl_text.replace(old_texture_query, new_texture_query, 1)
elif new_texture_query not in opengl_text:
    raise SystemExit("could not fix the invalid GL_TEXTURE_2D state query")
opengl.write_text(opengl_text, encoding="utf-8")
# Android's usable user virtual-address range is smaller than the generic
# Linux 64-bit limit, and userfaultfd write-watch is not available to apps.
virtual_text = virtual.read_text(encoding="utf-8")
old_va_limits = """#ifdef _WIN64
static void *address_space_limit = (void *)0x7fffffff0000;  /* top of the total available address space */
static void *user_space_limit    = (void *)0x7fffffff0000;  /* top of the user address space */
static void *working_set_limit   = (void *)0x7fffffff0000;  /* top of the current working set */
#else
"""
new_va_limits = """#ifdef _WIN64
#ifdef __ANDROID__
static void *address_space_limit = (void *)0x7fffff0000;    /* Android user VA limit */
static void *user_space_limit    = (void *)0x7fffff0000;
static void *working_set_limit   = (void *)0x7fffff0000;
#else
static void *address_space_limit = (void *)0x7fffffff0000;  /* top of the total available address space */
static void *user_space_limit    = (void *)0x7fffffff0000;  /* top of the user address space */
static void *working_set_limit   = (void *)0x7fffffff0000;  /* top of the current working set */
#endif
#else
"""
if old_va_limits in virtual_text:
    virtual_text = virtual_text.replace(old_va_limits, new_va_limits, 1)
elif "0x7fffff0000" not in virtual_text:
    raise SystemExit("could not safely apply Android virtual-address limits")

old_writewatch_init = """static void kernel_writewatch_init(void)
{
    struct uffdio_api uffdio_api;

    uffd_fd = syscall( __NR_userfaultfd, O_CLOEXEC | O_NONBLOCK | UFFD_USER_MODE_ONLY );
    if (uffd_fd == -1) return;

    uffdio_api.api = UFFD_API;
    uffdio_api.features = UFFD_FEATURE_WP_ASYNC | UFFD_FEATURE_WP_UNPOPULATED;
    if (ioctl( uffd_fd, UFFDIO_API, &uffdio_api ) || uffdio_api.api != UFFD_API)
    {
        close( uffd_fd );
        return;
    }
    pagemap_fd = open( "/proc/self/pagemap", O_CLOEXEC | O_RDONLY );
    if (pagemap_fd == -1)
    {
        ERR( "Error opening /proc/self/pagemap.\\n" );
        close( uffd_fd );
        return;
    }
    use_kernel_writewatch = 1;
    TRACE( "Using kernel write watches.\\n" );
}
"""
new_writewatch_init = """static void kernel_writewatch_init(void)
{
#ifdef __ANDROID__
    TRACE( "Kernel writewatches are not supported on Android.\\n" );
    use_kernel_writewatch = 0;
#else
    struct uffdio_api uffdio_api;

    uffd_fd = syscall( __NR_userfaultfd, O_CLOEXEC | O_NONBLOCK | UFFD_USER_MODE_ONLY );
    if (uffd_fd == -1) return;

    uffdio_api.api = UFFD_API;
    uffdio_api.features = UFFD_FEATURE_WP_ASYNC | UFFD_FEATURE_WP_UNPOPULATED;
    if (ioctl( uffd_fd, UFFDIO_API, &uffdio_api ) || uffdio_api.api != UFFD_API)
    {
        close( uffd_fd );
        return;
    }
    pagemap_fd = open( "/proc/self/pagemap", O_CLOEXEC | O_RDONLY );
    if (pagemap_fd == -1)
    {
        ERR( "Error opening /proc/self/pagemap.\\n" );
        close( uffd_fd );
        return;
    }
    use_kernel_writewatch = 1;
    TRACE( "Using kernel write watches.\\n" );
#endif
}
"""
if old_writewatch_init in virtual_text:
    virtual_text = virtual_text.replace(old_writewatch_init, new_writewatch_init, 1)
elif "Kernel writewatches are not supported on Android" not in virtual_text:
    raise SystemExit("could not safely disable Android userfaultfd write-watch")
virtual.write_text(virtual_text, encoding="utf-8")

# Winlator's Android X server may not expose XKB. Cache the core keyboard
# mapping and use XGetKeyboardMapping rather than the XKB extension.
keyboard_text = keyboard.read_text(encoding="utf-8")
keyboard_text = keyboard_text.replace("#include <X11/XKBlib.h>\n", "")
if "static KeySym *key_mapping;" not in keyboard_text:
    old_decl = "static int min_keycode, max_keycode, keysyms_per_keycode;\n"
    if old_decl not in keyboard_text:
        raise SystemExit("could not locate X11 keyboard mapping declarations")
    keyboard_text = keyboard_text.replace(old_decl, old_decl + "static KeySym *key_mapping;\n", 1)
helper = """static inline KeySym keycode_to_keysym( Display *display, KeyCode keycode, int index )
{
    return key_mapping[(keycode - min_keycode) * keysyms_per_keycode + index];
}

"""
if "static inline KeySym keycode_to_keysym" not in keyboard_text:
    anchor = "static WORD EVENT_event_to_vkey( XIC xic, XKeyEvent *e)"
    if anchor not in keyboard_text:
        raise SystemExit("could not locate X11 keyboard event helper insertion point")
    keyboard_text = keyboard_text.replace(anchor, helper + anchor, 1)

keyboard_text = keyboard_text.replace(
    "XkbKeycodeToKeysym( display, keyc, 0, i )",
    "keycode_to_keysym( display, keyc, i )"
)
keyboard_text = keyboard_text.replace(
    "XkbKeycodeToKeysym( display, *kcp, 0, k )",
    "keycode_to_keysym( display, *kcp, k )"
)
keyboard_text = keyboard_text.replace(
    "XkbKeycodeToKeysym( display, keyc, 0, 0 )",
    "keycode_to_keysym( display, keyc, 0 )"
)
keyboard_text = keyboard_text.replace(
    "XkbKeycodeToKeysym( display, keycode, 0, index )",
    "keycode_to_keysym( display, keycode, index )"
)

old_mapping = "    XFree( XGetKeyboardMapping( display, min_keycode, max_keycode + 1 - min_keycode, &keysyms_per_keycode ) );\n"
new_mapping = """    if (key_mapping) XFree( key_mapping );
    key_mapping = XGetKeyboardMapping( display, min_keycode, max_keycode + 1 - min_keycode, &keysyms_per_keycode );
"""
if old_mapping in keyboard_text:
    keyboard_text = keyboard_text.replace(old_mapping, new_mapping, 1)
elif "key_mapping = XGetKeyboardMapping" not in keyboard_text:
    raise SystemExit("could not safely retain the X11 core keyboard mapping")

old_xkb_trace = """        if (TRACE_ON(keyboard))
        {
            char buf[32];
            WCHAR bufW[32];
            int len, lenW;
            KeySym orig_keysym = keysym;
            len = XkbTranslateKeySym(display, &keysym, 0, buf, sizeof(buf), NULL);
            lenW = ntdll_umbstowcs(buf, len, bufW, ARRAY_SIZE(bufW));
            if (lenW < ARRAY_SIZE(bufW))
                bufW[lenW] = 0;
            TRACE("keycode %u, index %d, orig_keysym 0x%04lx, keysym 0x%04lx, buf %s, bufW %s\\n",
                    keyc, i, orig_keysym, keysym, debugstr_a(buf), debugstr_w(bufW));
        }
"""
if old_xkb_trace in keyboard_text:
    keyboard_text = keyboard_text.replace(old_xkb_trace, "", 1)
# Wine 11.19 also queries lock modifiers through XKB. Use core X11 state
# so the Android build does not need XKB headers or extension linkage.
old_xkb_state = "    struct x11drv_thread_data *thread_data = x11drv_thread_data();\n    XkbStateRec xkb_state;\n"
new_xkb_state = "    struct x11drv_thread_data *thread_data = x11drv_thread_data();\n"
if old_xkb_state in keyboard_text:
    keyboard_text = keyboard_text.replace(old_xkb_state, new_xkb_state, 1)
elif "XkbStateRec" in keyboard_text:
    raise SystemExit("could not safely remove the XKB state declaration")

old_lock_state = """    /* An application gaining focus sees the current lock key toggles, as on
     * Windows. Left out of sync, update_lock_state would send a lock key press
     * with the next key event, which applications take for a real keystroke. */
    if (XkbGetState( event->xany.display, XkbUseCoreKbd, &xkb_state ) == Success)
    {
        const struct { BYTE vkey; unsigned int mask; } locks[] =
        {
            { VK_CAPITAL, LockMask },
            { VK_NUMLOCK, NumLockMask },
            { VK_SCROLL, ScrollLockMask },
        };

        for (i = 0; i < ARRAY_SIZE(locks); i++)
        {
            if (!locks[i].mask) continue;
            if (!(keystate[locks[i].vkey] & 0x01) == !(xkb_state.locked_mods & locks[i].mask)) continue;
            TRACE( "Adjusting toggle state for vkey %#.2x. State before %#.2x\\n",
                   locks[i].vkey, keystate[locks[i].vkey] );
            keystate[locks[i].vkey] ^= 0x01;
            changed = TRUE;
        }
    }
"""
new_lock_state = """    /* An application gaining focus sees the current lock key toggles, as on
     * Windows. Query the core X11 modifier state instead of depending on XKB. */
    {
        Window root, child;
        int root_x, root_y, win_x, win_y;
        unsigned int modifier_state;
        const struct { BYTE vkey; unsigned int mask; } locks[] =
        {
            { VK_CAPITAL, LockMask },
            { VK_NUMLOCK, NumLockMask },
            { VK_SCROLL, ScrollLockMask },
        };

        if (XQueryPointer( event->xany.display, DefaultRootWindow( event->xany.display ),
                          &root, &child, &root_x, &root_y, &win_x, &win_y, &modifier_state ))
        {
            for (i = 0; i < ARRAY_SIZE(locks); i++)
            {
                if (!locks[i].mask) continue;
                if (!(keystate[locks[i].vkey] & 0x01) == !(modifier_state & locks[i].mask)) continue;
                TRACE( "Adjusting toggle state for vkey %#.2x. State before %#.2x\\n",
                       locks[i].vkey, keystate[locks[i].vkey] );
                keystate[locks[i].vkey] ^= 0x01;
                changed = TRUE;
            }
        }
    }
"""
if old_lock_state in keyboard_text:
    keyboard_text = keyboard_text.replace(old_lock_state, new_lock_state, 1)
elif "XkbGetState" in keyboard_text or "XkbStateRec" in keyboard_text:
    raise SystemExit("could not safely replace the remaining XKB lock-state query")
if "XkbKeycodeToKeysym" in keyboard_text or "XkbTranslateKeySym" in keyboard_text:
    raise SystemExit("XKB extension calls remain in Android keyboard port")
keyboard.write_text(keyboard_text, encoding="utf-8")

# The Android window bridge consumes _NET_WM_HWND; keep the atom enum and
# atom-name table in lockstep with the already-applied window.c patch.
enum_anchor = "    XATOM_text_uri_list,\n"
enum_add = enum_anchor + "#ifdef __ANDROID__\n    XATOM__NET_WM_HWND,\n#endif\n"
h_text = x11drv_h.read_text(encoding="utf-8")
if "XATOM__NET_WM_HWND" not in h_text:
    if enum_anchor not in h_text:
        raise SystemExit("could not locate X11 atom enum insertion point")
    h_text = h_text.replace(enum_anchor, enum_add, 1)
x11drv_h.write_text(h_text, encoding="utf-8")

name_anchor = '    "text/uri-list",\n'
name_add = name_anchor + '#ifdef __ANDROID__\n    "_NET_WM_HWND",\n#endif\n'
main_text = x11drv_main.read_text(encoding="utf-8")
if '"_NET_WM_HWND"' not in main_text:
    if name_anchor not in main_text:
        raise SystemExit("could not locate X11 atom-name insertion point")
    main_text = main_text.replace(name_anchor, name_add, 1)
x11drv_main.write_text(main_text, encoding="utf-8")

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
    "Android WinePulse Bionic adaptations": "#ifndef __ANDROID__" in pulse_text and "Failed to create PulseAudio timer event" in pulse_text,
    "X11 keyboard does not require XKB": all(token not in keyboard_text for token in ("XkbKeycodeToKeysym", "XkbTranslateKeySym", "XkbGetState", "XkbStateRec", "XkbUseCoreKbd")) and "keycode_to_keysym" in keyboard_text and "XQueryPointer" in keyboard_text,
    "Android window atom is registered": "XATOM__NET_WM_HWND" in h_text and '"_NET_WM_HWND"' in main_text,
    "Android virtual-address and writewatch limits": "0x7fffff0000" in virtual_text and "Kernel writewatches are not supported on Android" in virtual_text,
    "signal context masks PSTATE": "PSTATE_sig(sigcontext) & cpsr_user_mask" in signal_text,
    "thread context masks ARM64 PSTATE": "to->ctl.arm64_regs.pstate = from->Cpsr & cpsr_user_mask;" in thread_text,
    "Android AAudio configure and driver": "dnl **** Check for Android AAudio ****" in configure_text and "WINE_CONFIG_MAKEFILE(dlls/wineaaudio.drv)" in configure_text and "AAUDIO_LIBS" in aaudio_makefile_text,
    "WINE_AUDIO_DRIVER none override": "WINE_AUDIO_DRIVER explicitly disabled audio" in mmdevapi_text,
    "Winlator EGL make-current binds OpenGL API": "if (!funcs->p_eglBindAPI( EGL_OPENGL_API ))" in opengl_text,
    "Winlator EGL library can be explicitly selected": 'getenv( "WINE_EGL_LIBRARY" )' in opengl_text,
    "Winlator GL texture query uses binding enum": "p_glGetIntegerv( GL_TEXTURE_BINDING_2D, &prev_texture )" in opengl_text,
}
missing = [name for name, present in required.items() if not present]
if missing:
    raise SystemExit("Required Android ARM64 protections are absent: " + ", ".join(missing))

# The raw Android reference patch cannot apply cleanly to Wine 11.19 because
# its source context changed. The three generic EGL/OpenGL fixes above are
# deliberately ported with version-specific anchors; the native direct-present
# bridge hunk is intentionally excluded from Winlator's X11/DisplayX path.
report = root.parent / "android-patch-application.txt"
if report.is_file():
    lines = report.read_text(encoding="utf-8").splitlines()
    for index, line in enumerate(lines):
        fields = line.split(None, 1)
        if len(fields) == 2 and fields[1] == "dlls_win32u_opengl.c.patch" and fields[0] == "MANUAL_PORT_REQUIRED":
            lines[index] = f"{'MANUALLY_PORTED':22} {fields[1]}"
    lines.append("PORT_NOTE              dlls_win32u_opengl.c.patch: EGL_OPENGL_API rebinding, WINE_EGL_LIBRARY override and GL_TEXTURE_BINDING_2D fix ported; Android direct-present bridge intentionally skipped.")
    report.write_text("\\n".join(lines) + "\\n", encoding="utf-8")

if 'case IMAGE_FILE_MACHINE_AMD64:\\n#ifdef __aarch64__' not in text:
    raise SystemExit("Winlator ARM64EC PE directory adaptation did not persist")
if text.count("#ifdef M_PERTURB") < 2:
    raise SystemExit("Android M_PERTURB guards did not persist")

print("Applied/verified Winlator Android fixes:")
print("- ARM64EC AMD64 builtins resolve from aarch64-windows on AArch64")
print("- glibc-only M_PERTURB calls are guarded for Bionic")
print("- ARM64 CPSR/PSTATE user-mask protections are present in pinned Wine")
print("- Android FSYNC thread handle, ESYNC marker and DRM syncobj handoff are ported")
print("- Android shared-memory temp path pointers use const-correct types")
print("- WinePulse, core-X11 keyboard mapping, Android window atom and VA/writewatch limits are ported")
print("- EGL API binding, explicit EGL library selection and GL texture-state query fixes are ported")
PY
