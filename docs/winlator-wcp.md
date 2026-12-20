# Winlator WCP packaging

This branch ports DroidDeck-Proton 11-19.2 to Android ARM64EC/Bionic for Winlator. Linux is used only as the GitHub Actions build host; the package must contain Android runtime binaries, not a desktop Linux Proton runtime.

## Output

The manual Android build workflow produces:

- `proton-11-19.2-arm64ec.wcp`
- XZ-compressed TAR archive (Winlator's ContentsManager reads the profile at the archive root)
- `profile.json`, `bin/`, `lib/`, `share/`, `prefixPack.txz`, and `build-info.json`
- Content type `Proton`, version name `11-19.2-arm64ec`, version code `111902`

Winlator forms the installed entry name as `Proton-11-19.2-arm64ec-111902` and installs it under:

```
files/contents/Proton/11-19.2-arm64ec-111902/
```

The Winlator `WineInfo` parser removes the final version-code suffix and resolves `proton-11-19.2-arm64ec` as Wine version `11`, subversion `19.2`, architecture `arm64ec`. The build script sets Wine's compiled-in prefix to the same installed component path.

## Profile contract

The profile uses the fields parsed by Winlator's `ContentProfile` and `ContentsManager`:

- `type: Proton`
- `versionName: 11-19.2-arm64ec`
- `versionCode: 111902`
- `description`
- `files: []`
- `wine.binPath: bin`
- `wine.libPath: lib`
- `wine.prefixPack: prefixPack.txz`

The component is a Wine runtime component, not a wrapper around a Linux Proton distribution. DXVK, VKD3D and FEXCore are not bundled because Winlator manages those separately.

## Android runtime requirements

- Target ABI: `aarch64-linux-android35` (Bionic), with ARM64EC, AArch64 and i386 Windows PE support.
- The Winlator container creator uses `aarch64-windows` for the ARM64 system32 builtins and `i386-windows` for WoW64 syswow64 builtins. The component packager requires both directories; the `arm64ec` identifier selects the ARM64EC Wine runtime, it is not a substitute for Winlator's `aarch64-windows` system32 directory.
- The Wine loader must use `/system/bin/linker64`.
- Runtime shared libraries are resolved from Winlator ImageFs:
  `/data/data/com.winlator.cmod/files/imagefs/usr/lib`.
- The build sysroot (TermuxFS) is not a runtime dependency and must not leak into ELF dependencies or RPATH/RUNPATH.
- The package must not contain desktop `x86_64-unix` or `i386-unix` runtime trees.
- The Wine prefix is sourced from the pinned Android Bionic ARM64EC Wine 11 prefix archive in `GameNative/bionic-prefix-files`. Build-tree symlinks to generated Wine DLLs are removed from the prefix; Winlator installs builtins from the component runtime.

## Build and validation

The workflow first applies Android reference patches and Winlator-specific adaptations, then configures and compiles Wine for Android ARM64EC. It validates the Android ELF interpreter, architecture, Winlator ImageFs runtime path, absence of glibc/Termux dependencies, required Wine runtime files and prefix structure before packaging.

The WCP packager self-test uses a synthetic runtime tree to verify archive structure, profile fields, relative launcher symlink, nested prefix archive and removal of build-tree symlinks. It does not claim that a real Wine runtime has been compiled or run.

The full build workflow is manual-only. Configure smoke tests and patch audits do not compile Wine runtime binaries. A successful WCP build still requires runtime validation in Winlator on the target device.
