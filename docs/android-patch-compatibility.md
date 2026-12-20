# Android patch compatibility against DroidDeck-Proton 11-19.2

Status: the exact-source patch audit and Android ARM64EC build/package have passed in CI. Workflow run [50608058071](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/50608058071) built and packaged the Android Bionic runtime. Device launch is not yet successful: Wine exits during early ntdll initialization with SIGBUS under both PanVK and the system Mali driver.

## Exact source target

- Repository: `DeadFallen/DroidDeck-Proton-winlator`.
- Active branch: `android-arm64ec-11-19.2-port`.
- Proton base: upstream DroidDeck-Proton tag line `11-19.2`, commit `a79896fb978eb9ac46bcac3278d96b303547e3eb`.
- Wine submodule: `The412Banner/proton-wine`, branch `banner-proton/11.19`.
- Pinned Wine commit: `d234818bb65b8dd15b5225025cc4f38839543b07`.
- The Wine submodule pointer remains pinned. Android-specific work is applied by scripts in this repository.

## Reference tree

`DeadFallen/proton-wine-test-packager` branch `proton_11.0-android1` is used as a build and patch reference only. It is based on a different Wine 11.0 tree, so its patches must not be blindly applied to Wine 11.19. The CI host is Linux, but the runtime target is exclusively Android Bionic ARM64EC. No Linux Proton runtime is a deliverable.

## Patch audit

The sequential audit checks the 80 patches listed by the Android reference against the exact Wine commit above. It tries a forward apply, then a reverse check to identify changes already present.

Latest completed audit before the current packaging refinements: workflow run [50516509603](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/50516509603).

- 48 patches apply cleanly in sequence.
- 3 patches are already present.
- 29 patches need semantic review, a manual port, or deliberate exclusion.

These are syntactic results, not a verdict on whether each patch is required. In particular, a clean apply does not prove that the patch is appropriate for Winlator.

### Decisions for all 29 conflicting patches

The audit artifact from successful run [50582456494](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/50582456494) identifies these 29 conflicts. Each now has a keep/port/skip decision:

| Reference patch | Decision | Reason |
|---|---|---|
| `configure.ac` | **PORT** | AAudio detection, Android default enablement, sound availability gate and driver registration are ported for Wine 11.19. |
| `dlls/mmdevapi/main.c` | **PORT** | Explicit `WINE_AUDIO_DRIVER=none` and bounded environment override handling are adapted to the newer source. |
| `dlls/ntdll/Makefile.in` | **SKIP OLD HUNKS** | Wine 11.19 already builds its newer ESYNC implementation. The reference's process-relay source is part of the Eclipse process-broker integration and is not required by Winlator. |
| `dlls/ntdll/tests/exception.c` | **SKIP** | Reference-only ARM64 exception test adjustments; no missing runtime implementation was found in the pinned source. |
| `dlls/ntdll/unix/signal_arm64.c` | **ALREADY PRESENT** | The CPSR/PSTATE masking protections are already in the pinned source. |
| `dlls/ntdll/unix/thread.c` | **ALREADY PRESENT** | ARM64/ARM64EC context writes already apply the user PSTATE mask. |
| `dlls/ntdll/unix/unix_private.h` | **PARTIAL PORT** | Add the Android FSYNC DRM handle; retain the existing CPSR mask. Skip the Eclipse-only exit callback declaration. |
| `dlls/ntdll/unix/loader.c` | **PARTIAL PORT** | Port the AArch64 AMD64 built-in directory selection and Bionic `M_PERTURB` guards. Skip the Eclipse process broker, hard-coded linker64 launch path and JNI lifecycle callbacks. |
| `dlls/ntdll/unix/server.c` | **PARTIAL / SKIP** | Keep the current server and newer ESYNC implementation. Do not copy Eclipse-specific `drive_d`/`drive_z` paths or its process-exit callback. |
| `dlls/ntdll/unix/sync.c` | **PARTIAL PORT** | Port the Android FSYNC DRM syncobj import and current protocol field handoff. Skip the reference's obsolete ESYNC calls. |
| `dlls/user32/Makefile.in` | **SKIP** | The patch only adds a `ws2_32` import. No corresponding user32 Winsock symbol use or Winlator requirement has been identified. |
| `dlls/win32u/opengl.c` | **PARTIAL PORT** | Port three generic fixes: bind `EGL_OPENGL_API` before each EGL make-current, allow an optional `WINE_EGL_LIBRARY`, and query `GL_TEXTURE_BINDING_2D` instead of the invalid `GL_TEXTURE_2D` pname. Skip direct-present bridge code. |
| `dlls/win32u/vulkan.c` | **SKIP BRIDGE** | Native Android surface-control/direct-present bridge is not Winlator's X11/DisplayX presentation path. |
| `dlls/win32u/window.c` | **SKIP BRIDGE** | Geometry serial/cache additions support the native direct-present swapchain bridge, not the current Winlator surface path. |
| `dlls/winegstreamer/unixlib.c` | **SKIP** | Obsolete Wine 11.0 GStreamer component; the pinned Wine 11.19 tree uses the newer media stack. |
| `dlls/winepulse.drv/pulse.c` | **PORT** | Bionic mutex/cleanup differences and Pulse timer-creation failure handling are ported with Wine 11.19-specific anchors. |
| `dlls/winex11.drv/keyboard.c` | **PORT** | Remove the XKB dependency and use the core X11 keyboard mapping API for Winlator's X server. |
| `dlls/winex11.drv/opengl.c` | **SKIP BRIDGE** | Its main changes register Android native EGL/GLX windows and add a client-GLX bridge. The optional GLX library override is not needed for the current Winlator path. |
| `dlls/winex11.drv/x11drv.h` | **SKIP BRIDGE** | Adds the `_NET_WM_HWND` atom used only by the native Android surface bridge. |
| `dlls/winex11.drv/x11drv_main.c` | **SKIP BRIDGE** | Registers the same bridge-only atom name. |
| `include/wine/gdi_driver.h` | **SKIP BRIDGE** | Adds cached window geometry fields used by the direct-present bridge. |
| `include/winternl.h` | **ALREADY PRESENT** | The Wine 11.19 header already contains the Unix-library-by-name memory information classes. |
| `server/Makefile.in` | **SKIP OLD HUNKS** | The pinned source already builds its newer `server/esync.c`. |
| `server/inproc_sync.c` | **PARTIAL PORT** | Retain Wine 11.19's ESYNC implementation; port only the Android FSYNC DRM syncobj export and protocol handoff. |
| `server/thread.c` | **PARTIAL PORT** | Port Android FSYNC APC-alert syncobj export. Do not add the reference's obsolete ESYNC device path. |
| `dlls/ntdll/unix/esync.c` | **SKIP** | Reference implementation targets an older ESYNC ABI and must not overwrite Proton's newer implementation. |
| `dlls/ntdll/unix/esync.h` | **SKIP** | Same ABI mismatch; use the pinned Wine header. |
| `server/esync.c` | **SKIP** | Same ABI mismatch; use the pinned Wine server implementation. |
| `server/esync.h` | **SKIP** | Same ABI mismatch; use the pinned Wine server header. |

The generic OpenGL fixes were worth separating from the native Android presentation bridge. In the pinned Wine source, the framebuffer texture reservation code queried `GL_TEXTURE_2D` as a state pname, which is invalid and can leave the saved binding undefined. The port now uses `GL_TEXTURE_BINDING_2D`. The EGL API binding is also repeated at make-current time because EGL's client API selection is thread-local.

The adaptation script checks every new OpenGL anchor and fails closed if the pinned Wine source changes. The configure smoke runs the script against the real pinned submodule; it does not compile the Wine runtime.


## Winlator runtime and packaging constraints

Winlator 5.0 source confirms that the importer accepts XZ-compressed TAR WCP files with `profile.json` at the archive root. The Proton profile uses:

- `type: Proton`
- `versionName: 11-19.2-arm64ec`
- `versionCode: 111902`
- `wine.binPath: bin`
- `wine.libPath: lib`
- `wine.prefixPack: prefixPack.txz`

The installed component directory is:

`/data/data/com.winlator.cmod/files/contents/Proton/11-19.2-arm64ec-111902`

Wine's runtime library path is Winlator ImageFs:

`/data/data/com.winlator.cmod/files/imagefs/usr/lib`

### Android SysVSHM runtime dependency

The Android Wine X11 build links `winex11.so` against `libandroid-sysvshm.so`. Winlator's launcher sets `ANDROID_SYSVSHM_SERVER`, but its `LD_LIBRARY_PATH` contains ImageFs `usr/lib` and `/system/lib64`, not the Proton component's `lib` directory. Therefore the helper library must be shipped inside the component and the Wine Unix libraries must carry a component-relative RUNPATH (`$ORIGIN/../..`) in addition to the ImageFs runtime path.

The packaging checks now require the helper library, its `winex11.so` dependency, and the relative RUNPATH. The synthetic install test also verifies that the helper library is copied into the component and that the temporary DESTDIR staging tree is removed after installation.

## Current CI evidence

- WCP packager synthetic self-test passed on commit `2674fb37975dc40b77d054c309eb3d6016c3e604`.
- Android ARM64EC configure smoke and patch audit passed on commit `9f59b3cff0f8947dc88e57eadc4a87fe99dff262`.
- The staged-install transformation test is being extended to execute a mocked `make install DESTDIR=...` path, not just inspect the generated shell script.
- Configure smoke run [50582456543](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/50582456543) passed after the staging and SysVSHM changes, including the mocked install execution and AAudio detection.
- The generic EGL/OpenGL fixes were added after that successful run; their new CI runs are pending and must pass before treating them as validated.
- Full Android ARM64EC Wine runtime and Winlator WCP completed successfully in workflow [50608058071](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/50608058071), commit `8c1876f6c980c7f8fe94ce8e85c703da4eb0fe45`.
- The user imported the WCP and created a container, but Wine crashes within about two seconds with `SIGBUS / BUS_ADRERR` in `ntdll.so`. The same failure occurs with PanVK and the system Mali driver, so PanVK is not the immediate cause.
- The crash tombstone gives `ntdll.so + 0x4c6c8` and further frames in the same library. The delivered binary was compiled with `-g0` and stripped with `llvm-strip --strip-all`, so the original artifact cannot be symbolized reliably.
- The build now preserves minimal DWARF symbols separately, emits ELF Build IDs, and uploads a diagnostics artifact. Fast regression workflow [50613101830](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/50613101830) passed all three tests.
- The full build workflow is now manual-only; no full build has been started for these diagnostics changes.

## Acceptance checklist

- [x] Exact Wine submodule SHA pinned.
- [x] Winlator WCP profile and install path checked against Winlator 5.0 source.
- [x] 80 reference patches audited against the pinned Wine source.
- [x] Initial Android ARM64EC configure passed.
- [x] WCP packager synthetic self-test passed.
- [x] Staged-install and SysVSHM packaging checks pass on commit `a8e779bc0150cb465cec193049274d6f5e4443bb`.
- [x] All 29 conflicting Android reference patches have documented keep/port/skip decisions.
- [ ] Generic EGL/OpenGL fixes pass the next configure smoke and patch audit.
- [x] Full Android ARM64EC Wine runtime compiles and installs in CI.
- [x] WCP passes static ELF, dependency, symlink, prefix and profile checks.
- [x] WCP imports and creates a container on the Redmi 14C.
- [ ] Wine startup and shell initialization complete successfully on the Redmi 14C.

Until the unchecked items are complete, no artifact from the reference fork is a valid DroidDeck-Proton 11-19.2 Winlator deliverable.

## Current priority: diagnose early Wine startup failure (2026-12-20)

The Android runtime and WCP now build successfully, but the first device launch fails before the Wine desktop appears. The failure reproduces with both the custom PanVK driver and the system Mali driver, so graphics-driver work is not the first target.

Order of work:
1. Preserve DWARF symbols and stable ELF Build IDs for crash-critical Android binaries without shipping debug data inside the WCP.
2. Rebuild only after the diagnostics changes pass their fast CI tests; publish the separate debug-symbol artifact.
3. Symbolize the device tombstone against the exact `ntdll.so` and Wine loader from that build.
4. Trace the identified function into Wine 11.19 source, focusing on virtual memory, loader/preloader and ARM64EC startup only when the symbols support that direction.
5. Implement a narrowly scoped Bionic/Winlator fix with a regression test, then produce a new WCP for device validation.

The full build workflow is manual-only. No intermediate APKs or phone installs are part of this work. The existing PORT / PARTIAL PORT / SKIP decisions for the 80 Wine 11.0 reference patches remain semantic review decisions, not proof that every skipped feature is unnecessary. Preserve Winlator's X11/DisplayX architecture and do not import Eclipse-only or direct-present bridges without a demonstrated requirement.

The current diagnostic instrumentation changes only build flags, symbol preservation, Build ID generation and CI artifacts. It does not yet alter Wine's runtime behavior.
