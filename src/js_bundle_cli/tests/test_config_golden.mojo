# =============================================================================
# test_config_golden.mojo: the config document of the sample bundle is the
# bytes the Rust program writes, and pins no compressed digest.
#
# The golden is crates/js-bundle-cli/tests/goldens/config.json, staged from
# `//crates/js-bundle-cli:config.json`, which the Rust test
# `the_config_of_the_sample_bundle_is_the_golden_and_pins_no_compressed_digest`
# (tests/config_golden.rs) holds the Rust program to. The config holds each
# layer's diff id (the digest of its tar stream), its entry count and its
# uncompressed size, never the digest of a compressed blob, so the two
# programs, whose zstd encoders differ, write the same bytes: this is the
# "tar stream and diff ids equal" gate seen from the command line. Nothing
# here compares a manifest, a layer or an index digest across the two programs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle_cli.testing import (
    Scratch,
    blob_path,
    fs_read_text,
    json_string,
    layer_digest,
    manifest_path,
    packed,
)

comptime _GOLDEN = "golden/config.json"


def test_the_config_of_the_sample_bundle_is_the_golden() raises:
    """The config blob `pack` writes for the sample tree is, byte for byte, the
    golden the Rust program writes: field order, numbers, diff id and the tool name."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var digest = json_string(manifest_path(made.layout), "/config/digest")
    var text = fs_read_text(blob_path(made.layout, digest))
    var golden = fs_read_text(_GOLDEN)
    assert_true(golden.byte_length() > 0, "the golden is empty")
    assert_equal(text, golden)
    work.remove()


def test_the_config_names_no_compressed_digest() raises:
    """Neither the digest of the layer's blob nor the manifest's digest appears in
    the config: the one `sha256:` value in it is the layer's diff id."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var digest = json_string(manifest_path(made.layout), "/config/digest")
    var text = fs_read_text(blob_path(made.layout, digest))
    assert_false(text.find(layer_digest(made.layout, 0)).or_else(-1) >= 0, text)
    assert_false(text.find(made.digest).or_else(-1) >= 0, text)
    var at = text.find("sha256:").or_else(-1)
    assert_true(at >= 0, text)
    assert_equal(String(text[byte=at : at + 71]), json_string(blob_path(made.layout, digest), "/layers/0/diff_id"))
    assert_equal(text.find("sha256:", at + 1).or_else(-1), -1, "the one digest in the config is the layer's diff id")
    work.remove()


def test_the_tool_the_config_records_is_the_program_and_its_version() raises:
    """`built.tool` is `js-bundle 0.1.0`, the name and the version `--version` prints."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var digest = json_string(manifest_path(made.layout), "/config/digest")
    var config = blob_path(made.layout, digest)
    assert_equal(json_string(config, "/built/tool"), "js-bundle 0.1.0")
    work.remove()


def main() raises:
    test_the_config_of_the_sample_bundle_is_the_golden()
    test_the_config_names_no_compressed_digest()
    test_the_tool_the_config_records_is_the_program_and_its_version()
    print("test_config_golden: PASS")
