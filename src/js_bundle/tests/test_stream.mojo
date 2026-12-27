# =============================================================================
# test_stream.mojo: the compressed side of a layer: the zstd limits of the
# bundle format, one frame, no dictionary, a window of at most 8 MiB.
#
# Ports crates/js-bundle/tests/stream_limits.rs (the stream half; the digest
# and extraction half is test_unpack_zstd.mojo):
#   a_decompression_bomb_is_stopped_at_the_ceiling,
#   bytes_after_the_one_frame_are_refused,
#   a_truncated_zstd_layer_is_refused_wherever_it_is_cut,
#   a_blob_with_a_damaged_magic_is_refused, a_malformed_frame_is_corrupt,
#   the_zstd_window_is_capped_at_8_mib,
#   frames_with_a_dictionary_or_another_shape_are_refused and
#   compression_is_deterministic.
#
# Not ported: `a_read_into_an_empty_buffer_reads_nothing` and
# `a_source_that_fails_is_a_read_error` test the Rust `Read` adapter; Mojo takes
# the bytes in memory, so there is no reader to fail. The failing source is the
# blob file that cannot be read, in test_unpack_zstd.mojo.
#
# What differs from Rust: `read_frame_head` is the check `Decoder::new` makes of
# the head, callable on its own; `decode_layer` decodes the one frame to its
# end under a ceiling on the decompressed bytes. The Mojo `compress` is libzstd
# (level 3) and writes no content checksum, so no test compares its bytes with
# the Rust encoder's.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import MAX_WINDOW_BYTES, StreamError, compress, decode_layer, read_frame_head
from js_bundle._testing import Tar, b


def _small_tar() -> List[UInt8]:
    var tar = Tar()
    tar.dir("d")
    tar.file("d/f", "hello hello hello")
    return tar.end()


def _head(descriptor: UInt8, rest: List[UInt8]) -> List[UInt8]:
    """A frame header: magic, descriptor, and the bytes that follow it."""
    var out = List[UInt8](UInt8(0x28), UInt8(0xB5), UInt8(0x2F), UInt8(0xFD), descriptor)
    out.extend(Span(rest))
    return out^


def _le(value: UInt64, width: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(width):
        out.append(UInt8((value >> UInt64(8 * i)) & 0xFF))
    return out^


def _head_error(bytes: List[UInt8]) raises -> StreamError:
    """The refusal of `read_frame_head`; raises `Error` when it accepts."""
    try:
        _ = read_frame_head(Span(bytes))
    except e:
        return e.copy()
    raise Error("accepted a head")


def _decode_error(blob: List[UInt8], ceiling: UInt64) raises -> StreamError:
    """The refusal of `decode_layer`; raises `Error` when it decodes."""
    try:
        _ = decode_layer(Span(blob), ceiling)
    except e:
        return e.copy()
    raise Error("decoded")


def _accepts(bytes: List[UInt8]) raises:
    _ = read_frame_head(Span(bytes))


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def test_a_layer_compresses_to_one_frame_that_decodes_to_the_tar() raises:
    var tar = _small_tar()
    var blob = compress(Span(tar))
    assert_true(blob[0] == 0x28 and blob[1] == 0xB5 and blob[2] == 0x2F and blob[3] == 0xFD)
    var head = read_frame_head(Span(blob))
    assert_true(head.window_bytes <= MAX_WINDOW_BYTES)
    assert_true(decode_layer(Span(blob), UInt64(len(tar))) == tar)
    assert_true(decode_layer(Span(blob), UInt64(len(tar)) + 1) == tar)


def test_a_decompression_bomb_is_stopped_at_the_ceiling() raises:
    var tar = Tar()
    tar.dir("d")
    var raw = tar.body()
    raw.extend(Span(List[UInt8](length=16 << 20, fill=0)))
    var blob = compress(Span(raw))
    assert_true(len(blob) * 100 < len(raw), "the bomb should compress at least 100 to 1")
    var ceiling = UInt64((64 << 10) + 1024)
    assert_true(_decode_error(blob, ceiling) == StreamError.ceiling(ceiling))


def test_the_ceiling_is_a_bound_on_the_decompressed_bytes_and_not_on_the_frames_claim() raises:
    var raw = List[UInt8](length=100_000, fill=7)
    var blob = compress(Span(raw))
    assert_true(decode_layer(Span(blob), 100_000) == raw)
    assert_true(_decode_error(blob, 99_999) == StreamError.ceiling(99_999))
    assert_true(_decode_error(blob, 1) == StreamError.ceiling(1))


def test_bytes_after_the_one_frame_are_refused() raises:
    var blob = compress(Span(_small_tar()))
    var two = blob.copy()
    two.extend(Span(blob))
    var skippable = blob.copy()
    skippable.extend(Span(_bytes(0x50, 0x2A, 0x4D, 0x18, 0, 0, 0, 0)))
    var stray = blob.copy()
    stray.append(0)
    assert_true(_decode_error(two, 1 << 20) == StreamError.trailing_bytes(), "a second frame")
    assert_true(_decode_error(skippable, 1 << 20) == StreamError.trailing_bytes(), "a skippable frame")
    assert_true(_decode_error(stray, 1 << 20) == StreamError.trailing_bytes(), "a stray byte")


def test_a_truncated_zstd_layer_is_refused_wherever_it_is_cut() raises:
    var blob = compress(Span(_small_tar()))
    for cut in range(len(blob)):
        var short = List[UInt8](Span(blob)[0:cut])
        assert_true(_decode_error(short, 1 << 20) == StreamError.truncated(), "cut at " + String(cut))


def test_a_blob_with_a_damaged_magic_is_refused() raises:
    var blob = compress(Span(_small_tar()))
    blob[0] = blob[0] ^ 0x55
    assert_true(_decode_error(blob, 1 << 20) == StreamError.not_zstd())


def test_a_malformed_frame_is_corrupt() raises:
    # a block header of the reserved type (3) is a malformed frame, not a truncated one
    var bytes = _head(0x00, _bytes(0x68))
    bytes.extend(Span(_bytes(0x07, 0, 0, 0, 0, 0, 0, 0)))
    var got = _decode_error(bytes, 1 << 20)
    assert_true(got.kind == StreamError.CORRUPT, String(got))


def test_the_zstd_window_is_capped_at_8_mib() raises:
    assert_equal(MAX_WINDOW_BYTES, UInt64(8 << 20))
    # window descriptor: exponent 13 is 8 MiB; mantissa 1 adds an eighth
    _accepts(_head(0x00, _bytes(13 << 3)))
    var over = _head_error(_head(0x00, _bytes((13 << 3) | 1)))
    assert_true(over == StreamError.window((8 << 20) + (1 << 20), 8 << 20), String(over))
    # single segment: the content size is the window; one byte (flag 0), two bytes (flag 1, plus 256),
    # four (flag 2) and eight (flag 3)
    _accepts(_head(0x20, _bytes(200)))
    _accepts(_head(0x60, _bytes(0, 0)))
    _accepts(_head(0xA0, _le(1 << 20, 4)))
    assert_true(_head_error(_head(0xA0, _le(9 << 20, 4))) == StreamError.window(9 << 20, 8 << 20))
    assert_true(_head_error(_head(0xE0, _le(UInt64(1) << 40, 8))) == StreamError.window(UInt64(1) << 40, 8 << 20))


def test_frames_with_a_dictionary_or_another_shape_are_refused() raises:
    for flag in range(1, 4):
        assert_true(
            _head_error(_head(UInt8(flag), _bytes(0x68, 1, 1, 1, 1))) == StreamError.dictionary(), String(flag)
        )
    assert_true(_head_error(_head(0x08, _bytes(0x68))).kind == StreamError.CORRUPT)
    for magic in List[UInt64](0x184D2A50, 0x184D2A5F):
        var bytes = _le(magic, 4)
        bytes.extend(Span(_bytes(0, 0, 0, 0)))
        assert_true(_head_error(bytes) == StreamError.skippable_frame())
    assert_true(_head_error(b("PK\x03\x04\x00")) == StreamError.not_zstd())
    assert_true(_head_error(_bytes(0x1F, 0x8B, 0x08, 0, 0)) == StreamError.not_zstd())
    assert_true(_head_error(List[UInt8]()) == StreamError.truncated())
    assert_true(_head_error(_bytes(0x28, 0xB5, 0x2F)) == StreamError.truncated())
    assert_true(_head_error(_head(0x00, List[UInt8]())) == StreamError.truncated())


def test_compression_is_deterministic() raises:
    var data = List[UInt8]()
    for i in range(100_000):
        data.append(UInt8(i % 251))
    assert_true(compress(Span(data)) == compress(Span(data)))
    assert_true(compress(Span(data)) != compress(Span(data)[1:]))


def test_the_messages_of_the_stream_errors() raises:
    assert_equal(String(StreamError.truncated()), "the stream ended early")
    assert_equal(String(StreamError.ceiling(65536)), "the decompressed stream passed its ceiling of 65536 bytes")
    assert_equal(String(StreamError.skippable_frame()), "the stream has a skippable zstd frame")
    assert_equal(String(StreamError.not_zstd()), "the stream is not a zstd frame")
    assert_equal(String(StreamError.dictionary()), "the zstd frame names a dictionary")
    assert_equal(
        String(StreamError.window(9 << 20, 8 << 20)), "the zstd window of 9437184 bytes is over the limit of 8388608"
    )
    assert_equal(String(StreamError.trailing_bytes()), "bytes follow the zstd frame")
    assert_equal(String(StreamError.read("no disk")), "reading the source: no disk")
    assert_equal(String(StreamError.corrupt("zstd error 20")), "malformed zstd: zstd error 20")
    assert_true(StreamError.ceiling(1) != StreamError.ceiling(2))
    assert_true(StreamError.read("a") != StreamError.corrupt("a"))
    assert_false(StreamError.truncated() != StreamError.truncated())


def main() raises:
    test_a_layer_compresses_to_one_frame_that_decodes_to_the_tar()
    test_a_decompression_bomb_is_stopped_at_the_ceiling()
    test_the_ceiling_is_a_bound_on_the_decompressed_bytes_and_not_on_the_frames_claim()
    test_bytes_after_the_one_frame_are_refused()
    test_a_truncated_zstd_layer_is_refused_wherever_it_is_cut()
    test_a_blob_with_a_damaged_magic_is_refused()
    test_a_malformed_frame_is_corrupt()
    test_the_zstd_window_is_capped_at_8_mib()
    test_frames_with_a_dictionary_or_another_shape_are_refused()
    test_compression_is_deterministic()
    test_the_messages_of_the_stream_errors()
    print("test_stream: PASS")
