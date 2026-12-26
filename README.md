# brotli.mojo

[![mojoshelf](https://mojoshelf.org/badge/brotli-mojo.svg)](https://mojoshelf.org/tins/brotli-mojo) [![mojo nightly](https://mojoshelf.org/badge/brotli-mojo/nightly.svg)](https://mojoshelf.org/tins/brotli-mojo) [![Used by](https://mojourney.dev/badge/magmalake/brotli.mojo/used-by.svg)](https://mojourney.dev/repos/magmalake/brotli.mojo#used-by) [![Mojo version](https://mojourney.dev/badge/magmalake/brotli.mojo/mojo.svg)](https://mojourney.dev/repos/magmalake/brotli.mojo)

Brotli ([RFC 7932](https://www.rfc-editor.org/rfc/rfc7932)) for Mojo.
**Decompression is pure Mojo**, with no C library. Compression uses
libbrotlienc through a small C shim, loaded the first time something is
compressed.

Part of [**magmalake**](https://magmalake.org) — data lake building blocks in Mojo.

## Install

```sh
pixi shelf add brotli-mojo
```

Working with a coding agent? `npx skills add mojoshelf/mojoshelf --skill mojoshelf-consume --yes` teaches it to find and install tins itself — it installs the `shelf` CLI too.

That resolves the tin from [mojoshelf](https://mojoshelf.org) and adds it — along with the tins it depends on — as **pixi git source dependencies**. magmalake tins are not published to a conda channel, so `pixi add brotli-mojo` will not find them.

## Why brotli.mojo

`BROTLI` is one of the seven compression codecs in the Parquet spec, and it was
the last one [parquet.mojo](https://github.com/magmalake/parquet.mojo) could not
read — the single gap left in its run against
[apache/parquet-testing](https://github.com/apache/parquet-testing) once the
corrupt-checksum files were accounted for.

The decoder is written from RFC 7932: both prefix-code forms, context maps,
block-type switching, the distance cache, and the 122 KB static dictionary with
its 121 word transforms. The encoder is still the reference implementation's.

## Prerequisites

- [pixi](https://pixi.sh) — manages the Mojo toolchain and, for compression,
  conda-forge's `libbrotlienc` and `libbrotlicommon`.
- macOS (`osx-arm64`) or Linux (`linux-64`, `linux-aarch64`).

Everything else — the Mojo compiler, libbrotlienc, and the CMake shim build — is
resolved and built by `pixi install`.

## Use

```mojo
from brotli import compress, decompress, decompress_unsized

# Parquet BROTLI page: the page header carries the uncompressed length.
var page_stream = compress(page_bytes, quality=5)
var page = decompress(page_stream, uncompressed_size)

# Anything that did not record a length (a bare .br blob).
var blob = decompress_unsized(stream_bytes)
```

Build the shim once, then build a consumer with this package on the import
path:

```sh
pixi install                                              # builds libbrotlimojo.{dylib,so} -> $CONDA_PREFIX/lib
mojo build your.mojo -I ../brotli.mojo/src -o your-bin    # no link flags needed
```

Only `compress` and `encoder_version` need the shim. It is found at run time, with or without `CONDA_PREFIX`
(`src/brotli/_dlopen.mojo`): `$CONDA_PREFIX/lib/libbrotlimojo.dylib` (or `.so`;
CMake picks the platform's natural extension) first, then next to the
executable and in its `../lib`, then on the binary's rpath, which `mojo
build` points at the environment it built in. So a binary built with `pixi
run mojo build` also runs from a plain shell. When none has it, the first
such call raises an Error naming the places it looked and saying to set
`CONDA_PREFIX`.

## API

```mojo
def compress(
    data: Span[UInt8],
    quality: Int = DEFAULT_QUALITY,       # 11
    lgwin: Int = DEFAULT_WINDOW_BITS,     # 22
    mode: Int = MODE_GENERIC,
) raises -> List[UInt8]

def decompress(data: Span[UInt8], uncompressed_size: Int) raises -> List[UInt8]
def decompress_into(data: Span[UInt8], dst: Span[UInt8]) raises -> Int
def decompress_unsized(data: Span[UInt8]) raises -> List[UInt8]

def encoder_version() raises -> String
```

Constants: `MODE_GENERIC` / `MODE_TEXT` / `MODE_FONT`, `MIN_QUALITY` (0) /
`MAX_QUALITY` (11) / `DEFAULT_QUALITY` (11), `MIN_WINDOW_BITS` (10) /
`MAX_WINDOW_BITS` (24) / `DEFAULT_WINDOW_BITS` (22).

**A Brotli stream records no uncompressed size** — not in a header, not in a
trailer — which is why there are sized and unsized entry points:

- `decompress(data, uncompressed_size)` is the Parquet path. The page header
  carries `uncompressed_page_size`, so the buffer is sized exactly and the
  stream is decoded in a single pass. A stream that decodes to a different
  length is treated as corrupt.
- `decompress_unsized(data)` grows its output as it goes: each meta-block says
  how many bytes it adds. Prefer the sized form when the size is known, since it
  allocates once.

`quality` defaults to libbrotli's own `BROTLI_DEFAULT_QUALITY` of 11, which is
*slow*: single-digit MB/s on large inputs. For Parquet pages, 4 or 5 is the
usual trade.

All functions raise with a descriptive message on corrupt, truncated or
oversized input, and the decoder never reads or writes outside its buffers.
`decompress_into` may overwrite bytes of `dst` past the count it returns.

## Test

```sh
pixi run test     # Mojo 1.3.0
```

The tests cover round trips at 0 B, 1 B, 1 KiB, 1 MiB (compressible) and 1 MiB
(random); across qualities 0/1/5/9/11, window sizes 10/16/24, and all three
encoder modes; the sized, into-buffer and unsized decompress paths; and the
corrupt / truncated / buffer-too-small / wrong-size error paths.

The **known-vector** tests are the ones that matter. Three streams produced by
CPython's `brotli` package are baked in as constants (no Python dependency at
run time) and decoded here: a quality-11 stored block, a quality-5 stream that
exercises the Huffman tables and Brotli's static dictionary, and a quality-9
stream that is all back-references. Round-tripping a codec against itself only
proves its two halves agree — parquet.mojo's ALP decoder read every file without
error on its first build and produced entirely wrong values.

`test/cli_test.sh` then decodes streams from the reference `brotli` tool: every
quality and three window sizes, over prose, code, a binary, integers, noise and
runs, and one generated stream that uses all 121 dictionary transforms. It cuts
streams short and decodes 62,000 damaged ones between guard bytes.

During development the decoder was also compared with libbrotlidec 1.2.1 on
60,000 damaged streams: both accepted and refused the same ones, with the same
bytes.

## Perf

```sh
pixi run -e bench bench
pixi run -e bench bench -- --json       # every repetition, for tracking
pixi run -e bench bench -- --only bench_decompress
```

Decompression against libbrotlidec 1.2.1, on an x86-64 Linux machine, one core,
in 1 MiB blocks. MB/s of **uncompressed** data, best of 20 passes, for streams
made at quality 5 and 11.

| Input | brotli.mojo q5 | libbrotlidec q5 | brotli.mojo q11 | libbrotlidec q11 |
|---|---:|---:|---:|---:|
| Markdown, 600 KB | 407 | 436 | 352 | 394 |
| Mojo source, 1 MB | 572 | 618 | 544 | 616 |
| An executable, 1 MB | 306 | 311 | 263 | 284 |
| Increasing `Int64`s, 400 KB | 489 | 489 | 490 | 490 |
| HTML, 500 KB | 839 | 894 | 684 | 775 |

Over qualities 1, 5, 9 and 11, in 64 KiB and 1 MiB blocks, it runs at 82 to
109% of libbrotlidec's speed. The exception is integers at quality 9, at 65 to
79%.

`pixi run -e bench bench` measures compression, which is libbrotlienc's speed,
and decompression, on 16 MiB of a repeating phrase: an upper bound, not a
prediction for real data. There is no quality-11 compression benchmark, since a
pass takes seconds. Every push to `main` re-runs them on a GitHub runner and
appends to a history published at
[magmalake.github.io/brotli.mojo/benchmarks](https://magmalake.github.io/brotli.mojo/benchmarks/).

## Shim build

`shim/` is a [pixi-build-cmake](https://pixi.sh) package: `CMakeLists.txt` links
`shim/brotli_wrapper.c` against conda-forge's `libbrotlienc` and
`libbrotlicommon`, producing `libbrotlimojo.{dylib,so}` (natural extension per
platform), installed to `$CONDA_PREFIX/lib` by `pixi install`. Those packages
ship only shared objects; `include/brotli/*.h` comes from the separate `brotli`
package, which is a host-dependency of the shim for that reason alone.

**Why a C shim, not calling libbrotli directly?** A single-call API means Mojo never reads back internal library
state after a foreign call, and `dlopen`ing the shim at runtime means consumers
never need `-l` link flags. The handle is opened once per process and never
closed — on macOS a `dlopen`/`dlclose` cycle of an already-resident library
costs around 450 µs — and is passed as a borrowed parameter to each worker function so Mojo's
ASAP destruction cannot `dlclose` the library before the C call inside that
worker runs.

## Status / scope

- One-shot only. There are no streaming `Compressor`/`Decompressor` types the
  way `zstd.mojo` has them — Parquet pages and Puffin blobs are whole-buffer
  operations, and nothing in magmalake needs Brotli incrementally yet.
- Lengths are 64-bit throughout: a Brotli Parquet column chunk can exceed 2 GiB,
  and the one Brotli file in apache/parquet-testing does.
- Large-window Brotli, an extension with windows over 16 MiB, raises. Parquet
  doesn't use it.
- Trailing bytes after a complete stream are ignored, matching what Parquet
  readers do with page padding.
- Custom dictionaries (`BrotliEncoderAttachPreparedDictionary` and friends) are
  not exposed. Parquet does not use them.

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

The decoder's constant tables come from [Brotli](https://github.com/google/brotli)
(MIT, see NOTICE). libbrotlienc is not vendored: it is resolved from conda-forge
at install time.
