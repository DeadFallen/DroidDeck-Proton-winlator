# Android patch compatibility findings

Status: sampled source-compatibility audit; no patch set has been ported or declared buildable.

## Exact target

- DroidDeck-Proton: 11-14.8.
- Wine source pinned by `banner-proton/PINS`: `The412Banner/proton-wine`, branch `banner-proton/11.14`, commit `23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8`.
- Android reference: `DeadFallen/proton-wine-test-packager`, branch `proton_11.0-android1`.
- The Android reference patch set is designed around its own Wine 11.0 source and its own build configuration. It is not a drop-in Android backend for the 11-14.8 source tree.

## Sampled patch base-index check

Compared the old-side blob IDs embedded in selected Android patches with the exact target Wine commit tree. Only one of the ten sampled existing-file patches had a matching base blob:

| Android patch | Target file | Target commit base match |
|---|---|---|
| `configure.ac.patch` | `configure.ac` | no |
| `dlls_ntdll_unix_loader.c.patch` | `dlls/ntdll/unix/loader.c` | no |
| `dlls_ntdll_unix_process_relay.c.patch` | new file | not applicable |
| `dlls_ntdll_unix_signal_arm64.c.patch` | `dlls/ntdll/unix/signal_arm64.c` | no |
| `dlls_winebus.sys_bus_android.c.patch` | new file | not applicable |
| `dlls_winebus.sys_unixlib.c.patch` | `dlls/winebus.sys/unixlib.c` | yes |
| `dlls_win32u_vulkan.c.patch` | `dlls/win32u/vulkan.c` | no |
| `dlls_winex11.drv_vulkan.c.patch` | `dlls/winex11.drv/vulkan.c` | no |
| `dlls_wineaaudio.drv_aaudio.c.patch` | new file | not applicable |
| `server_protocol.def.patch` | `server/protocol.def` | no |

Expanded check: all 80 entries in the reference patch-application list were inspected against the exact 11-14.8 Wine tree. Fourteen are new-file patches; among the 66 patches targeting existing files, 23 old-side blob IDs match and 43 do not. The table above is a deliberately selected set of ten high-impact examples, not the full list. This is a base-blob comparison, not a complete `git apply --check` run. It is enough to reject blindly copying the reference patch series; it is not evidence that every mismatching patch is impossible to port.

## Sequential apply-check result on the pinned 11-14.8 tree

A GitHub Actions audit ran the reference patch list in its original order against the exact Wine submodule commit. Each patch was checked forward; if that failed, it was checked in reverse to detect changes already present in the target tree.

- **48 of 80 patches applied cleanly.**
- **3 of 80 were already present** and were not applied a second time.
- **29 of 80 still conflict** with the pinned 11-14.8 tree or the already-applied preceding patches.
- The updated audit completed successfully and uploaded the report: [workflow run 49649043940](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/49649043940).

The conflicts are concentrated in high-impact integration points: `configure.ac`; NTDLL loader, ARM64 signal/thread and sync code; Win32u OpenGL/Vulkan/window handling; Winex11 keyboard/OpenGL and driver headers; WinePulse/GStreamer; and server sync/build files. The process-relay additions, Android bus/audio additions, several loader changes, and a number of supporting patches applied cleanly.

This result is more useful than the base-blob comparison: it establishes which patches actually apply in sequence. It still does not establish that the 48 clean patches are semantically correct for Winlator, nor that the Android build links. The 32 conflicts must be ported/rebased individually; the clean patches must still be reviewed against Winlator's existing Android bridges before enabling them.

## Isolated target-source branch created

The user's fork now has a dedicated branch based on the exact target Wine commit:

- Repository: `DeadFallen/proton-wine-test-packager`
- Branch: [`android-arm64ec-11-14`](https://github.com/DeadFallen/proton-wine-test-packager/tree/android-arm64ec-11-14)
- Seed commit: `6ff5a32dcfe9f180e360d5468f01931b77f61c91`
- Source base: `23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8`
- Seed run: [49649063698](https://github.com/DeadFallen/proton-wine-test-packager/actions/runs/49649063698)

The branch contains the Android reference patch set and build scripts. A second pass confirmed all 51 clean/already-present changes are now in the branch; a controlled three-way attempt did not safely merge any of the remaining 29 patches. Those 29 are left unapplied for deliberate porting. The current branch head is `d8f717dc7af6d3cbc090caa7521044196ba5636d`. It is an intermediate port branch and is **not build-ready**. The DroidDeck-Proton submodule pointer remains unchanged until the port is complete and validated.

## First two Winlator-specific conflict ports validated

The target Wine fork now contains a separate `android/patches-winlator/` series, with an apply script and a check-only CI job. The first two adaptations pass reverse-apply validation against the exact Wine 11.14 source in [workflow 49652677118](https://github.com/DeadFallen/proton-wine-test-packager/actions/runs/49652677118).

- **NTDLL loader:** on AArch64, AMD64 PE builtins resolve from `aarch64-windows` (the layout Winlator actually installs); non-AArch64 builds retain `x86_64-windows`. `mallopt(M_PERTURB, ...)` is guarded because Bionic may not define `M_PERTURB`. Eclipse-specific process-broker/JNI changes are deliberately omitted.
- **WinePulse:** Android builds skip the unsupported/undesired robust priority-inheritance mutex attributes and cleanup-handler path; a failed PulseAudio timer-event creation now cleans up the period/list entries instead of leaving a null event to be destroyed later.

These are selective Winlator adaptations, not wholesale imports of the conflicting 11.0 patches. The patch checker reports both as already present in the current branch.

## Input, XShm and windowing patch review

Additional checks against Winlator's own source and ImageFs established:

- The Winlator 5.0 `android_sysvshm/sys/shm.h` header is content-identical to the Android reference header. ImageFs already contains `libandroid-sysvshm.so`; the XShm include path can use the matching ABI without building or packaging a second helper library.
- The Android gamepad bus reads `WINE_ANDROID_GAMEPAD_SHM_DIR`. Winlator does not currently export that variable, so this bridge remains dormant. The SDL bus can load the `libSDL2-2.0.so` already present in ImageFs.
- The Android X11 window metadata and XShm patches are already present in the pinned Wine 11.14 base.
- The conflicting `win32u/window.c` geometry-cache patch depends on new `client_surface` fields and the reference direct-present path. The related Vulkan/OpenGL direct-present patches target an `ANativeWindow` bridge, not Winlator DisplayX. They are intentionally not ported as a bundle.

## Build-system differences that matter

The reference build:
- configures an Android Unix host using NDK r27d / `aarch64-linux-android35`;
- builds native Wine helper tools separately on the CI host;
- uses TermuxFS libraries and LLVM-MinGW for Windows PE targets;
- applies a large Android patch series before configuring;
- configures an ARM64EC, AArch64 and i386 Windows architecture set;
- disables Wine's Android Java driver and uses its own X11/SDL/audio integration choices;
- stages a Termux-oriented install tree before making its WCP.

The target 11-14.8 tree has a different Wine base, Proton-specific patch tiers, and a separate ARM64EC build/package layout. The Android target must therefore be an independent build mode with explicit patch compatibility checks, not a replacement for the existing SteamRT build.

## Winlator package behavior verified against CMOD source

The current Winlator 5.0 source:
- accepts both `Wine` and `Proton` profile types;
- extracts XZ-compressed TAR WCP archives;
- explicitly creates TAR symbolic links during extraction;
- reads `binPath`, `libPath`, and `prefixPack` from the nested Wine profile;
- extracts `prefixPack.txz` into the container directory;
- for ARM64EC, copies builtins from `lib/wine/aarch64-windows` into `.wine/drive_c/windows/system32`, and from `i386-windows` into `syswow64`.

Therefore the current packager's `bin -> bin-arm64` symlink is supported by the importer. The prefix archive must contain the `.wine/...` tree at its root, as the packager currently creates it.

## Exact Winlator ImageFs runtime libraries inspected

The Winlator 5.0 ImageFs was downloaded and checksum-verified in [workflow 49650551411](https://github.com/DeadFallen/proton-wine-test-packager/actions/runs/49650551411). Its manifest is documented in the target-source branch at [docs/winlator-imagefs-runtime.md](https://github.com/DeadFallen/proton-wine-test-packager/blob/android-arm64ec-11-14/docs/winlator-imagefs-runtime.md).

It already supplies X11, PulseAudio 13.0, ALSA with the Android audio-server plugin, SDL2, GStreamer 1.26.1, Vulkan loader 1.4.315, FreeType, Fontconfig, `libandroid-sysvshm.so`, and `libc++_shared.so`. EGL/GLES come from Android system libraries; ImageFs has no `libGL.so.1`, so GStreamer GL must remain disabled. This confirms that the Android Wine build should link against the Winlator ImageFs runtime ABI and must not package duplicate Termux runtime libraries.

## Winlator-specific port scope

The Android reference is aimed at a different Android host app. Its patches must be filtered against Winlator's existing interfaces:

- **Audio:** Winlator already runs its own PulseAudio service and ships an Android/Oboe ALSA plugin. The reference AAudio driver is not enabled by default for this port; keep Wine PulseAudio/ALSA as the initial path and only add another driver if the existing path proves insufficient.
- **SysVSHM:** Winlator already exports `ANDROID_SYSVSHM_SERVER` and preloads its own `libandroid-sysvshm.so`. Do not package a duplicate helper until ABI compatibility has been checked.
- **DNS/NDIS:** Winlator exports `ANDROID_RESOLV_DNS` and `WINE_NEW_NDIS=1`; the reference DNS and NDIS patches are relevant and were among the cleanly applied patches.
- **Process relay/JNI:** Winlator launches the Wine executable as a native process and does not set `WINE_ANDROID_PROCESS_BROKER`. The reference process-broker path and Java exit callback are not enabled for this port. Keep only the loader fixes actually needed by ARM64EC and Android Bionic.
- **Prefix paths:** the reference `server.c` patch hard-codes Eclipse Gaming's app-private path and drive mappings. Those paths are wrong for Winlator and must not be copied.
- **Graphics:** the reference `win32u`/`winex11` direct-present changes target its Android surface bridge. Winlator already supplies DisplayX and its Vulkan layer, so those patches are not ported unless their interface is deliberately adapted to DisplayX.
- **Fsync:** the reference Android fsync patch opens `/dev/dri/renderD*` and requires both DRM syncobj and timeline capabilities. That dependency is not established on the Redmi 14C Mali/MediaTek path. I restored `dlls/ntdll/unix/fsync.c`, `dlls/ntdll/unix/fsync.h`, `server/fsync.c`, and `server/fsync.h` to the exact Proton 11-14.8 base in the target fork, removing the unverified DRM syncobj backend. Retain the original Proton fsync path or use a compatible eventfd/esync fallback; do not enable DRM-backed fsync without proving the required render node and ioctl support.

These decisions intentionally avoid importing Eclipse-specific services or relying on a Qualcomm/DRM path that may not exist on the target device.

## Porting rules

1. Preserve the existing 11-14.8 source pins and Proton patch stack.
2. Port Android-specific changes by subsystem, checking each against the exact Wine target tree.
3. Do not bring in the reference AAudio, Android gamepad, Vulkan direct-present or process-broker code without confirming that Winlator actually needs the corresponding bridge and ABI.
4. Keep Android Unix binaries distinct from Windows PE outputs; package only the ARM64 Android Unix runtime plus the Windows architectures Winlator's ARM64EC/WoW64 setup requires.
5. Produce the Winlator WCP only as the user-facing artifact. Do not label generic Linux or Termux-oriented output as the finished package.
6. Run archive/profile/prefix structural checks before requesting device testing.


## Update: Winlator-specific port status (2026-12-15)

The initial 48-clean / 3-already-present / 29-conflict count above describes the first sequential apply pass. The later filtered audit in `android-patch-audit.txt` separates platform-specific exclusions and the two manual adaptations:

- 47 reference changes are already present in the target tree.
- 27 reference changes remain conflicting and are not blindly applied.
- 4 DRM/fsync patches are excluded because the Redmi 14C Mali path does not establish the required DRM syncobj device and ioctl support.
- 1 NTDLL loader change was ported selectively for Winlator's ARM64EC directory layout.
- 1 WinePulse change was adapted for Bionic and Winlator's PulseAudio lifecycle.

A third Winlator-specific patch now replaces XKB-only key translation calls with core X11 keyboard mapping. The patch checker passed all three Winlator patches (loader, WinePulse, X11 keyboard) against the exact Wine 11.14 source in workflow [49654013625](https://github.com/DeadFallen/proton-wine-test-packager/actions/runs/49654013625).

The target-source branch is now `DeadFallen/proton-wine-test-packager:android-arm64ec-11-14`, based on the pinned `23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8` commit. Its latest recorded head at this update is `b3eb25f37a6e6ae9b8da95847ab63e4060a99fb9`.

A Winlator ImageFs-aware Android configure preflight has been added. NDK r27d, LLVM-MinGW, TermuxFS headers/pkg-config metadata and the checksum-verified Winlator 5.0 ImageFs all downloaded successfully. The first run stopped while building host-side Wine helper tools because the CI runner lacked 32-bit development libraries. The workflow now installs GCC/G++ multilib and reruns the preflight (run [49655207300](https://github.com/DeadFallen/proton-wine-test-packager/actions/runs/49655207300), pending at the time of this update). **No Android target configure or Wine build has passed yet.**

The configure target explicitly disables Wine's Android JNI driver, uses Winlator ImageFs runtime libraries for linking, and keeps TermuxFS limited to headers/pkg-config metadata. It does not produce a Linux Wine package, a WCP, or a Winlator APK.
