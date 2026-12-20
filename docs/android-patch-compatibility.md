# Android patch compatibility against DroidDeck-Proton 11-19.2

Status: the source compatibility audit and configure-only checks have passed. The full Android Wine runtime and Winlator WCP have not yet been built.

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

### Important findings in the 29 conflicting patches

**Already superseded by the pinned Proton/Wine source**

- Wine 11.19 already contains the ARM64 CPSR/PSTATE user-mask protections in `signal_arm64.c` and `thread.c`.
- Proton's pinned Wine already contains a newer ESYNC implementation and its source/build integration. The Android reference's old ESYNC files are not a safe replacement. The Android-only shared-memory and server changes from that old implementation must be evaluated against the newer ESYNC design, not copied wholesale.
- The old GStreamer configure option and `winegstreamer` patch are obsolete for this Wine generation; the target contains the newer `winedmo` media implementation.

**Manually adapted by the Winlator port script**

- AAudio configure detection and driver registration.
- Explicit `WINE_AUDIO_DRIVER=none` handling.
- ARM64EC AMD64 built-in path selection and Bionic guards for `M_PERTURB`.
- Android FSYNC DRM-syncobj handoff fields and FD transfer points.
- WinePulse mutex/timer handling.
- X11 core keyboard mapping for environments without XKB.
- Android virtual-address limits and disabling unavailable userfaultfd write-watch support.

The adaptation script checks its expected source anchors and fails rather than silently applying a partial edit.

**Intentionally not imported without a Winlator-specific need**

- Eclipse Gaming process-broker/JNI callbacks and hard-coded Eclipse app paths. Winlator has its own process lifecycle and app-private paths.
- Android native direct-present/surface-control code in `win32u` and `winex11.drv`. Winlator uses its X11/DisplayX path; the native Android surface bridge is not interchangeable with it.
- Android window-geometry additions that exist solely to support that direct-present bridge.
- Test-only CPSR changes are not runtime code; equivalent protections are already present, and a dedicated runtime test is not a prerequisite for the Android configure.
- The `user32` `ws2_32` import and a few loader/header changes remain under review. They will not be added without identifying the exact required symbol/interface and proving it is needed by Winlator.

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

The Android Wine X11 build links `winex11.so` against `libandroid-sysvshm.so`. Winlator's launcher sets `ANDROID_SYSVSHM_SERVER`, but its `LD_LIBRARY_PATH` contains ImageFs `usr/lib` and `/system/lib64`, not the Proton component's `lib` directory. Therefore the helper library must be shipped inside the component and the Wine Unix libraries must carry a component-relative RUNPATH (`$ORIGIN/../../..`) in addition to the ImageFs runtime path.

The packaging checks now require the helper library, its `winex11.so` dependency, and the relative RUNPATH. The synthetic install test also verifies that the helper library is copied into the component and that the temporary DESTDIR staging tree is removed after installation.

## Current CI evidence

- WCP packager synthetic self-test passed on commit `2674fb37975dc40b77d054c309eb3d6016c3e604`.
- Android ARM64EC configure smoke and patch audit passed on commit `9f59b3cff0f8947dc88e57eadc4a87fe99dff262`.
- The staged-install transformation test is being extended to execute a mocked `make install DESTDIR=...` path, not just inspect the generated shell script.
- The latest configure smoke after the staging and SysVSHM changes is running; results must be checked before calling those refinements validated.
- The full Wine runtime compile is still manual-only and has not been dispatched.

## Acceptance checklist

- [x] Exact Wine submodule SHA pinned.
- [x] Winlator WCP profile and install path checked against Winlator 5.0 source.
- [x] 80 reference patches audited against the pinned Wine source.
- [x] Initial Android ARM64EC configure passed.
- [x] WCP packager synthetic self-test passed.
- [ ] Updated staged-install and SysVSHM packaging checks pass on the latest commit.
- [ ] All remaining Android patch conflicts have a documented keep/port/skip decision.
- [ ] Full Android ARM64EC Wine runtime compiles and installs.
- [ ] Final WCP passes ELF, dependency, symlink, prefix and profile checks.
- [ ] WCP is imported and tested on the Redmi 14C.

Until the unchecked items are complete, no artifact from the reference fork is a valid DroidDeck-Proton 11-19.2 Winlator deliverable.
