# =============================================================================
# test_shared_layer.mojo: the layer the Rust packer and the Mojo packer share.
#
# Ports (the Mojo side of) crates/js-bundle/tests/shared_layer.rs:
#   the_packer_makes_the_shared_tar_stream,
#   the_packer_makes_the_shared_layer_blob and
#   the_shared_layer_blob_unpacks_to_the_fixture_tree,
# and the diff id and counts of `the_fixture_layer_has_these_digests`
# (crates/js-bundle/tests/pack.rs).
#
# The files are the Rust packer's: `layer.tar` is the tar stream of the fixture
# tree (the format: the Mojo packer must make the same bytes) and
# `layer.tar.zst` is the blob of Rust's encoder. The two encoders write a frame
# differently, so no test here compares a compressed digest across packers;
# what both blobs share is that each unpacks to the fixture tree. The
# config fixtures (`golden/*.json`) are read and written back byte for byte.
# =============================================================================

from crypto import hex_lower, sha256
from std.testing import assert_equal, assert_true

from js_bundle import (
    BundleConfig,
    LayerEncoding,
    decode_layer,
    pack_layer,
    pack_tar,
    unpack_layer,
)
from js_bundle._testing import (
    Scratch,
    b,
    diff_id_of,
    fixture,
    limits,
    minimal_text,
    reordered_text,
    seen_at,
    snapshot,
    two_tree_text,
)

comptime GOLDEN_DIFF_ID = "sha256:e5d28da58a054f8bf03297248d8d68d22b16e829ac35bed5bf5f6ed9910a0125"
comptime GOLDEN_UNCOMPRESSED_BYTES: UInt64 = 12288
comptime GOLDEN_ENTRIES: UInt64 = 15


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _fixture_tree() raises -> Scratch:
    var scratch = Scratch()
    fixture(scratch.root(), False)
    return scratch^


def test_the_mojo_packer_makes_the_shared_tar_stream() raises:
    var scratch = _fixture_tree()
    var packed = pack_tar(scratch.root())
    var shared = _read("golden/layer.tar")
    assert_equal(len(packed.bytes), len(shared))
    assert_true(packed.bytes == shared, "the tar stream differs from the Rust packer's layer.tar")


def test_the_shared_tar_stream_has_the_golden_diff_id_and_counts() raises:
    var shared = _read("golden/layer.tar")
    assert_equal(diff_id_of(Span(shared)).as_str(), GOLDEN_DIFF_ID)
    assert_equal(UInt64(len(shared)), GOLDEN_UNCOMPRESSED_BYTES + 1024)
    var scratch = _fixture_tree()
    var packed = pack_tar(scratch.root())
    assert_equal(packed.diff_id.as_str(), GOLDEN_DIFF_ID)
    assert_equal(packed.body_bytes(), GOLDEN_UNCOMPRESSED_BYTES)
    assert_equal(packed.entries, GOLDEN_ENTRIES)


def test_the_packed_layer_is_one_zstd_frame_of_the_shared_tar_stream() raises:
    var scratch = _fixture_tree()
    var packed = pack_layer(scratch.root())
    assert_equal(packed.diff_id.as_str(), GOLDEN_DIFF_ID)
    assert_equal(packed.uncompressed_bytes, GOLDEN_UNCOMPRESSED_BYTES)
    assert_equal(packed.entries, GOLDEN_ENTRIES)
    assert_equal(Int(packed.blob[0]), 0x28)
    assert_equal(Int(packed.blob[1]), 0xB5)
    assert_equal(Int(packed.blob[2]), 0x2F)
    assert_equal(Int(packed.blob[3]), 0xFD)
    var shared = _read("golden/layer.tar")
    var back = decode_layer(Span(packed.blob), UInt64(len(shared)))
    assert_true(back == shared, "the blob does not decode to the shared tar stream")


def test_the_rust_blob_unpacks_to_the_fixture_tree() raises:
    var expected = _fixture_tree()
    var shared = _read("golden/layer.tar")
    var blob = _read("golden/layer.tar.zst")
    var out = Scratch()
    var done = unpack_layer(
        Span(blob), LayerEncoding.TarZstd, out.root_raw(), diff_id_of(Span(shared)), limits()
    )
    assert_equal(done.stream_bytes, UInt64(len(shared)))
    assert_equal(done.entries, GOLDEN_ENTRIES)
    assert_equal(done.diff_id.as_str(), GOLDEN_DIFF_ID)
    assert_true(snapshot(out.root()) == snapshot(expected.root()), "the Rust blob's tree differs from the fixture tree")
    out.assert_contained()


def test_the_mojo_blob_unpacks_to_the_fixture_tree() raises:
    var expected = _fixture_tree()
    var packed = pack_layer(expected.root())
    var out = Scratch()
    var done = unpack_layer(Span(packed.blob), LayerEncoding.TarZstd, out.root_raw(), packed.diff_id, limits())
    assert_equal(done.diff_id.as_str(), GOLDEN_DIFF_ID)
    assert_equal(done.stream_bytes, GOLDEN_UNCOMPRESSED_BYTES + 1024)
    assert_true(snapshot(out.root()) == snapshot(expected.root()), "the Mojo blob's tree differs from the fixture tree")
    out.assert_contained()


def test_the_two_unpacked_trees_agree_entry_by_entry() raises:
    var expected = _fixture_tree()
    var shared = _read("golden/layer.tar")
    var rust_blob = _read("golden/layer.tar.zst")
    var mojo_blob = pack_layer(expected.root()).blob.copy()
    var from_rust = Scratch()
    var from_mojo = Scratch()
    _ = unpack_layer(Span(rust_blob), LayerEncoding.TarZstd, from_rust.root_raw(), diff_id_of(Span(shared)), limits())
    _ = unpack_layer(Span(mojo_blob), LayerEncoding.TarZstd, from_mojo.root_raw(), diff_id_of(Span(shared)), limits())
    var rust_tree = snapshot(from_rust.root())
    var mojo_tree = snapshot(from_mojo.root())
    var want = snapshot(expected.root())
    assert_equal(len(want), Int(GOLDEN_ENTRIES))
    assert_equal(len(rust_tree), len(want))
    assert_equal(len(mojo_tree), len(want))
    for i in range(len(want)):
        # path, kind, bytes, execute bit and link target of each entry
        assert_true(rust_tree[i] == want[i], "from Rust: " + String(rust_tree[i]) + " is not " + String(want[i]))
        assert_true(mojo_tree[i] == want[i], "from Mojo: " + String(mojo_tree[i]) + " is not " + String(want[i]))
    var tool = seen_at(rust_tree, "bin/tool")
    assert_true(tool.exec)
    assert_equal(String(unsafe_from_utf8=Span(tool.bytes)), "#!/bin/sh\necho tool\n")
    assert_equal(seen_at(mojo_tree, "bin/alias").link, "tool")
    assert_equal(seen_at(mojo_tree, "lib/long-link").link, "../deep/" + String("a") * 40 + "/" + String("b") * 40 + "/" + String("c") * 40 + "/file.txt")
    assert_true(not seen_at(rust_tree, "lib/empty.bin").exec)
    assert_equal(len(seen_at(rust_tree, "lib/empty.bin").bytes), 0)


def test_a_blob_digest_is_computed_from_the_blob_not_pinned() raises:
    # The compressed digest is the registry's name for the blob; it differs between encoders and
    # is not a golden. It is the digest of the bytes the packer made, whatever they are.
    var scratch = _fixture_tree()
    var packed = pack_layer(scratch.root())
    var sum = sha256(Span(packed.blob))
    assert_equal(packed.blob_digest, "sha256:" + hex_lower(Span(sum)))
    var again = pack_layer(scratch.root())
    assert_true(again.blob == packed.blob, "the same tree gave other bytes")


def test_the_config_fixtures_read_and_write_back_byte_equal() raises:
    var canonical = b(two_tree_text())
    assert_true(BundleConfig.parse(Span(canonical)).to_canonical_json() == canonical, "two_tree.canonical.json")
    var reordered = b(reordered_text())
    assert_true(BundleConfig.parse(Span(reordered)).to_canonical_json() == canonical, "two_tree.reordered.json")
    var mini = b(minimal_text())
    assert_true(BundleConfig.parse(Span(mini)).to_canonical_json() == mini, "minimal.canonical.json")


def main() raises:
    test_the_mojo_packer_makes_the_shared_tar_stream()
    test_the_shared_tar_stream_has_the_golden_diff_id_and_counts()
    test_the_packed_layer_is_one_zstd_frame_of_the_shared_tar_stream()
    test_the_rust_blob_unpacks_to_the_fixture_tree()
    test_the_mojo_blob_unpacks_to_the_fixture_tree()
    test_the_two_unpacked_trees_agree_entry_by_entry()
    test_a_blob_digest_is_computed_from_the_blob_not_pinned()
    test_the_config_fixtures_read_and_write_back_byte_equal()
    print("test_shared_layer: PASS")
