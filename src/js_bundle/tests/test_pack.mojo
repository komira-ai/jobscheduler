# =============================================================================
# test_pack.mojo: the packer: the same bytes from the same tree, whatever the
# order and modes around it.
#
# Ports crates/js-bundle/tests/pack.rs:
#   packing_twice_gives_identical_bytes,
#   creation_order_times_and_modes_do_not_change_the_layer,
#   content_execute_bit_targets_and_names_change_the_layer,
#   the_fixture_layer_has_these_digests,
#   headers_carry_fixed_metadata_in_path_order,
#   names_and_targets_around_the_header_width_round_trip and
#   an_empty_tree_packs_to_two_end_blocks.
# The refusals are in test_pack_refusals.mojo.
#
# What differs from Rust:
#   - `the_fixture_layer_has_these_digests` holds the diff id, the byte count
#     and the entry count, and no longer the digest of the compressed blob:
#     that digest names one encoder's frame (ruzstd in Rust, libzstd here) and is
#     not a golden. The blob is held to what it must be instead: one zstd frame
#     that decodes to the tar stream (test_shared_layer.mojo).
#   - Modification times cannot be set (libc has no `utimensat` at the pinned
#     komira), so `creation_order_times_and_modes_do_not_change_the_layer`
#     disturbs the creation order and the permission bits; the packer reads no
#     time (it reads names, kinds, execute bits, bytes and targets), and that
#     the headers carry mtime 0 is asserted by reading them back.
#   - The headers are read back by walking the 512-byte blocks here, since the
#     fields to check (owner, names, time, checksum) are not all in komira's
#     `TarReader`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import LayerEncoding, pack_layer, pack_tar, unpack_layer
from js_bundle._testing import (
    Scratch,
    SEEN_FILE,
    fixture,
    limits,
    link,
    mode_of,
    remove_file,
    rep,
    set_mode,
    snapshot,
    write_text,
)

comptime GOLDEN_DIFF_ID = "sha256:e5d28da58a054f8bf03297248d8d68d22b16e829ac35bed5bf5f6ed9910a0125"
comptime GOLDEN_UNCOMPRESSED_BYTES: UInt64 = 12288
comptime GOLDEN_ENTRIES: UInt64 = 15


def _fixture_tree(reverse: Bool) raises -> Scratch:
    var scratch = Scratch()
    fixture(scratch.root(), reverse)
    return scratch^


def _disturb(root: String) raises:
    """Changes what a layer must not depend on: the permission bits other
    than the execute bit."""
    var seen = snapshot(root)
    for i in range(len(seen)):
        if seen[i].kind == SEEN_FILE:
            var mode = 0o711 if seen[i].exec else 0o666
            set_mode(root + "/" + seen[i].path, mode)


def test_packing_twice_gives_identical_bytes() raises:
    var scratch = _fixture_tree(False)
    assert_true(pack_layer(scratch.root()) == pack_layer(scratch.root()))
    assert_true(pack_tar(scratch.root()) == pack_tar(scratch.root()))


def test_creation_order_and_modes_do_not_change_the_layer() raises:
    var one = _fixture_tree(False)
    var other = _fixture_tree(True)
    _disturb(other.root())
    assert_true(pack_layer(one.root()) == pack_layer(other.root()))


def test_content_execute_bit_targets_and_names_change_the_layer() raises:
    var base = pack_layer(_fixture_tree(False).root()).diff_id
    var content = _fixture_tree(False)
    write_text(content.root(), "lib/data.txt", "hello!\n", 0o644)
    assert_true(pack_layer(content.root()).diff_id != base, "content")
    var exec = _fixture_tree(False)
    write_text(exec.root(), "lib/data.txt", "hello\n", 0o755)
    assert_true(pack_layer(exec.root()).diff_id != base, "execute bit")
    var target = _fixture_tree(False)
    remove_file(target.root() + "/bin/alias")
    link(target.root(), "bin/alias", "./tool")
    assert_true(pack_layer(target.root()).diff_id != base, "target")
    var name = _fixture_tree(False)
    remove_file(name.root() + "/lib/data.txt")
    write_text(name.root(), "lib/data2.txt", "hello\n", 0o644)
    assert_true(pack_layer(name.root()).diff_id != base, "name")


def test_the_fixture_layer_has_these_digests() raises:
    var packed = pack_layer(_fixture_tree(False).root())
    assert_equal(packed.diff_id.as_str(), GOLDEN_DIFF_ID)
    assert_equal(packed.uncompressed_bytes, GOLDEN_UNCOMPRESSED_BYTES)
    assert_equal(packed.entries, GOLDEN_ENTRIES)
    var tar = pack_tar(_fixture_tree(False).root())
    assert_equal(tar.diff_id.as_str(), GOLDEN_DIFF_ID)
    assert_equal(tar.entries, GOLDEN_ENTRIES)
    assert_equal(tar.body_bytes(), GOLDEN_UNCOMPRESSED_BYTES)


def _octal(bytes: List[UInt8], start: Int, end: Int) -> Int:
    """The octal number in `bytes[start:end]`, up to its first NUL or space."""
    var value = 0
    for i in range(start, end):
        var c = bytes[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("7")):
            break
        value = value * 8 + Int(c - UInt8(ord("0")))
    return value


def _text(bytes: List[UInt8], start: Int, end: Int) -> String:
    """The text in `bytes[start:end]` up to its first NUL."""
    var out = List[UInt8]()
    for i in range(start, end):
        if bytes[i] == 0:
            break
        out.append(bytes[i])
    return String(unsafe_from_utf8=Span(out))


def _all_zero(bytes: List[UInt8], start: Int, end: Int) -> Bool:
    for i in range(start, end):
        if bytes[i] != 0:
            return False
    return True


def test_headers_carry_fixed_metadata_in_path_order() raises:
    var packed = pack_tar(_fixture_tree(False).root())
    var bytes = packed.bytes.copy()
    assert_equal(packed.body_bytes(), UInt64(len(bytes) - 1024))
    assert_true(_all_zero(bytes, len(bytes) - 1024, len(bytes)))
    var paths = List[String]()
    var long_name = Optional[String](None)
    var at = 0
    while at < len(bytes) - 1024:
        var kind = bytes[at + 156]
        # owner 0:0, no names, time 0 in every header, the long-name records' included
        assert_equal(_octal(bytes, at + 108, at + 116), 0)
        assert_equal(_octal(bytes, at + 116, at + 124), 0)
        assert_equal(_octal(bytes, at + 136, at + 148), 0)
        assert_true(_all_zero(bytes, at + 265, at + 329), "the user and group names are empty")
        # the checksum is the sum of the header with the field read as spaces
        var sum = 0
        for i in range(512):
            if i >= 148 and i < 156:
                sum += 0x20
            else:
                sum += Int(bytes[at + i])
        assert_equal(_octal(bytes, at + 148, at + 156), sum)
        var size = _octal(bytes, at + 124, at + 136)
        var mode = _octal(bytes, at + 100, at + 108)
        var advance = 512 + ((size + 511) // 512) * 512
        if kind == UInt8(ord("L")):
            assert_equal(mode, 0o644)
            assert_equal(_text(bytes, at, at + 100), "././@LongLink")
            long_name = Optional[String](_text(bytes, at + 512, at + 512 + size))
        elif kind == UInt8(ord("K")):
            assert_equal(mode, 0o644)
        else:
            if kind == UInt8(ord("5")):
                assert_equal(mode, 0o755)
            elif kind == UInt8(ord("2")):
                assert_equal(mode, 0o777)
            else:
                assert_true(mode == 0o644 or mode == 0o755, String(mode))
            paths.append(long_name.value() if long_name else _text(bytes, at, at + 100))
            long_name = Optional[String](None)
        at += advance
    assert_equal(len(paths), Int(GOLDEN_ENTRIES))
    # path order, parents first
    for i in range(1, len(paths)):
        assert_true(paths[i - 1] < paths[i], paths[i - 1] + " before " + paths[i])
    var longest = 0
    for path in paths:
        longest = max(longest, path.byte_length())
    assert_true(longest > 100, "a long path is written with a long-name record")


def test_names_and_targets_around_the_header_width_round_trip() raises:
    for length in List[Int](99, 100, 101, 255):
        var scratch = Scratch()
        var name = rep("n", length)
        write_text(scratch.root(), name, "x", 0o644)
        link(scratch.root(), "l", name)
        var packed = pack_layer(scratch.root())
        var out = Scratch()
        var done = unpack_layer(Span(packed.blob), LayerEncoding.TarZstd, out.root_raw(), packed.diff_id, limits())
        assert_equal(done.entries, UInt64(2))
        assert_true(snapshot(scratch.root()) == snapshot(out.root()), String(length))


def test_an_empty_tree_packs_to_two_end_blocks() raises:
    var scratch = Scratch()
    var packed = pack_tar(scratch.root())
    assert_equal(packed.entries, UInt64(0))
    assert_equal(len(packed.bytes), 1024)
    assert_true(_all_zero(packed.bytes, 0, 1024))
    assert_equal(packed.body_bytes(), UInt64(0))


def test_a_packed_layer_and_its_tar_agree() raises:
    var scratch = _fixture_tree(False)
    var tar = pack_tar(scratch.root())
    var layer = pack_layer(scratch.root())
    assert_true(tar.diff_id == layer.diff_id)
    assert_equal(tar.entries, layer.entries)
    assert_equal(tar.body_bytes(), layer.uncompressed_bytes)
    assert_false(layer.blob == tar.bytes)


def test_directory_modes_do_not_change_the_layer() raises:
    var one = _fixture_tree(False)
    var other = _fixture_tree(False)
    set_mode(other.root() + "/lib", 0o700)
    set_mode(other.root() + "/share/empty", 0o777)
    assert_equal(mode_of(other.root() + "/lib"), 0o700)
    assert_true(pack_layer(one.root()) == pack_layer(other.root()))


def main() raises:
    test_packing_twice_gives_identical_bytes()
    test_creation_order_and_modes_do_not_change_the_layer()
    test_content_execute_bit_targets_and_names_change_the_layer()
    test_the_fixture_layer_has_these_digests()
    test_headers_carry_fixed_metadata_in_path_order()
    test_names_and_targets_around_the_header_width_round_trip()
    test_an_empty_tree_packs_to_two_end_blocks()
    test_a_packed_layer_and_its_tar_agree()
    test_directory_modes_do_not_change_the_layer()
    print("test_pack: PASS")
