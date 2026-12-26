"""`brotli` — Brotli (RFC 7932): the decoder in pure Mojo, the encoder from
libbrotlienc.

Brotli is a Parquet page codec (`CompressionCodec.BROTLI`). A Brotli stream
records **no uncompressed size** anywhere — not in a header, not in a trailer —
which shapes this API:

- `decompress(data, uncompressed_size)` is the Parquet path. A page header
  carries `uncompressed_page_size`, so the output buffer can be sized exactly.
- `decompress_unsized(data)` is for everything else (a bare `.br` file, a blob
  from somewhere that did not record a length). It grows the output as it goes.

Decompression makes no foreign calls and takes untrusted input: a corrupt or
truncated stream raises, and nothing is read or written out of bounds.

Compression goes through a thin C shim (shim/brotli_wrapper.c, built to
$CONDA_PREFIX/lib/libbrotlimojo.{dylib,so} by the brotli-shim pixi package),
one C call per operation. The shim is loaded by the first `compress`, **once
per process**, and never closed (`_LIB` below). The handle is passed as an
`imm` borrow to the worker function, so Mojo's ASAP destruction cannot
`dlclose` the library between `get_function` and the call it returned.
"""

from std.sys import CompilationTarget

from ._decode import Decoder
from ._dlopen import open_library
from std.ffi import _Global, OwnedDLHandle, c_int, c_long_long


comptime MODE_GENERIC = 0
"""No assumption about the input (`BROTLI_MODE_GENERIC`). The Parquet default."""
comptime MODE_TEXT = 1
"""UTF-8 text (`BROTLI_MODE_TEXT`)."""
comptime MODE_FONT = 2
"""WOFF 2.0 font data (`BROTLI_MODE_FONT`)."""

comptime MIN_QUALITY = 0
comptime MAX_QUALITY = 11
comptime DEFAULT_QUALITY = 11
"""`BROTLI_DEFAULT_QUALITY`. Slow and small; 4–5 is the usual Parquet trade."""
comptime MIN_WINDOW_BITS = 10
comptime MAX_WINDOW_BITS = 24
comptime DEFAULT_WINDOW_BITS = 22
"""`BROTLI_DEFAULT_WINDOW` — a 4 MiB sliding window."""


comptime _SHIM_FILE = (
    "libbrotlimojo.dylib"
    if CompilationTarget.is_macos()
    else "libbrotlimojo.so"
)
"""The shim's file name: CMake gives it the platform's shared-library
extension."""


struct _Shim(Movable):
    """The process-wide shim handle, or why it couldn't be opened."""

    var handle: Optional[OwnedDLHandle]
    var error: String

    def __init__(out self):
        try:
            self.handle = open_library("brotli.mojo", _SHIM_FILE)
            self.error = String("")
        except e:
            self.handle = None
            self.error = String(e)


def _open_lib() -> _Shim:
    """`dlopen` the shim, once, for the life of the process. A failure is
    kept and raised by `_lib()` on every use, never an abort."""
    return _Shim()


comptime _LIB = _Global["brotli_mojo_shim", _open_lib]
"""The shim handle, opened on first use and never closed.

`dlopen`/`dlclose` is not free — on macOS a full open/close cycle of an
already-resident library measures around 450 microseconds, orders of magnitude
more than decompressing a Parquet page. One process-wide handle removes that
fixed cost; `dlsym` on the cached handle costs ~400 ns. `_Global` initialises
exactly once even under concurrent first use, so the handle is safe to reach
from worker threads.
"""


def _lib() raises -> ref[MutUnsafeUntrackedOrigin] OwnedDLHandle:
    """The cached handle, borrowed. Never destroy the referent.

    Raises:
        Error: If the shim can't be found (see `_dlopen.open_library`).
    """
    ref shim = _LIB.get_or_create_ptr()[]
    if not shim.handle:
        raise Error(shim.error)
    return shim.handle.unsafe_value()


def _ptr_of(data: Span[UInt8, _]) -> Int:
    """Address of `data`'s backing storage, or 0 for an empty span (the C side
    never dereferences the pointer when the length is 0)."""
    if len(data) == 0:
        return 0
    return Int(data.unsafe_ptr())


# ===----------------------------------------------------------------------===#
# Compression
# ===----------------------------------------------------------------------===#


def _do_compress(
    imm lib: OwnedDLHandle,
    data: Span[UInt8, _],
    quality: Int,
    lgwin: Int,
    mode: Int,
) raises -> List[UInt8]:
    var bound_fn = lib.get_function[c_long_long]("brm_max_compressed_size")
    var compress_fn = lib.get_function[c_long_long]("brm_compress")

    var in_len = len(data)
    var cap = Int(bound_fn(c_long_long(in_len)))
    if cap <= 0:
        raise Error(
            "brotli.compress: input too large to bound ("
            + String(in_len)
            + " bytes)"
        )

    var out = List[UInt8](capacity=cap)
    out.resize(cap, 0)
    var written = Int(
        compress_fn(
            _ptr_of(data),
            c_long_long(in_len),
            Int(out.unsafe_ptr()),
            c_long_long(cap),
            c_int(quality),
            c_int(lgwin),
            c_int(mode),
        )
    )
    if written < 0:
        raise Error("brotli.compress failed (rc=" + String(written) + ")")
    out.resize(written, 0)
    return out^


def compress(
    data: Span[UInt8, _],
    quality: Int = DEFAULT_QUALITY,
    lgwin: Int = DEFAULT_WINDOW_BITS,
    mode: Int = MODE_GENERIC,
) raises -> List[UInt8]:
    """Compress `data` into a single Brotli stream.

    Zero-length `data` is a real (if degenerate) case: Brotli emits a valid
    one-byte stream that decodes back to nothing.

    Args:
        data: Bytes to compress.
        quality: 0..11; higher is slower and smaller. 11 is libbrotli's own
            default and is *very* slow on large inputs — 4 or 5 is the usual
            choice for Parquet pages.
        lgwin: Sliding-window size in bits, 10..24 (22 = 4 MiB).
        mode: `MODE_GENERIC`, `MODE_TEXT`, or `MODE_FONT` — a hint that
            selects the encoder's context model.
    """
    ref lib = _lib()
    return _do_compress(lib, data, quality, lgwin, mode)


# ===----------------------------------------------------------------------===#
# Decompression, in Mojo. Brotli streams carry no uncompressed size, so the
# sized and unsized paths are genuinely different operations.
# ===----------------------------------------------------------------------===#


def _failed(data: Span[UInt8, _], cause: Error) -> Error:
    var message = String(cause)
    if message == "truncated":
        return Error(
            "brotli.decompress: input ended mid-stream (truncated after ",
            len(data),
            " bytes)",
        )
    return Error("brotli.decompress: ", message)


def _decompress_into(
    data: Span[UInt8, _], dst: Span[mut=True, UInt8, _]
) raises -> Optional[Int]:
    """Decode `data` into `dst` and return the size, or None if it doesn't
    fit."""
    var decoder = Decoder(data)
    var written = 0
    while True:
        try:
            guard case .some(size) = decoder.next() else:
                return written
            if size > len(dst) - written:
                return None
            decoder.decode(dst, written)
            written += size
        except e:
            raise _failed(data, e)


def decompress_into(
    data: Span[UInt8, _], dst: Span[mut=True, UInt8, _]
) raises -> Int:
    """Decompress a Brotli stream into a caller-supplied buffer, returning the
    number of bytes written. When `dst` is larger than that, some of the bytes
    after them may have been overwritten.

    Raises if `dst` is too small — Brotli records no uncompressed size, so this
    cannot grow the buffer for you. Use `decompress_unsized` when the size is
    genuinely unknown."""
    guard case .some(written) = _decompress_into(data, dst) else:
        raise Error(
            "brotli.decompress_into: destination too small (",
            len(dst),
            " bytes)",
        )
    return written


def decompress(
    data: Span[UInt8, _], uncompressed_size: Int
) raises -> List[UInt8]:
    """Decompress a Brotli stream whose decoded length is already known — the
    Parquet page path, where `uncompressed_page_size` comes from the page
    header. `uncompressed_size` must be exact; a stream that decodes to a
    different length is treated as corrupt."""
    if uncompressed_size < 0:
        raise Error("brotli.decompress: negative size")
    var out = List[UInt8]()
    out.resize(unsafe_uninit_length=uncompressed_size)
    guard case .some(written) = _decompress_into(data, Span(out)) else:
        raise Error(
            "brotli.decompress: stream decodes to more than the ",
            uncompressed_size,
            " bytes it was said to hold",
        )
    if written != uncompressed_size:
        raise Error(
            "brotli.decompress: size mismatch (got ",
            written,
            ", expected ",
            uncompressed_size,
            ")",
        )
    return out^


def decompress_unsized(data: Span[UInt8, _]) raises -> List[UInt8]:
    """Decompress a Brotli stream of unknown decoded length. Each meta-block
    says how much it adds, so the output grows as the stream is read."""
    var decoder = Decoder(data)
    var out = List[UInt8]()
    while True:
        try:
            guard case .some(size) = decoder.next() else:
                return out^
            var written = len(out)
            if written + size > out.capacity():
                out.reserve(max(written + size, 2 * written))
            out.resize(unsafe_uninit_length=written + size)
            decoder.decode(Span(out), written)
        except e:
            raise _failed(data, e)


# ===----------------------------------------------------------------------===#
# Library version.
# ===----------------------------------------------------------------------===#


def _format_version(raw: Int) -> String:
    """libbrotli packs its version as `(major << 24) | (minor << 12) | patch`.
    """
    return String(
        (raw >> 24) & 0xFF, ".", (raw >> 12) & 0xFFF, ".", raw & 0xFFF
    )


def encoder_version() raises -> String:
    """The libbrotlienc version this process is linked against, e.g. "1.1.0".
    """
    ref lib = _lib()
    var version_fn = lib.get_function[c_long_long]("brm_encoder_version")
    return _format_version(Int(version_fn()))
