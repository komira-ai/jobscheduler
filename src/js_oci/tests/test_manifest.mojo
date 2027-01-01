# =============================================================================
# test_manifest.mojo: reading a bundle manifest and its config: checked against
# the digest the artifact is pinned by and against what `Kind.bundle()` takes.
#
# The ported tests of crates/js-oci/src/manifest.rs
# (`a_bundle_manifest_gives_its_config_and_layers_in_order`,
# `bytes_that_do_not_hash_to_the_pin_are_refused`,
# `an_index_is_refused_in_both_spellings`, `the_artifact_type_must_be_the_kinds`,
# `a_manifest_outside_the_kinds_lists_is_refused`,
# `declared_sizes_and_counts_beyond_the_limits_are_refused`,
# `the_platform_is_checked_per_kind`).
#
# NOT ported (the program that uses the slice takes bundles only; step J18
# brings them with the pull side): `an_image_kind_takes_docker_and_oci_images`,
# `platforms_are_named_as_images_name_them`, and the image halves of
# `an_index_is_refused_in_both_spellings` and `the_platform_is_checked_per_kind`
# (`Kind::image` and `Platform::linux` are not in the slice).
#
# Differences from the Rust tests: `parse_manifest(bytes, pinned, kind)` is the
# crate-private `manifest::parse`; the refusals are raised `OciError`s with the
# kind of the Rust variant and the text of its `Display`; the manifest's
# annotations, which the CLI prints, get a test of their own (new), and so do
# the media types of the bundle format.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import (
    Digest,
    Kind,
    Manifest,
    OciError,
    OciErrorKind,
    check_platform,
    media,
    parse_manifest,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _hex(n: Int) -> String:
    var digits = String("0123456789abcdef")
    var pair = String(digits[byte = n // 16 : n // 16 + 1]) + String(digits[byte = n % 16 : n % 16 + 1])
    var out = String("sha256:")
    for _ in range(32):
        out += pair
    return out^


def _bundle(artifact_type: String, extra: String) -> List[UInt8]:
    return _bytes(
        '{"schemaVersion":2,"mediaType":"' + media.OCI_MANIFEST + '","artifactType":"' + artifact_type + '",'
        + '"config":{"mediaType":"' + media.BUNDLE_CONFIG + '","digest":"' + _hex(1) + '","size":10},'
        + '"layers":[{"mediaType":"' + media.BUNDLE_LAYER_TAR_ZSTD + '","digest":"' + _hex(2) + '","size":20},'
        + '{"mediaType":"' + media.BUNDLE_LAYER_TAR_ZSTD + '","digest":"' + _hex(3) + '","size":30}]' + extra + "}"
    )


def _parsed(bytes: List[UInt8], kind: Kind) raises -> Manifest:
    return parse_manifest(bytes, Digest.of(bytes), kind)


def _refusal(bytes: List[UInt8], kind: Kind) -> OciError:
    """What parsing `bytes` (pinned by their own digest) raises; `NONE` if it parses."""
    try:
        _ = parse_manifest(bytes, Digest.of(bytes), kind)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def test_a_bundle_manifest_gives_its_config_and_layers_in_order() raises:
    var bytes = _bundle(media.BUNDLE_ARTIFACT_TYPE, "")
    var m = _parsed(bytes, Kind.bundle())
    assert_true(m.digest() == Digest.of(bytes))
    assert_true(m.bytes() == bytes)
    assert_equal(m.artifact_type().value(), media.BUNDLE_ARTIFACT_TYPE)
    assert_equal(m.media_type(), media.OCI_MANIFEST)
    assert_equal(m.config().digest().as_str(), _hex(1))
    assert_equal(m.config().size(), UInt64(10))
    assert_equal(m.config().media_type(), media.BUNDLE_CONFIG)
    assert_equal(len(m.layers()), 2)
    assert_equal(m.layers()[0].digest().as_str(), _hex(2))
    assert_equal(m.layers()[0].size(), UInt64(20))
    assert_equal(m.layers()[0].media_type(), media.BUNDLE_LAYER_TAR_ZSTD)
    assert_equal(m.layers()[1].digest().as_str(), _hex(3))
    assert_equal(m.layers()[1].size(), UInt64(30))
    assert_equal(len(m.annotation_keys()), 0)


def test_a_manifest_that_states_no_media_type_is_stored_as_an_oci_manifest() raises:
    var text = (
        '{"schemaVersion":2,"artifactType":"' + media.BUNDLE_ARTIFACT_TYPE + '",'
        + '"config":{"mediaType":"' + media.BUNDLE_CONFIG + '","digest":"' + _hex(1) + '","size":1},"layers":[]}'
    )
    var m = _parsed(_bytes(text), Kind.bundle())
    assert_equal(m.media_type(), media.OCI_MANIFEST)
    assert_equal(len(m.layers()), 0)


def test_annotations_are_read_by_key() raises:
    var extra = ',"annotations":{"org.example.b":"two","org.example.a":"one"}'
    var m = _parsed(_bundle(media.BUNDLE_ARTIFACT_TYPE, extra), Kind.bundle())
    var keys = m.annotation_keys()
    assert_equal(len(keys), 2)
    assert_equal(keys[0], "org.example.a")
    assert_equal(keys[1], "org.example.b")
    assert_equal(m.annotation("org.example.a").value(), "one")
    assert_equal(m.annotation("org.example.b").value(), "two")
    assert_false(Bool(m.annotation("org.example.c")))
    # A value that is not a string is a manifest that is not a manifest.
    var bad = _refusal(_bundle(media.BUNDLE_ARTIFACT_TYPE, ',"annotations":{"k":1}'), Kind.bundle())
    assert_equal(bad.kind, OciErrorKind.MALFORMED)
    assert_true(String(bad).find(" is not a manifest: ").or_else(-1) >= 0, String(bad))


def test_bytes_that_do_not_hash_to_the_pin_are_refused() raises:
    var bytes = _bundle(media.BUNDLE_ARTIFACT_TYPE, "")
    var other = Digest.of(_bytes("other"))
    var kind = OciErrorKind.NONE
    var text = String("")
    try:
        _ = parse_manifest(bytes, other, Kind.bundle())
    except e:
        kind = e.kind
        text = String(e)
    assert_equal(kind, OciErrorKind.MANIFEST_DIGEST)
    assert_equal(
        text,
        "the manifest hashes to " + Digest.of(bytes).as_str() + ", not the pinned " + other.as_str(),
    )


def test_an_index_is_refused_in_both_spellings() raises:
    var by_media = '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}'
    var by_list = '{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.list.v2+json"}'
    var by_field = '{"schemaVersion":9,"manifests":[]}'
    var all = List[String]()
    all.append(by_media)
    all.append(by_list)
    all.append(by_field)
    for text in all:
        var refused = _refusal(_bytes(text), Kind.bundle())
        assert_equal(refused.kind, OciErrorKind.INDEX, text)
        assert_equal(
            String(refused),
            Digest.of(_bytes(text)).as_str() + " names an image index; pin the manifest of one platform",
        )


def test_the_artifact_type_must_be_the_kinds() raises:
    var wrong = _refusal(_bundle("application/vnd.example.other", ""), Kind.bundle())
    assert_equal(wrong.kind, OciErrorKind.ARTIFACT_TYPE)
    assert_equal(
        String(wrong),
        'the manifest has artifact type Some("application/vnd.example.other"), not application/vnd.komira.js.bundle.v1',
    )
    assert_equal(wrong.have_artifact_type.value(), "application/vnd.example.other")
    var none = (
        '{"schemaVersion":2,"config":{"mediaType":"application/vnd.komira.js.bundle.config.v1+json",'
        + '"digest":"sha256:0101010101010101010101010101010101010101010101010101010101010101","size":1},"layers":[]}'
    )
    var missing = _refusal(_bytes(none), Kind.bundle())
    assert_equal(missing.kind, OciErrorKind.ARTIFACT_TYPE)
    assert_false(Bool(missing.have_artifact_type))
    assert_equal(
        String(missing),
        "the manifest has artifact type None, not application/vnd.komira.js.bundle.v1",
    )


def _doc(head: String, config: String, layers: String) -> List[UInt8]:
    return _bytes("{" + head + '"artifactType":"' + media.BUNDLE_ARTIFACT_TYPE + '"' + config + layers + "}")


def _layer(media_type: String, extra: String, digest: String) -> String:
    return ',"layers":[{"mediaType":"' + media_type + '","digest":"' + digest + '","size":1' + extra + "}]"


def _config_of(media_type: String, digest: String) -> String:
    return ',"config":{"mediaType":"' + media_type + '","digest":"' + digest + '","size":1}'


def _check(name: String, bytes: List[UInt8], kind: Int, text: String) raises:
    var refused = _refusal(bytes, Kind.bundle())
    assert_equal(refused.kind, kind, name + ": " + String(refused))
    assert_true(String(refused).find(text).or_else(-1) >= 0, name + ": " + String(refused))


def test_a_manifest_outside_the_kinds_lists_is_refused() raises:
    var v2 = '"schemaVersion":2,'
    var good_config = _config_of(media.BUNDLE_CONFIG, _hex(1))
    var ok_layer = _layer(media.BUNDLE_LAYER_TAR_ZSTD, "", _hex(2))
    _check("not json", _bytes("nope"), OciErrorKind.MALFORMED, "not a manifest")
    _check("schema", _doc('"schemaVersion":1,', good_config, ok_layer), OciErrorKind.UNSUPPORTED, "schema version")
    _check("no schema", _doc("", good_config, ok_layer), OciErrorKind.UNSUPPORTED, "schema version")
    _check(
        "media type",
        _doc('"schemaVersion":2,"mediaType":"text/plain",', good_config, ok_layer),
        OciErrorKind.UNSUPPORTED,
        'media type "text/plain"',
    )
    _check("no config", _doc(v2, "", ok_layer), OciErrorKind.MALFORMED, "no config")
    _check(
        "config type",
        _doc(v2, _config_of("text/plain", _hex(1)), ok_layer),
        OciErrorKind.UNSUPPORTED,
        "config has media type",
    )
    _check("no layers", _doc(v2, good_config, ""), OciErrorKind.MALFORMED, "no layers")
    _check(
        "layer type",
        _doc(v2, good_config, _layer("application/vnd.oci.image.layer.v1.tar+gzip", "", _hex(2))),
        OciErrorKind.UNSUPPORTED,
        "not taken here",
    )
    _check(
        "foreign media",
        _doc(v2, good_config, _layer("application/vnd.oci.image.layer.nondistributable.v1.tar+foreign", "", _hex(2))),
        OciErrorKind.UNSUPPORTED,
        "not taken here",
    )
    _check(
        "urls",
        _doc(v2, good_config, _layer(media.BUNDLE_LAYER_TAR_ZSTD, ',"urls":["https://elsewhere/x"]', _hex(2))),
        OciErrorKind.UNSUPPORTED,
        "elsewhere than the registry",
    )
    _check(
        "layer digest",
        _doc(v2, good_config, _layer(media.BUNDLE_LAYER_TAR_ZSTD, "", "sha256:XYZ")),
        OciErrorKind.DIGEST,
        "not sha256",
    )
    _check(
        "config digest",
        _doc(v2, _config_of(media.BUNDLE_CONFIG, "md5:1"), ok_layer),
        OciErrorKind.DIGEST,
        "not sha256",
    )


def test_the_text_of_each_refusal_of_a_manifest_is_the_rust_text() raises:
    var v2 = '"schemaVersion":2,'
    var good_config = _config_of(media.BUNDLE_CONFIG, _hex(1))
    var ok_layer = _layer(media.BUNDLE_LAYER_TAR_ZSTD, "", _hex(2))
    var pin = Digest.of(_doc("", good_config, ok_layer)).as_str()
    assert_equal(
        String(_refusal(_doc("", good_config, ok_layer), Kind.bundle())),
        "the manifest " + pin + " has schema version None; only version 2 is supported",
    )
    var one = _doc('"schemaVersion":1,', good_config, ok_layer)
    assert_equal(
        String(_refusal(one, Kind.bundle())),
        "the manifest " + Digest.of(one).as_str() + " has schema version Some(1); only version 2 is supported",
    )
    var no_config = _doc(v2, "", ok_layer)
    assert_equal(
        String(_refusal(no_config, Kind.bundle())),
        "the manifest " + Digest.of(no_config).as_str() + " has no config",
    )
    var typed = _doc(v2, _config_of("text/plain", _hex(1)), ok_layer)
    assert_equal(String(_refusal(typed, Kind.bundle())), 'the config has media type "text/plain"')
    var foreign = _doc(v2, good_config, _layer("text/plain", "", _hex(2)))
    assert_equal(
        String(_refusal(foreign, Kind.bundle())),
        "the layer " + '"' + _hex(2) + '"' + ' has media type "text/plain" (or is served from elsewhere than the registry), which is not taken here',
    )


def test_declared_sizes_and_counts_beyond_the_limits_are_refused() raises:
    var bytes = _bundle(media.BUNDLE_ARTIFACT_TYPE, "")
    var few = Kind.bundle()
    few.limits.layers = 1
    var layers = _refusal(bytes, few)
    assert_equal(layers.kind, OciErrorKind.TOO_LARGE)
    assert_equal(layers.limit, UInt64(1))
    assert_equal(String(layers), "the manifest's 2 layers is larger than 1 bytes")
    var small_config = Kind.bundle()
    small_config.limits.config = 9
    var config = _refusal(bytes, small_config)
    assert_equal(config.kind, OciErrorKind.TOO_LARGE)
    assert_equal(config.limit, UInt64(9))
    assert_equal(String(config), "the config is larger than 9 bytes")
    var short = Kind.bundle()
    short.limits.total_bytes = 59
    var total = _refusal(bytes, short)
    assert_equal(total.kind, OciErrorKind.TOO_LARGE)
    assert_equal(total.limit, UInt64(59))
    assert_equal(String(total), "the artifact's blobs is larger than 59 bytes")
    short.limits.total_bytes = 60
    _ = _parsed(bytes, short)
    var huge = _bytes(
        '{"schemaVersion":2,"artifactType":"' + media.BUNDLE_ARTIFACT_TYPE + '","config":{"mediaType":"'
        + media.BUNDLE_CONFIG + '","digest":"' + _hex(1) + '","size":1},"layers":[{"mediaType":"'
        + media.BUNDLE_LAYER_TAR_ZSTD + '","digest":"' + _hex(2) + '","size":18446744073709551615},{"mediaType":"'
        + media.BUNDLE_LAYER_TAR_ZSTD + '","digest":"' + _hex(3) + '","size":5}]}'
    )
    assert_equal(_refusal(huge, Kind.bundle()).kind, OciErrorKind.TOO_LARGE, "the sum saturates, it does not wrap")


def test_the_bundle_kind_is_the_formats() raises:
    var kind = Kind.bundle()
    assert_equal(kind.limits.manifest, UInt64(4 << 20))
    assert_equal(kind.limits.config, UInt64(1 << 20))
    assert_equal(kind.limits.layers, 32)
    assert_equal(kind.limits.total_bytes, UInt64(16) << 30)
    assert_equal(kind.accept().count(", "), 2)
    assert_true(kind.accept().startswith(media.OCI_MANIFEST))
    assert_true(kind.accept().find(media.OCI_INDEX).or_else(-1) >= 0)
    assert_true(kind.accept().endswith(media.DOCKER_LIST))
    assert_equal(media.BUNDLE_ARTIFACT_TYPE, "application/vnd.komira.js.bundle.v1")
    assert_equal(media.BUNDLE_CONFIG, "application/vnd.komira.js.bundle.config.v1+json")
    assert_equal(media.BUNDLE_LAYER_TAR_ZSTD, "application/vnd.komira.js.bundle.layer.v1.tar+zstd")
    assert_equal(media.BUNDLE_LAYER_TAR, "application/vnd.komira.js.bundle.layer.v1.tar")
    assert_equal(media.OCI_MANIFEST, "application/vnd.oci.image.manifest.v1+json")


def _platform_refusal(config: String) -> OciError:
    try:
        check_platform(Kind.bundle(), _bytes(config))
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def test_the_platform_is_checked_per_kind() raises:
    check_platform(Kind.bundle(), _bytes('{"os":"darwin","architecture":"arm64"}'))
    var wrong = List[String]()
    wrong.append('{"os":"linux","architecture":"arm64"}')
    wrong.append('{"os":"darwin","architecture":"amd64"}')
    wrong.append('{"os":"windows","architecture":"arm64"}')
    wrong.append("{}")
    wrong.append('{"os":"darwin"}')
    wrong.append('{"architecture":"arm64"}')
    for json in wrong:
        assert_equal(_platform_refusal(json).kind, OciErrorKind.PLATFORM, json)
    assert_equal(String(_platform_refusal('{"os":"linux"}')), "the artifact is for linux/unstated, not darwin/arm64")
    assert_equal(String(_platform_refusal("{}")), "the artifact is for unstated/unstated, not darwin/arm64")
    assert_equal(_platform_refusal("[1").kind, OciErrorKind.MALFORMED)
    assert_true(String(_platform_refusal("[1")).startswith("the config is not JSON: "))


def main() raises:
    test_a_bundle_manifest_gives_its_config_and_layers_in_order()
    test_a_manifest_that_states_no_media_type_is_stored_as_an_oci_manifest()
    test_annotations_are_read_by_key()
    test_bytes_that_do_not_hash_to_the_pin_are_refused()
    test_an_index_is_refused_in_both_spellings()
    test_the_artifact_type_must_be_the_kinds()
    test_a_manifest_outside_the_kinds_lists_is_refused()
    test_the_text_of_each_refusal_of_a_manifest_is_the_rust_text()
    test_declared_sizes_and_counts_beyond_the_limits_are_refused()
    test_the_bundle_kind_is_the_formats()
    test_the_platform_is_checked_per_kind()
    print("test_manifest: PASS")
