# Android ARM64EC port audit for Winlator

Status: the Android Bionic ARM64EC runtime and Winlator WCP have been built successfully in CI. Device startup remains blocked by an early `ntdll.so` SIGBUS reproduced with both PanVK and the system Mali driver.

## Baseline

- Proton source: DroidDeck-Proton 11-19.2, branch `winlator-11-19.2`.
- Pinned Wine submodule: `The412Banner/proton-wine`, branch `banner-proton/11.19`, commit `d234818bb65b8dd15b5225025cc4f38839543b07`.
- Existing Winlator package target: XZ-compressed TAR WCP, profile at archive root, paths `bin` and `lib`, with a prefix pack.
- Winlator CMOD/Ludashi recognizes both profile types `Wine` and `Proton`. The type must describe the component semantics; it must not be changed merely to imitate another project.

## Critical distinction: Linux ARM64 is not Android ARM64

The existing `build-aarch64.yml` workflow uses the SteamRT SDK image and produces a Linux aarch64 runtime. Its ELF binaries are not converted into Android/Bionic binaries by placing them in a WCP archive. The WCP packager branch is therefore a packaging-format/layout experiment only, not a Redmi 14C runtime.

To prevent accidental misuse, the Linux reference workflow on `winlator-11-19.2` is now reusable-only (no push or manual trigger), and its WCP smoke-test artifact is disabled by default and explicitly labelled non-Android. No Linux artifact will be presented as the requested Winlator component.

The actual deliverable must be built with the Android NDK for `aarch64-linux-android`, with the Windows PE architectures required by Winlator's ARM64EC/WoW64 setup. Only that Android-targeted build can proceed to the production WCP packaging and device testing.

## Android build reference inspected

The user's fork `DeadFallen/proton-wine-test-packager` tracks `AndreVto/proton-wine`, branch `proton_11.0-android1`.

Its workflow uses:
- Android NDK r27d (27.3.13750724), target `aarch64-linux-android35`;
- TermuxFS aarch64 userspace dependencies;
- LLVM-MinGW for Windows PE targets;
- native Wine build tools built separately on the CI host;
- an ARM64EC configure/build/install stage;
- Android-specific patches for input/bus, audio, X11 and related Android integration.

The reference workflow currently labels its WCP profile as `Proton` and publishes an Eclipse-oriented release. That release step is not required for Winlator delivery. Its artifact is not automatically a Winlator CMOD/Ludashi component just because it has a `.wcp` suffix.

## Compatibility boundary

The reference build is based on Valve Wine `proton_11.0`. DroidDeck 11-19.2 pins a different Wine tree and carries its own Proton patch stack, DXVK/VKD3D/FEX pins, multi-architecture build rules and packaging assumptions.

Therefore, copying the reference workflow or its Android patches wholesale is unsafe. In particular:
- Android patches must be checked against the exact pinned Wine commit before application.
- Configure options, generated Wine tools, sysroot paths and install layout must be reconciled with the DroidDeck source tree.
- The Android Unix side must target `aarch64-linux-android`; it is required runtime code, not a desktop Linux build.
- Windows PE outputs must include the architectures Winlator's ARM64EC/WoW64 setup actually needs.
- Existing Proton components and prefix contents must not be silently dropped during an Android port.

## Port plan

1. Validate each candidate Android patch against the pinned Wine submodule. Record clean applies, rejects and semantic conflicts.
2. Port the Android toolchain setup as a separate build target, leaving the current SteamRT build untouched.
3. Build Wine's native helper tools on the CI host, then cross-build Android Unix and Windows PE targets with explicit toolchains.
4. Stage outputs into the exact directory structure consumed by the Winlator packager.
5. Produce only the Winlator WCP artifact for user delivery. Do not publish generic Linux tarballs as installable components.
6. Verify archive format, root profile, type, bin/lib paths, Wine loaders, required Unix/PE libraries and prefix archive before marking an artifact ready.
7. Keep device validation explicitly pending until the user tests the completed WCP.

## Acceptance checks

A build is not considered ready unless all checks pass:
- source provenance matches the pinned 11-19.2 commit and Wine submodule SHA;
- no x86_64 or i386 Unix runtime is accidentally packaged as the Android runtime;
- ARM64 Unix loader and ARM64/ARM64EC Windows DLLs are present;
- Winlator profile type and paths match the actual archive contents;
- archive compression and TAR layout match Winlator's importer;
- the prefix pack extracts to the structure expected by Winlator;
- no desktop-Linux release archive is presented as the user-facing result.

This branch is an isolated port-audit branch. The existing `winlator-11-19.2` branch and its current build workflow remain unchanged.

## Update: exact-source patch audit

The 80-patch Android reference series was checked sequentially against the pinned Wine submodule commit `d234818bb65b8dd15b5225025cc4f38839543b07` in workflow [49655325267](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/49655325267): 48 patches apply cleanly, 3 are already present, and 29 conflict. The full report is attached to that workflow run as `android-patch-compatibility-report`.

The reference repository `DeadFallen/proton-wine-test-packager` is a fork of `AndreVto/proton-wine` (Wine 11.0 Android reference). A successful configure experiment there is not a configure/build result for the exact DroidDeck-Proton 11-19.2 source. It will be used only to transfer verified toolchain and packaging techniques after compatibility review. No WCP from that reference branch is a valid 11-19.2 deliverable.

The runtime and WCP have since been built in workflow [50608058071](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/50608058071). The WCP imported and created a container on the Redmi 14C, but Wine exits during early startup with SIGBUS in `ntdll.so`. The Wine submodule pointer and Proton patch tiers remain intact. The next step is to symbolize the crash using a separate DWARF artifact; do not launch another full build until the fast diagnostics tests pass.

## Winlator-specific semantic review of patch conflicts

The raw apply audit is a context check, not a verdict that every conflicting patch is required. The exact Wine 11.19 source already contains several of the behaviors that the older Android reference patch tries to add:

- ARM64 CPSR/PSTATE user-bit masking is already present in `unix_private.h`, `signal_arm64.c`, and `thread.c`. The reference patch conflicts because the target has newer Proton-side context and additional SSBS handling; these protections are retained rather than duplicated.
- DroidDeck's Wine source already has its esync implementation in `ntdll/unix/sync.c`, `server/inproc_sync.c`, `server/thread.c`, and the corresponding server protocol. The older Android esync hunks are not imported.
- The Android-specific server-directory selection is already present in `ntdll/unix/server.c`.
- Winlator launches the ARM64EC Wine executable directly through its native process launcher and selects its own X11/DisplayX, audio and input components. Eclipse-only JNI process-broker callbacks, AAudio shared-memory device tables, Android gamepad shared-memory producer protocol, and native direct-present bridge code are not prerequisites for this component and are not copied wholesale.
- Winlator's ARM64EC component layout uses `aarch64-windows` for the 64-bit Windows builtins and `i386-windows` for WoW64. The Android reference loader's AArch64 PE-directory mapping is therefore ported explicitly.
- Bionic does not provide glibc's `M_PERTURB` mallopt option. The two optional allocator perturbation calls in the Wine loader are guarded so they remain enabled on glibc builds and compile out on Bionic.

The exact-source audit on 2026-12-20 passed on commit `f1aa55aa` in workflow `50585866717`: patch checkout, compatibility classification, application of the Android reference patches, Winlator-specific adaptations and runtime-path validation all succeeded. The configure smoke passed on commit `8cad19e3` in workflow `50583021402`, including native helper tools and Android ARM64EC configure. These checks do not compile Wine runtime binaries.
