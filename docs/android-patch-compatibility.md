# Android patch compatibility against Proton 11-19.2

Status: source audit complete; Android patch port and Android Wine build are **not complete**.

## Exact target

- Repository: `DeadFallen/DroidDeck-Proton-winlator`.
- Working branch: `android-arm64ec-port-audit`.
- Release base: DroidDeck-Proton 11-19.2.
- Wine submodule: `The412Banner/proton-wine`, branch `banner-proton/11.19`.
- Pinned Wine commit: `d234818bb65b8dd15b5225025cc4f38839543b07`.
- The Wine submodule pointer remains unchanged on this audit branch.

## Android reference is not the target source

`DeadFallen/proton-wine-test-packager` is a fork of `AndreVto/proton-wine`, whose default branch `proton_11.0-android1` is based on a different Wine 11.0 tree. It is useful as a reference for NDK setup, TermuxFS headers/pkg-config, LLVM-MinGW, host-tool bootstrapping, Android patches and WCP layout. It is **not** the source to ship as DroidDeck-Proton 11-19.2.

A separate configure experiment on that reference fork reached a successful Android configure, but it did not compile the Wine payload and did not use the pinned 11.14 source. That result is only evidence that parts of the Android toolchain approach work; it is not a successful configure or build of the exact target.

## Sequential patch compatibility audit

The workflow `android-patch-audit.yml` checked the 80 patches listed by the Android reference's `build-step-apply-patches.sh` against a detached worktree of the exact Wine commit above. Patches were processed in their original order: forward `git apply --check`, apply if clean, otherwise reverse-check to detect changes already present.

Audit result from workflow run [49655325267](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/49655325267):

- **48 CLEAN**: apply without changes in sequence.
- **3 ALREADY_PRESENT**: the target already contains the patch's change; do not apply it again.
- **29 CONFLICT**: require manual porting, redesign or deliberate exclusion.

The report is available as the `android-patch-compatibility-report` artifact from that run. The audit is syntactic: a clean apply does not prove that the patch is appropriate for Winlator, and a conflict does not prove that its functionality is unnecessary.

### High-impact conflict areas

- `configure.ac` and architecture/toolchain detection.
- NTDLL ARM64 signal, thread, loader, server and synchronization paths.
- `win32u` OpenGL, Vulkan and window handling.
- `winex11.drv` keyboard, OpenGL and X11 driver interfaces.
- WinePulse and WineGStreamer integration.
- Server build and synchronization code, including esync-related patches.

These are precisely the areas where a blind patch import could break the existing Proton 11.14 stack or conflict with Winlator's own DisplayX, EGL and Vulkan bridges.

## Winlator-specific constraints already verified

- Winlator 5.0 accepts both `Wine` and `Proton` content profile types and imports XZ-compressed TAR WCP archives with `profile.json` at the archive root.
- Its importer supports TAR symbolic links, reads `binPath`, `libPath` and `prefixPack`, and extracts `prefixPack.txz` into the container's `.wine` directory.
- The ARM64EC container layout copies `aarch64-windows` builtins into `system32` and `i386-windows` builtins into `syswow64`.
- The Redmi 14C Winlator configuration uses the EGL display driver. The ImageFs inspection from the Android reference experiment found EGL/GLES and Vulkan loader libraries but no desktop `libGL.so.1`; an Android Wine build must preserve the EGL path rather than assume a desktop GL runtime.
- Winlator already supplies its own X11/DisplayX, PulseAudio service, Android SysVSHM helper and Vulkan integration. Eclipse-specific JNI/process-broker paths and DRM-render-node assumptions must not be copied without an explicit interface and device capability check.

These observations guide the port, but do not constitute a device runtime test.

## Porting plan

1. Classify all 80 reference patches by subsystem and necessity for Winlator. Preserve the 48 clean patches only after semantic review; never bulk-apply them just because they pass `git apply --check`.
2. For the 29 conflicts, inspect the exact 11.14 implementation and port only the required behavior. Keep the port in a separate `android/patches-winlator/` series; do not move the pinned Wine submodule.
3. Keep Proton's `banner-proton/prep.sh` and tiered patch stack intact. Apply Winlator-specific Android patches as a separate, reproducible step after the normal Proton source preparation.
4. Build native Wine helper tools on the CI host, then cross-build the Android Unix runtime for `aarch64-linux-android` and the Windows PE architectures required by Winlator's ARM64EC/WoW64 setup.
5. Stage only Android/Bionic runtime outputs and required Proton data into the Winlator WCP layout. Never package the generic SteamRT/Linux runtime as an Android component.
6. Verify source provenance, ELF interpreters and dependencies, PE architectures, profile paths, archive compression, symlinks and prefix structure before delivering a WCP.
7. Device validation remains pending until the completed WCP is tested on the Redmi 14C.

## Current acceptance status

- [x] Exact Wine submodule SHA confirmed.
- [x] 80-patch sequential compatibility audit completed against the exact SHA.
- [x] Winlator WCP importer behavior inspected.
- [ ] Required Android patches semantically ported to Wine 11.14.
- [ ] Android target configure passed against the exact Wine 11.14 tree.
- [ ] Android Unix and Windows PE targets compiled and installed.
- [ ] WCP built and structurally validated from the exact Android outputs.
- [ ] Redmi 14C runtime validation completed.

Until the unchecked items are complete, no artifact from the Android reference fork is a valid 11-19.2 deliverable.