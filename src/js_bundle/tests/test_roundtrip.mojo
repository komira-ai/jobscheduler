# =============================================================================
# test_roundtrip.mojo: pack, then unpack: the same tree.
#
# Ports crates/js-bundle/tests/roundtrip.rs:
#   a_packed_layer_unpacks_to_the_same_tree,
#   a_packed_tar_unpacks_to_the_same_tree and
#   the_configs_numbers_are_exactly_the_extractors_limits.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import LayerEncoding, Limits, StreamError, UnpackError, pack_layer, pack_tar, unpack_layer
from js_bundle._testing import Scratch, fixture, limits, mode_of, snapshot


def _fixture_tree(reverse: Bool) raises -> Scratch:
    var scratch = Scratch()
    fixture(scratch.root(), reverse)
    return scratch^


def test_a_packed_layer_unpacks_to_the_same_tree() raises:
    var source = _fixture_tree(False)
    var packed = pack_layer(source.root())
    var out = Scratch()
    var done = unpack_layer(Span(packed.blob), LayerEncoding.TarZstd, out.root_raw(), packed.diff_id, limits())
    assert_true(snapshot(source.root()) == snapshot(out.root()))
    assert_equal(done.entries, packed.entries)
    assert_true(done.diff_id == packed.diff_id)
    assert_equal(done.stream_bytes, packed.uncompressed_bytes + 1024)
    assert_equal(mode_of(out.root() + "/bin"), 0o755)
    assert_equal(mode_of(out.root() + "/bin/tool"), 0o755)
    assert_equal(mode_of(out.root() + "/lib/empty.bin"), 0o644)
    out.assert_contained()


def test_a_packed_tar_unpacks_to_the_same_tree() raises:
    var source = _fixture_tree(True)
    var tar = pack_tar(source.root())
    var out = Scratch()
    var done = unpack_layer(Span(tar.bytes), LayerEncoding.Tar, out.root_raw(), tar.diff_id, limits())
    assert_true(snapshot(source.root()) == snapshot(out.root()))
    assert_true(done.diff_id == tar.diff_id)


def _extract(source: Scratch, lim: Limits) raises -> Optional[UnpackError]:
    """The refusal of extracting the packed fixture under `lim`, or none."""
    var packed = pack_layer(source.root())
    var out = Scratch()
    try:
        _ = unpack_layer(Span(packed.blob), LayerEncoding.TarZstd, out.root_raw(), packed.diff_id, lim)
    except e:
        return Optional[UnpackError](e.copy())
    return Optional[UnpackError](None)


def test_the_configs_numbers_are_exactly_the_extractors_limits() raises:
    var source = _fixture_tree(False)
    var packed = pack_layer(source.root())
    var exact = Limits(entries=packed.entries, bytes=packed.uncompressed_bytes, model_bytes=1 << 28)
    assert_true(not Bool(_extract(source, exact)), "the exact numbers are enough")
    var fewer = Limits(entries=packed.entries - 1, bytes=packed.uncompressed_bytes, model_bytes=1 << 28)
    var too_many = _extract(source, fewer)
    assert_true(Bool(too_many) and too_many.value().kind == UnpackError.TOO_MANY_ENTRIES)
    var smaller = Limits(entries=packed.entries, bytes=packed.uncompressed_bytes - 1, model_bytes=1 << 28)
    var too_big = _extract(source, smaller)
    assert_true(Bool(too_big) and too_big.value().kind == UnpackError.STREAM)
    assert_true(too_big.value().stream_error.value().kind == StreamError.CEILING)


def main() raises:
    test_a_packed_layer_unpacks_to_the_same_tree()
    test_a_packed_tar_unpacks_to_the_same_tree()
    test_the_configs_numbers_are_exactly_the_extractors_limits()
    print("test_roundtrip: PASS")
