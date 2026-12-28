# =============================================================================
# test_no_pinned_digest.mojo: no fixture shared with Rust pins a compressed
# digest.
#
# A layer's compressed digest is the registry's name for one encoder's frame;
# the Rust packer (ruzstd) and the Mojo packer (libzstd) write different frames
# of the same tar stream, so a fixture that holds one would pin one packer.
# Every `sha256:` value of every config fixture is a diff id: the value of a
# `layers[].diff_id` member, the digest of the uncompressed tar. None is the
# digest of a layer blob: not of the blob the Rust packer made
# (`golden/layer.tar.zst`), not of the one the Mojo packer makes of the same
# tree, and not the digest the Rust packer's unit test used to pin.
#
# Acceptance test 3 of step J33. The fixtures are the three config documents of
# crates/js-bundle/tests/fixtures; a fixture another package adds to the shared
# set is added to this list and to the BUCK `test_data` of this test.
# =============================================================================

from crypto import hex_lower, sha256
from json import JsonValue, parse_json_value
from std.testing import assert_equal, assert_false, assert_true

from js_bundle import pack_layer
from js_bundle._testing import Scratch, fixture

# The compressed digest the Rust packer's unit test pinned before the encoders were allowed to differ.
comptime OLD_PINNED_BLOB_DIGEST = "sha256:73eeb1f2811597f8da1e8347554ce5efa6ac6af751102e270f431db2b20f6574"


def _fixtures() -> List[String]:
    return [
        "golden/two_tree.canonical.json",
        "golden/two_tree.reordered.json",
        "golden/minimal.canonical.json",
    ]


def _read_text(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _digests_in(text: String) -> List[String]:
    """Every `sha256:` and 64 hex digits in `text`, in order."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var mark = "sha256:".as_bytes()
    var i = 0
    while i + 7 + 64 <= len(bytes):
        var here = True
        for k in range(7):
            if bytes[i + k] != mark[k]:
                here = False
                break
        if here:
            out.append(String(text[byte = i : i + 7 + 64]))
            i += 7 + 64
        else:
            i += 1
    return out^


def _diff_ids(doc: JsonValue) raises -> List[String]:
    """The `diff_id` of each layer of a config document."""
    var out = List[String]()
    if not doc.has("layers"):
        return out^
    var layers = doc.get("layers")
    for i in range(layers.array_len()):
        out.append(layers.element_at(i).get("diff_id").as_string())
    return out^


def _contains(list: List[String], item: String) -> Bool:
    for x in list:
        if x == item:
            return True
    return False


def _blob_digests() raises -> List[String]:
    """The digests of the layer blobs of the shared fixture tree: Rust's and Mojo's."""
    var out = List[String]()
    var rust = List[UInt8]()
    with open("golden/layer.tar.zst", "r") as f:
        rust = f.read_bytes()
    var sum = sha256(Span(rust))
    out.append("sha256:" + hex_lower(Span(sum)))
    var scratch = Scratch()
    fixture(scratch.root(), False)
    out.append(pack_layer(scratch.root()).blob_digest)
    out.append(String(OLD_PINNED_BLOB_DIGEST))
    return out^


def test_every_digest_of_a_config_fixture_is_a_diff_id() raises:
    var total = 0
    for path in _fixtures():
        var text = _read_text(path)
        var doc = parse_json_value(text)
        var diff_ids = _diff_ids(doc)
        var found = _digests_in(text)
        # a digest anywhere else in the document (a key, a string) would be counted here and not there
        assert_equal(len(found), len(diff_ids), path)
        for digest in found:
            assert_true(_contains(diff_ids, digest), path + ": " + digest + " is not a layer's diff_id")
        total += len(found)
    assert_true(total >= 5, "the fixtures hold the diff ids this test is about")


def test_no_fixture_digest_is_the_digest_of_a_layer_blob() raises:
    var blobs = _blob_digests()
    for path in _fixtures():
        for digest in _digests_in(_read_text(path)):
            assert_false(_contains(blobs, digest), path + ": " + digest + " names a layer blob")


def test_the_diff_id_of_the_shared_layer_is_not_its_blob_digest() raises:
    # The two digests of one layer are different values: the diff id names the tree, the blob digest the
    # frame; a fixture that had to hold one of them holds the diff id.
    var scratch = Scratch()
    fixture(scratch.root(), False)
    var packed = pack_layer(scratch.root())
    assert_true(packed.diff_id.as_str() != packed.blob_digest)


def main() raises:
    test_every_digest_of_a_config_fixture_is_a_diff_id()
    test_no_fixture_digest_is_the_digest_of_a_layer_blob()
    test_the_diff_id_of_the_shared_layer_is_not_its_blob_digest()
    print("test_no_pinned_digest: PASS")
