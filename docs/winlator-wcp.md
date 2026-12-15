# Winlator WCP packaging format test

> **Not an Android Wine build.** The current input comes from DroidDeck-Proton's SteamRT Linux aarch64 build. Wrapping those ELF binaries in a Winlator WCP archive does not convert them to Android/Bionic binaries. This artifact must not be installed or presented as the Redmi 14C runtime. The WCP script and self-test currently validate archive layout only.

This branch keeps the upstream DroidDeck-Proton **11-14.8** Wine source and adds a separate packaging path for Winlator. It does not patch Wine or change the upstream Proton pins.

## Output

When explicitly enabled, the reusable Linux reference workflow can produce a second artifact after the original SteamRT Linux tarball passes verification. It is named as a layout smoke test, not as an Android runtime:

- `proton-11-14.8-linux-layout-smoke-test-not-android-wcp` (artifact name)
- XZ-compressed tar archive, with `profile.json` at its root
- Content type `Proton`, profile version `11-14.8-arm64ec`, version code `1`
- Runtime layout: `bin/`, `bin-arm64/`, `lib/`, `share/`, `prefixPack.txz`, and the pinned `build-info.json` provenance record

Winlator forms the installed entry name as `Proton-11-14.8-arm64ec-1`. Its `WineInfo` parser removes the content version code and resolves the remaining identifier as Proton **11-14.8**, architecture **arm64ec**.

## Runtime details

- The package retains the complete ARM64 build `files/` tree so Wine-side libraries are not accidentally omitted.
- The ARM64EC Wine loader and both ARM64EC and i386 Windows DLL trees are required.
- The packager validates the build-info record against Wine source commit `23ea0b02ace10ef0fe19e34d3ade6c421dce4ff8` on `banner-proton/11.14` and embeds that record in the WCP.
- The new Media Foundation path is carried by `lib/wine/aarch64-unix/winedmo.so` and `lib/wine/aarch64-windows/winedmo.dll`; the packager fails if either is missing.
- The prefix archive contains a top-level `.wine/` directory, which is what Winlator's container creator extracts into the container home.
- Build-tree symlinks from the generated prefix back into `lib/wine/` are removed. Winlator copies the matching ARM64EC/i386 builtin DLLs from the installed component into `system32` and `syswow64` when creating a container.
- FEXCore remains a separate Winlator component. The branch pins FEX-2612.1; Winlator's default FEXCore line is 2611. Runtime compatibility still needs device validation.

## Validation

The packaging self-test builds a small synthetic dist tree and checks:

- XZ/tar structure and required WCP profile fields;
- exact Wine source provenance in `build-info.json`;
- the Winlator ARM64EC version identifier parser;
- the `bin -> bin-arm64` launcher link;
- the nested `prefixPack.txz` layout;
- removal of generated `lib/wine` symlinks from the prefix.

The packaging smoke test is disabled by default and runs only when `package_linux_layout_test` is explicitly enabled by a workflow caller. The Linux release job is disabled on this branch. This proves archive structure only. No Android Unix runtime is built here; no Winlator APK is built or installed.
