# =============================================================================
# test_unpack_zstd.mojo: a compressed layer's digest and ceiling checks, and
# the blob file that is read.
#
# Ports crates/js-bundle/tests/stream_limits.rs (the extraction half):
#   a_zstd_layer_extracts_and_its_diff_id_is_checked,
#   a_stream_that_hashes_to_another_diff_id_is_refused,
#   a_decompression_bomb_is_stopped_at_the_ceiling (through `unpack_layer`),
#   an_uncompressed_layer_has_the_same_ceiling,
#   bytes_after_the_one_frame_are_refused,
#   a_truncated_zstd_layer_is_refused_wherever_it_is_cut and
#   a_blob_with_a_damaged_magic_is_refused (each through `unpack_layer`).
# The frame rules by themselves are in test_stream.mojo.
#
# What differs from Rust: `a_source_that_fails_is_a_read_error` is the blob file
# that cannot be read (`unpack_layer_file`, which reads the blob and then does
# what `unpack_layer` does): a missing file and a directory are `Stream(Read)`.
# Both the blob the Mojo packer makes and the Rust blob
# (`golden/layer.tar.zst`) are extracted.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import (
    DiffId,
    LayerEncoding,
    Limits,
    StreamError,
    UnpackError,
    compress,
    unpack_layer,
    unpack_layer_file,
)
from js_bundle._testing import Scratch, Tar, diff_id_of, limits, snapshot


def _small_tar() -> List[UInt8]:
    var tar = Tar()
    tar.dir("d")
    tar.file("d/f", "hello hello hello")
    return tar.end()


def _refusal(blob: List[UInt8], id: DiffId, lim: Limits) raises -> UnpackError:
    var scratch = Scratch()
    try:
        _ = unpack_layer(Span(blob), LayerEncoding.TarZstd, scratch.root_raw(), id, lim)
    except e:
        return e.copy()
    raise Error("extracted")


def _stream_error(blob: List[UInt8], id: DiffId, lim: Limits) raises -> StreamError:
    var err = _refusal(blob, id, lim)
    assert_true(err.kind == UnpackError.STREAM, String(err))
    return err.stream_error.value().copy()


def test_a_zstd_layer_extracts_and_its_diff_id_is_checked() raises:
    var tar = _small_tar()
    var blob = compress(Span(tar))
    var id = diff_id_of(Span(tar))
    var scratch = Scratch()
    var done = unpack_layer(Span(blob), LayerEncoding.TarZstd, scratch.root_raw(), id, limits())
    assert_equal(done.entries, UInt64(2))
    assert_equal(done.stream_bytes, UInt64(len(tar)))
    assert_true(done.diff_id == id)
    assert_equal(len(snapshot(scratch.root())), 2)


def test_a_stream_that_hashes_to_another_diff_id_is_refused() raises:
    var tar = _small_tar()
    var blob = compress(Span(tar))
    var other = Tar()
    other.dir("d")
    var other_bytes = other.end()
    var err = _refusal(blob, diff_id_of(Span(other_bytes)), limits())
    assert_true(err == UnpackError.diff_id(diff_id_of(Span(other_bytes)).as_str(), diff_id_of(Span(tar)).as_str()), String(err))


def test_a_decompression_bomb_is_stopped_at_the_ceiling() raises:
    var tar = Tar()
    tar.dir("d")
    var raw = tar.body()
    raw.extend(Span(List[UInt8](length=16 << 20, fill=0)))
    var blob = compress(Span(raw))
    assert_true(len(blob) * 100 < len(raw), "the bomb should compress at least 100 to 1")
    var tight = Limits(entries=10, bytes=64 << 10, model_bytes=1 << 28)
    var got = _stream_error(blob, diff_id_of(Span(raw)), tight)
    assert_true(got == StreamError.ceiling((64 << 10) + 1024), String(got))


def test_an_uncompressed_layer_has_the_same_ceiling() raises:
    var tar = Tar()
    tar.dir("d")
    var raw = tar.body()
    raw.extend(Span(List[UInt8](length=100_000, fill=0)))
    var scratch = Scratch()
    var tight = Limits(entries=10, bytes=64 << 10, model_bytes=1 << 28)
    var failed = Optional[UnpackError](None)
    var raw_id = diff_id_of(Span(raw))
    try:
        _ = unpack_layer(Span(raw), LayerEncoding.Tar, scratch.root_raw(), raw_id, tight)
    except e:
        failed = Optional[UnpackError](e.copy())
    assert_true(Bool(failed) and failed.value().kind == UnpackError.STREAM)
    assert_true(failed.value().stream_error.value().kind == StreamError.CEILING)


def test_bytes_after_the_one_frame_are_refused() raises:
    var tar = _small_tar()
    var blob = compress(Span(tar))
    var id = diff_id_of(Span(tar))
    var two = blob.copy()
    two.extend(Span(blob))
    var skippable = blob.copy()
    for v in [0x50, 0x2A, 0x4D, 0x18, 0, 0, 0, 0]:
        skippable.append(UInt8(v))
    var stray = blob.copy()
    stray.append(0)
    assert_true(_stream_error(two, id, limits()) == StreamError.trailing_bytes())
    assert_true(_stream_error(skippable, id, limits()) == StreamError.trailing_bytes())
    assert_true(_stream_error(stray, id, limits()) == StreamError.trailing_bytes())


def test_a_truncated_zstd_layer_is_refused_wherever_it_is_cut() raises:
    var tar = _small_tar()
    var blob = compress(Span(tar))
    var id = diff_id_of(Span(tar))
    for cut in range(len(blob)):
        var short = List[UInt8](Span(blob)[0:cut])
        assert_true(_stream_error(short, id, limits()) == StreamError.truncated(), "cut at " + String(cut))


def test_a_blob_with_a_damaged_magic_is_refused() raises:
    var tar = _small_tar()
    var blob = compress(Span(tar))
    blob[0] = blob[0] ^ 0x55
    assert_true(_stream_error(blob, diff_id_of(Span(tar)), limits()) == StreamError.not_zstd())


def test_the_rust_blob_extracts_through_the_file_form() raises:
    var tar = List[UInt8]()
    with open("golden/layer.tar", "r") as f:
        tar = f.read_bytes()
    var scratch = Scratch()
    var done = unpack_layer_file(
        "golden/layer.tar.zst", LayerEncoding.TarZstd, scratch.root(), diff_id_of(Span(tar)), limits()
    )
    assert_equal(done.stream_bytes, UInt64(len(tar)))
    assert_equal(done.entries, UInt64(15))


def test_a_blob_file_that_cannot_be_read_is_a_read_error() raises:
    var scratch = Scratch()
    var id = diff_id_of(Span(_small_tar()))
    var missing = Optional[UnpackError](None)
    try:
        _ = unpack_layer_file(scratch.outside() + "/missing", LayerEncoding.TarZstd, scratch.root(), id, limits())
    except e:
        missing = Optional[UnpackError](e.copy())
    assert_true(Bool(missing) and missing.value().kind == UnpackError.STREAM)
    assert_true(missing.value().stream_error.value().kind == StreamError.READ)
    var directory = Optional[UnpackError](None)
    try:
        _ = unpack_layer_file(scratch.outside(), LayerEncoding.TarZstd, scratch.root(), id, limits())
    except e:
        directory = Optional[UnpackError](e.copy())
    assert_true(Bool(directory) and directory.value().kind == UnpackError.STREAM)
    assert_true(directory.value().stream_error.value().kind == StreamError.READ)
    assert_equal(len(snapshot(scratch.root())), 0)


def test_a_stage_that_cannot_be_opened_is_refused() raises:
    var scratch = Scratch()
    var tar = _small_tar()
    var blob_path = scratch.outside() + "/layer.tar"
    with open(blob_path, "w") as f:
        f.write_bytes(tar)
    var failed = Optional[UnpackError](None)
    var tar_id = diff_id_of(Span(tar))
    try:
        _ = unpack_layer_file(blob_path, LayerEncoding.Tar, scratch.outside() + "/no-stage", tar_id, limits())
    except e:
        failed = Optional[UnpackError](e.copy())
    assert_true(Bool(failed) and failed.value().kind == UnpackError.CREATE)


def main() raises:
    test_a_zstd_layer_extracts_and_its_diff_id_is_checked()
    test_a_stream_that_hashes_to_another_diff_id_is_refused()
    test_a_decompression_bomb_is_stopped_at_the_ceiling()
    test_an_uncompressed_layer_has_the_same_ceiling()
    test_bytes_after_the_one_frame_are_refused()
    test_a_truncated_zstd_layer_is_refused_wherever_it_is_cut()
    test_a_blob_with_a_damaged_magic_is_refused()
    test_the_rust_blob_extracts_through_the_file_form()
    test_a_blob_file_that_cannot_be_read_is_a_read_error()
    test_a_stage_that_cannot_be_opened_is_refused()
    print("test_unpack_zstd: PASS")
