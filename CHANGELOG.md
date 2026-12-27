# Changelog

## Unreleased

## 0.3.1 - 2026-12-26

- The one C function declared here, `_NSGetExecutablePath`, comes from the
  [`libc`](https://github.com/magmalake/libc.mojo) package.

## 0.3.0 - 2026-12-26

### Changed

- Decompression is pure Mojo. libbrotlidec is not used, and libbrotlienc loads
  only when something is compressed. (#40)
- Compression calls libbrotlienc directly.
- `decompress_unsized` decodes once instead of retrying with bigger buffers.
- `decompress_into` may overwrite bytes of `dst` past the count it returns.

### Removed

- `decoder_version`, which gave libbrotlidec's version.
- The C shim, and with it the `brotli-shim` package.

## 0.2.6 - 2026-12-25

## 0.2.5 - 2026-12-21

### Changed

- Builds with pixi-build-mojo 0.3, pinned to `0.3.*`. The package stays a
  precompiled `.mojoc` (`pkg.format = "precompiled"`); 0.3 would otherwise
  ship the sources as a noarch package and reject `pkg.extra-args`.

## 0.2.4 - 2026-12-19

### Changed

- Pins lint-mojo 0.2.4.

## 0.2.3 - 2026-12-02

### Changed

- Pins lint-mojo 0.2.3.

## 0.2.2 - 2026-11-26

### Changed

- Pins lint-mojo 0.2.2.

## 0.2.1 - 2026-11-25

### Changed

- Pins lint-mojo 0.2.1.

## 0.2.0 - 2026-11-20

### Changed

- Pins lint-mojo 0.2.0.

## 0.1.4 - 2026-11-03

- The shim is found without `CONDA_PREFIX`: after `$CONDA_PREFIX/lib`,
  brotli looks next to the executable, in its `../lib`, and on the binary's
  rpath (the environment `mojo build` ran in), so a binary built with
  `pixi run mojo build` runs from a plain shell. The search lives in
  `src/brotli/_dlopen.mojo`, shared with the other magmalake tins that load
  a library.
- A shim that can't be found is an Error raised by the brotli call, naming
  the library and every place searched and saying to set `CONDA_PREFIX`.
  It used to abort.
- The fallback to `build/libbrotlimojo.*` relative to the working directory
  is gone: it named a file only brotli.mojo's own checkout had, and loading a
  library from the working directory isn't safe.
