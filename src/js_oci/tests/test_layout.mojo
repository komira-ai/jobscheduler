# =============================================================================
# test_layout.mojo: an OCI image-layout directory as a source of bundles: it
# serves what a registry serves, byte for byte, and refuses what a registry
# refuses.
#
# The layout half of the ported tests of crates/js-oci/tests/layout.rs, which
# run each check against a registry and against a layout (`each_source!`); the
# registry half is the pull side, step J18:
# `the_same_artifact_reads_identically_from_a_registry_and_a_layout` (the layout
# gives the manifest, config and layers the artifact was made of),
# `a_manifest_that_does_not_hash_to_its_pin_is_refused_by_both`,
# `an_image_index_is_refused_by_both`,
# `a_manifest_of_another_artifact_type_is_refused_by_both`,
# `manifests_over_the_kind_limits_are_refused_by_both`,
# `a_config_for_another_platform_is_refused_by_both`,
# `a_config_with_the_wrong_length_or_digest_is_refused_by_both`,
# `a_layer_that_is_not_its_name_is_refused_by_both_and_never_finished` and
# `a_failing_sink_is_reported_by_the_layout`. The directory faults (links,
# unknown version, missing and wrongly typed files) are in
# test_layout_hostile.mojo.
#
# Differences from the Rust tests: a sink is a struct that conforms to
# `BlobSink`, a layout is read synchronously, a refusal is a raised `OciError`
# (`kind`, and for a layout fault `fault` and `path`), and the layout is made
# by `js_oci.testing.write_layout` under a scratch directory that is removed
# when the test is done.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import (
    BlobSink,
    Digest,
    Kind,
    Layout,
    Manifest,
    OciError,
    OciErrorKind,
    fetch_config,
    media,
)
from js_oci.testing import Artifact, Scratch, blob_path, write_file, write_index, write_layout


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _filled(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _head(bytes: List[UInt8], count: Int) -> List[UInt8]:
    """The first `count` bytes of `bytes`."""
    var out = List[UInt8]()
    for i in range(count):
        out.append(bytes[i])
    return out^


def _layers() -> List[List[UInt8]]:
    """Two layers; the second is longer than one read of a blob, so the loop runs more than once."""
    var out = List[List[UInt8]]()
    out.append(_bytes("first layer"))
    out.append(_filled(7, 200000))
    return out^


struct _Recording(BlobSink, Movable):
    """A sink that records what it is told and can be made to fail."""

    var bytes: List[UInt8]
    var finished: Bool
    var fail_write: Bool
    var fail_finish: Bool

    def __init__(out self, fail_write: Bool = False, fail_finish: Bool = False):
        self.bytes = List[UInt8]()
        self.finished = False
        self.fail_write = fail_write
        self.fail_finish = fail_finish

    def write(mut self, chunk: Span[UInt8, _]) raises:
        if self.fail_write:
            raise Error("disk full")
        self.bytes.extend(chunk)

    def finish(mut self) raises:
        if self.fail_finish:
            raise Error("flush failed")
        self.finished = True


struct _Made(Movable):
    """An artifact written as a layout under a scratch directory."""

    var scratch: Scratch
    var artifact: Artifact

    def __init__(out self, var artifact: Artifact) raises:
        var scratch = Scratch("layout")
        write_layout(scratch.path, artifact)
        self.scratch = scratch^
        self.artifact = artifact^

    def tamper(self, digest: Digest, bytes: List[UInt8]) raises:
        write_file(blob_path(self.scratch.path, digest), bytes)

    def layout(self) raises -> Layout:
        return Layout.open(self.scratch.path)


def _bundle() -> Artifact:
    return Artifact.bundle(_layers())


def _manifest_refusal(layout: Layout, digest: Digest, kind: Kind) -> OciError:
    try:
        _ = layout.fetch_manifest(digest, kind)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _config_refusal(layout: Layout, manifest: Manifest, kind: Kind) -> OciError:
    try:
        _ = fetch_config(layout, manifest, kind)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _layer_refusal(layout: Layout, manifest: Manifest, index: Int, mut sink: _Recording) -> OciError:
    try:
        layout.fetch_blob(manifest.layers()[index], sink)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def test_the_layout_gives_the_manifest_config_and_layers_it_was_made_of() raises:
    var made = _Made(_bundle())
    var layout = made.layout()
    var kind = Kind.bundle()
    var manifest = layout.fetch_manifest(made.artifact.digest, kind)
    assert_true(manifest.digest() == made.artifact.digest)
    assert_true(manifest.bytes() == made.artifact.manifest)
    assert_equal(manifest.artifact_type().value(), media.BUNDLE_ARTIFACT_TYPE)
    assert_true(fetch_config(layout, manifest, kind) == made.artifact.config)
    assert_equal(len(manifest.layers()), 2)
    for i in range(2):
        var sink = _Recording()
        layout.fetch_blob(manifest.layers()[i], sink)
        assert_true(sink.finished)
        assert_true(sink.bytes == made.artifact.layers[i])


def test_a_manifest_that_does_not_hash_to_its_pin_is_refused() raises:
    var made = _Made(_bundle())
    var one = List[List[UInt8]]()
    one.append(_bytes("other"))
    var other = Artifact.bundle(one^)
    made.tamper(made.artifact.digest, other.manifest)
    var refused = _manifest_refusal(made.layout(), made.artifact.digest, Kind.bundle())
    assert_equal(refused.kind, OciErrorKind.MANIFEST_DIGEST, String(refused))


def test_an_image_index_is_refused() raises:
    var made = _Made(_bundle())
    var index = _bytes('{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}')
    var digest = Digest.of(index)
    write_file(blob_path(made.scratch.path, digest), index)
    var listed = List[Digest]()
    listed.append(digest.copy())
    write_index(made.scratch.path, listed)
    var refused = _manifest_refusal(made.layout(), digest, Kind.bundle())
    assert_equal(refused.kind, OciErrorKind.INDEX, String(refused))


def test_a_manifest_of_another_artifact_type_is_refused() raises:
    var made = _Made(Artifact.image(_layers(), "{}"))
    var refused = _manifest_refusal(made.layout(), made.artifact.digest, Kind.bundle())
    assert_equal(refused.kind, OciErrorKind.ARTIFACT_TYPE, String(refused))
    assert_false(Bool(refused.have_artifact_type))


def test_manifests_over_the_kind_limits_are_refused() raises:
    var made = _Made(_bundle())
    var small_manifest = Kind.bundle()
    small_manifest.limits.manifest = 10
    var refused = _manifest_refusal(made.layout(), made.artifact.digest, small_manifest)
    # `index.json` is read up to the same cap as a manifest, and is the first read.
    assert_equal(refused.kind, OciErrorKind.TOO_LARGE, String(refused))
    assert_equal(refused.limit, UInt64(10))
    var few_layers = Kind.bundle()
    few_layers.limits.layers = 1
    var layers = _manifest_refusal(made.layout(), made.artifact.digest, few_layers)
    assert_equal(layers.kind, OciErrorKind.TOO_LARGE, String(layers))
    assert_equal(layers.limit, UInt64(1))
    var big_config = '{"os":"darwin","architecture":"arm64","pad":"' + _repeat("x", 2000) + '"}'
    var big = _Made(Artifact.bundle_with_config(_layers(), big_config))
    var small_config = Kind.bundle()
    small_config.limits.config = 1000
    var config = _manifest_refusal(big.layout(), big.artifact.digest, small_config)
    assert_equal(config.kind, OciErrorKind.TOO_LARGE, String(config))
    assert_equal(config.limit, UInt64(1000))


def test_a_config_for_another_platform_is_refused() raises:
    var made = _Made(Artifact.bundle_with_config(_layers(), '{"os":"linux","architecture":"arm64"}'))
    var layout = made.layout()
    var kind = Kind.bundle()
    var manifest = layout.fetch_manifest(made.artifact.digest, kind)
    var refused = _config_refusal(layout, manifest, kind)
    assert_equal(refused.kind, OciErrorKind.PLATFORM, String(refused))
    assert_equal(String(refused), "the artifact is for linux/arm64, not darwin/arm64")


def test_a_config_with_the_wrong_length_or_digest_is_refused() raises:
    var kind = Kind.bundle()
    var config = Artifact.bundle(_layers()).config.copy()
    var digest = Digest.of(config)
    var same_length = _filled(UInt8(ord("z")), len(config))
    var long = _filled(UInt8(ord("x")), len(config) + 1)
    var short = _head(config, len(config) - 1)
    var variants = List[List[UInt8]]()
    variants.append(same_length^)
    variants.append(long^)
    variants.append(short^)
    var wanted = List[Int]()
    wanted.append(OciErrorKind.BLOB_DIGEST)
    wanted.append(OciErrorKind.BLOB_SIZE)
    wanted.append(OciErrorKind.BLOB_SIZE)
    for i in range(3):
        var made = _Made(_bundle())
        made.tamper(digest, variants[i])
        var layout = made.layout()
        var manifest = layout.fetch_manifest(made.artifact.digest, kind)
        var refused = _config_refusal(layout, manifest, kind)
        assert_equal(refused.kind, wanted[i], "variant " + String(i) + ": " + String(refused))


def test_a_layer_that_is_not_its_name_is_refused_and_never_finished() raises:
    var original = _layers()[0].copy()
    var digest = Digest.of(original)
    var right = len(original)
    var same_length = _filled(UInt8(ord("z")), right)
    var short = _head(original, right - 1)
    var long = original.copy()
    long.append(UInt8(ord("!")))
    var variants = List[List[UInt8]]()
    variants.append(same_length^)
    variants.append(short^)
    variants.append(long^)
    for i in range(3):
        var made = _Made(_bundle())
        made.tamper(digest, variants[i])
        var layout = made.layout()
        var manifest = layout.fetch_manifest(made.artifact.digest, Kind.bundle())
        var sink = _Recording()
        var refused = _layer_refusal(layout, manifest, 0, sink)
        if i == 0:
            assert_equal(refused.kind, OciErrorKind.BLOB_DIGEST, String(refused))
            assert_equal(
                String(refused),
                "the blob " + digest.as_str() + " hashes to " + Digest.of(variants[0]).as_str(),
            )
        elif i == 1:
            assert_equal(refused.kind, OciErrorKind.BLOB_SIZE, String(refused))
            assert_equal(refused.got + 1, refused.declared)
        else:
            assert_equal(refused.kind, OciErrorKind.BLOB_SIZE, String(refused))
            assert_equal(refused.got, refused.declared + 1)
        assert_false(sink.finished, "variant " + String(i))
        # A longer blob is cut off at the declared length: the sink never gets more than the manifest says.
        assert_true(len(sink.bytes) <= right, "variant " + String(i))


def test_a_failing_sink_is_reported_as_the_sinks_failure() raises:
    var made = _Made(_bundle())
    var layout = made.layout()
    var manifest = layout.fetch_manifest(made.artifact.digest, Kind.bundle())
    var write = _Recording(fail_write=True)
    var refused = _layer_refusal(layout, manifest, 0, write)
    assert_equal(refused.kind, OciErrorKind.SINK, String(refused))
    assert_equal(String(refused), "writing the blob: disk full")
    assert_false(write.finished)
    var finish = _Recording(fail_finish=True)
    var flushed = _layer_refusal(layout, manifest, 0, finish)
    assert_equal(flushed.kind, OciErrorKind.SINK, String(flushed))
    assert_equal(String(flushed), "writing the blob: flush failed")
    assert_false(finish.finished)


def main() raises:
    test_the_layout_gives_the_manifest_config_and_layers_it_was_made_of()
    test_a_manifest_that_does_not_hash_to_its_pin_is_refused()
    test_an_image_index_is_refused()
    test_a_manifest_of_another_artifact_type_is_refused()
    test_manifests_over_the_kind_limits_are_refused()
    test_a_config_for_another_platform_is_refused()
    test_a_config_with_the_wrong_length_or_digest_is_refused()
    test_a_layer_that_is_not_its_name_is_refused_and_never_finished()
    test_a_failing_sink_is_reported_as_the_sinks_failure()
    print("test_layout: PASS")
