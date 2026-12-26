/*
 * brotli.mojo — minimal libbrotlienc wrapper for Mojo FFI.
 *
 * Mirrors zstd.mojo's and lz4.mojo's shims: one C call per operation, so Mojo
 * never has to read back internal library state after a foreign call. Pointer
 * arguments are void* (passed from Mojo as an address-sized Int); lengths and
 * return values are `long long`, because a
 * Brotli Parquet column chunk can legitimately exceed 2 GiB (the one Brotli
 * file in apache/parquet-testing does). The caller pre-allocates the output
 * buffer; the return is bytes-written (>=0) or a negative sentinel.
 *
 * Build: shim/CMakeLists.txt -> $CONDA_PREFIX/lib/libbrotlimojo.{dylib,so}
 */

#include <brotli/encode.h>

#define BRM_ERR_GENERIC   (-1)
#define BRM_ERR_TOO_SMALL (-2)

/* ------------------------------------------------------------------ */
/* Encoder                                                            */
/* ------------------------------------------------------------------ */

/* Upper bound on the compressed size of `in_len` bytes. Brotli returns 0 for
 * an input so large the bound would overflow; normalize that to an error. */
long long brm_max_compressed_size(long long in_len) {
    size_t bound = BrotliEncoderMaxCompressedSize((size_t)in_len);
    if (bound == 0) return BRM_ERR_GENERIC;
    return (long long)bound;
}

/* quality 0..11 (11 = BROTLI_DEFAULT_QUALITY), lgwin 10..24 window bits
 * (22 = BROTLI_DEFAULT_WINDOW), mode 0 generic / 1 text / 2 font.
 * Returns bytes written, or BRM_ERR_TOO_SMALL — BrotliEncoderCompress reports
 * a single BROTLI_FALSE for every failure, and with a buffer sized by
 * brm_max_compressed_size the only reachable one is a short destination. */
long long brm_compress(const void *in_buf, long long in_len,
                       void *out_buf, long long out_cap,
                       int quality, int lgwin, int mode) {
    size_t encoded_size = (size_t)out_cap;
    BROTLI_BOOL ok = BrotliEncoderCompress(
        quality, lgwin, (BrotliEncoderMode)mode,
        (size_t)in_len, (const uint8_t *)in_buf,
        &encoded_size, (uint8_t *)out_buf
    );
    if (!ok) return BRM_ERR_TOO_SMALL;
    return (long long)encoded_size;
}

long long brm_encoder_version(void) {
    return (long long)BrotliEncoderVersion();
}
