# =============================================================================
# test_verify_damage.mojo: `verify`: a bundle altered in any way the format or
# the digests can see is refused with the reason.
#
# The port of the damaged-bundle half of crates/js-bundle-cli/tests/verify.rs
# (15 of its 28 tests; the layout half is test_verify.mojo), every assertion
# kept, run in process over `run_with`. A blob is damaged in place; a manifest
# or config is edited and written back as blobs of the digests they now have
# (`rewrite`), so the layout that results is well formed except for the edit.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle_cli.testing import (
    Edit,
    Ran,
    Scratch,
    blob_path,
    fs_exists,
    fs_read,
    fs_remove,
    fs_write_bytes,
    json_string,
    layer_digest,
    manifest_path,
    packed,
    rewrite,
    run,
    verify_args,
)


struct _Verified(Movable):
    var ran: Ran
    var scratch: String

    def __init__(out self, var ran: Ran, var scratch: String):
        self.ran = ran^
        self.scratch = scratch^


def _verify(layout: String, work: Scratch) -> _Verified:
    var scratch = work.join("scratch")
    return _Verified(run(verify_args(layout, scratch)), scratch^)


def _refused(verified: _Verified, reason: String) raises:
    """Exit 1, `reason` on stderr, nothing on stdout, no scratch directory left."""
    assert_equal(verified.ran.status, 1, verified.ran.err)
    assert_true(verified.ran.err.find(reason).or_else(-1) >= 0, reason + ": " + verified.ran.err)
    assert_equal(verified.ran.out, "")
    assert_false(fs_exists(verified.scratch), "a refused verify left its scratch directory")


def _one(edit: Edit) -> List[Edit]:
    var edits = List[Edit]()
    edits.append(edit.copy())
    return edits^


def test_a_layer_larger_than_the_config_ceiling_is_refused() raises:
    """A config that allows 600 uncompressed bytes for a layer that holds more:
    refused as `layer 0 (tree "main")`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(made.layout, List[Edit](), _one(Edit.set("layers/0/uncompressed_bytes", "600")))
    _refused(_verify(made.layout, work), 'layer 0 (tree "main")')
    work.remove()


def test_a_layer_blob_with_a_changed_byte_is_refused() raises:
    """A layer blob with byte 10 flipped: `hashes to`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var path = blob_path(made.layout, layer_digest(made.layout, 0))
    var bytes = fs_read(path)
    bytes[10] ^= 1
    fs_write_bytes(path, bytes)
    _refused(_verify(made.layout, work), "hashes to")
    work.remove()


def test_a_truncated_layer_blob_is_refused() raises:
    """A layer blob one byte short: `the manifest says`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var path = blob_path(made.layout, layer_digest(made.layout, 0))
    var bytes = fs_read(path)
    _ = bytes.pop()
    fs_write_bytes(path, bytes)
    _refused(_verify(made.layout, work), "the manifest says")
    work.remove()


def test_a_missing_layer_blob_is_refused() raises:
    """A layer blob that was removed: `cannot be read`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    fs_remove(blob_path(made.layout, layer_digest(made.layout, 0)))
    _refused(_verify(made.layout, work), "cannot be read")
    work.remove()


def test_a_config_blob_with_a_changed_byte_is_refused() raises:
    """A config blob with byte 3 flipped: `hashes to`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var path = blob_path(made.layout, json_string(manifest_path(made.layout), "/config/digest"))
    var bytes = fs_read(path)
    bytes[3] ^= 1
    fs_write_bytes(path, bytes)
    _refused(_verify(made.layout, work), "hashes to")
    work.remove()


def test_a_manifest_with_a_changed_byte_is_refused() raises:
    """A manifest blob with a space appended: `not the pinned`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var path = blob_path(made.layout, made.digest)
    var bytes = fs_read(path)
    bytes.append(32)
    fs_write_bytes(path, bytes)
    _refused(_verify(made.layout, work), "not the pinned")
    work.remove()


def test_a_layer_of_a_generic_image_media_type_is_refused() raises:
    """A layer of the OCI image gzip type: `media type`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(
        made.layout,
        _one(Edit.set("layers/0/mediaType", '"application/vnd.oci.image.layer.v1.tar+gzip"')),
        List[Edit](),
    )
    _refused(_verify(made.layout, work), "media type")
    work.remove()


def test_a_config_of_a_generic_image_media_type_is_refused() raises:
    """A config of the OCI image config type: `the config has media type`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(
        made.layout,
        _one(Edit.set("config/mediaType", '"application/vnd.oci.image.config.v1+json"')),
        List[Edit](),
    )
    _refused(_verify(made.layout, work), "the config has media type")
    work.remove()


def test_a_manifest_of_another_artifact_type_is_refused() raises:
    """A manifest of another artifact type: `artifact type`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(
        made.layout,
        _one(Edit.set("artifactType", '"application/vnd.example.other.v1"')),
        List[Edit](),
    )
    _refused(_verify(made.layout, work), "artifact type")
    work.remove()


def test_a_config_of_another_platform_is_refused() raises:
    """A config whose os is `linux`: the text names `linux`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(made.layout, List[Edit](), _one(Edit.set("os", '"linux"')))
    _refused(_verify(made.layout, work), "linux")
    work.remove()


def test_a_manifest_and_a_config_that_disagree_on_the_layers_are_refused() raises:
    """A manifest with its layer listed twice and a config describing one:
    `the manifest has 2 layers and the config describes 1`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(made.layout, _one(Edit.push_copy("layers", 0)), List[Edit]())
    _refused(_verify(made.layout, work), "the manifest has 2 layers and the config describes 1")
    work.remove()


def test_a_config_with_a_field_the_format_does_not_have_is_refused() raises:
    """A config with an `extra` member: `unknown field`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(made.layout, List[Edit](), _one(Edit.set("extra", "1")))
    _refused(_verify(made.layout, work), "unknown field")
    work.remove()


def test_a_config_that_breaks_a_format_rule_is_refused() raises:
    """A config named `Upper`: the text names `name`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(made.layout, List[Edit](), _one(Edit.set("name", '"Upper"')))
    _refused(_verify(made.layout, work), "name")
    work.remove()


def test_a_layer_that_is_not_the_tree_the_config_names_is_refused() raises:
    """A config whose diff id for the layer is 64 zeros: `layer 0 (tree "main")`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var zeros = String()
    for _ in range(64):
        zeros += "0"
    rewrite(
        made.layout,
        List[Edit](),
        _one(Edit.set("layers/0/diff_id", '"sha256:' + zeros + '"')),
    )
    _refused(_verify(made.layout, work), 'layer 0 (tree "main")')
    work.remove()


def test_a_layer_with_more_entries_than_the_config_allows_is_refused() raises:
    """A config that allows 1 entry for a layer of 5: `layer 0 (tree "main")`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    rewrite(made.layout, List[Edit](), _one(Edit.set("layers/0/entries", "1")))
    _refused(_verify(made.layout, work), 'layer 0 (tree "main")')
    work.remove()


def main() raises:
    test_a_layer_larger_than_the_config_ceiling_is_refused()
    test_a_layer_blob_with_a_changed_byte_is_refused()
    test_a_truncated_layer_blob_is_refused()
    test_a_missing_layer_blob_is_refused()
    test_a_config_blob_with_a_changed_byte_is_refused()
    test_a_manifest_with_a_changed_byte_is_refused()
    test_a_layer_of_a_generic_image_media_type_is_refused()
    test_a_config_of_a_generic_image_media_type_is_refused()
    test_a_manifest_of_another_artifact_type_is_refused()
    test_a_config_of_another_platform_is_refused()
    test_a_manifest_and_a_config_that_disagree_on_the_layers_are_refused()
    test_a_config_with_a_field_the_format_does_not_have_is_refused()
    test_a_config_that_breaks_a_format_rule_is_refused()
    test_a_layer_that_is_not_the_tree_the_config_names_is_refused()
    test_a_layer_with_more_entries_than_the_config_allows_is_refused()
    print("test_verify_damage: PASS")
