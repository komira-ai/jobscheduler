# =============================================================================
# test_media.mojo: the media types of a bundle and the layer encoding they
# name.
#
# The ported test of `damaged_media_types_are_never_a_layer`
# (crates/js-bundle/tests/mutations.rs), with the damage drawn from a fixed
# linear sequence instead of Rust's generator, plus the media constants pinned
# to their wire text (the golden test of the Rust crate pins them through the
# manifest) and the two encodings both ways.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import ARTIFACT_TYPE, CONFIG, LAYER_TAR, LAYER_TAR_ZSTD, LayerEncoding, MANIFEST


def test_the_media_types_are_the_wire_text() raises:
    assert_equal(ARTIFACT_TYPE, "application/vnd.komira.js.bundle.v1")
    assert_equal(CONFIG, "application/vnd.komira.js.bundle.config.v1+json")
    assert_equal(LAYER_TAR_ZSTD, "application/vnd.komira.js.bundle.layer.v1.tar+zstd")
    assert_equal(LAYER_TAR, "application/vnd.komira.js.bundle.layer.v1.tar")
    assert_equal(MANIFEST, "application/vnd.oci.image.manifest.v1+json")


def test_each_layer_type_names_its_encoding_and_back() raises:
    var zstd = LayerEncoding.from_media_type(String(LAYER_TAR_ZSTD))
    var tar = LayerEncoding.from_media_type(String(LAYER_TAR))
    assert_true(Bool(zstd))
    assert_true(Bool(tar))
    assert_true(zstd.value() == LayerEncoding.TarZstd)
    assert_true(tar.value() == LayerEncoding.Tar)
    assert_equal(LayerEncoding.TarZstd.media_type(), LAYER_TAR_ZSTD)
    assert_equal(LayerEncoding.Tar.media_type(), LAYER_TAR)


def test_the_encodings_order_zstd_first() raises:
    var zstd = LayerEncoding.TarZstd
    var tar = LayerEncoding.Tar
    assert_true(zstd < tar)
    assert_true(zstd <= tar)
    assert_true(tar > zstd)
    assert_true(tar >= zstd)
    assert_true(zstd != tar)
    assert_false(zstd == tar)
    assert_true(zstd == LayerEncoding.TarZstd)
    assert_true(zstd <= LayerEncoding.TarZstd)
    assert_true(tar >= LayerEncoding.Tar)
    assert_false(tar < zstd)
    assert_false(zstd > tar)
    assert_false(zstd != LayerEncoding.TarZstd)


def test_a_generic_layer_type_is_never_a_layer() raises:
    var generic = List[String]()
    generic.append("application/vnd.oci.image.layer.v1.tar")
    generic.append("application/vnd.oci.image.layer.v1.tar+gzip")
    generic.append("application/vnd.oci.image.layer.v1.tar+zstd")
    generic.append("")
    generic.append(String(CONFIG))
    generic.append(String(MANIFEST))
    generic.append(String(ARTIFACT_TYPE))
    for text in generic:
        assert_false(Bool(LayerEncoding.from_media_type(text)), text)


def _accepted(text: String) -> Bool:
    return Bool(LayerEncoding.from_media_type(text))


def test_damaged_media_types_are_never_a_layer() raises:
    # A fixed linear sequence stands in for the Rust test's generator, so the
    # same damages run every time.
    var state: UInt64 = 0xD1B54A32D192ED03
    var valid = List[String]()
    valid.append(String(LAYER_TAR_ZSTD))
    valid.append(String(LAYER_TAR))
    var tail = String("+/. ")
    for text in valid:
        assert_true(_accepted(text))
        for round in range(600):
            state = state * 6364136223846793005 + 1442695040888963407
            var pick = Int((state >> 33) % 3)
            state = state * 6364136223846793005 + 1442695040888963407
            var at = Int((state >> 33) % UInt64(text.byte_length()))
            var damaged = String("")
            if pick == 0:
                var bytes = List[UInt8]()
                bytes.extend(Span(text.as_bytes()))
                bytes[at] = bytes[at] ^ UInt8(1 << Int((state >> 20) % 7))
                damaged = String(unsafe_from_utf8=Span(bytes))
            elif pick == 1:
                damaged = String(text[byte=0:at])
            else:
                damaged = text + String(tail[byte = at % 4 : at % 4 + 1])
            assert_true(
                not _accepted(damaged) or damaged == String(LAYER_TAR) or damaged == String(LAYER_TAR_ZSTD),
                damaged,
            )


def test_every_one_byte_cut_and_every_appended_byte_is_refused() raises:
    var valid = List[String]()
    valid.append(String(LAYER_TAR_ZSTD))
    valid.append(String(LAYER_TAR))
    for text in valid:
        for cut in range(text.byte_length()):
            var shorter = String(text[byte=0:cut])
            # Cutting `+zstd` off the zstd type leaves the plain tar type, which is a layer.
            assert_equal(_accepted(shorter), shorter == String(LAYER_TAR), shorter)
        for code in range(32, 127):
            assert_equal(_accepted(text + chr(code)), False, text + chr(code))
            assert_equal(_accepted(chr(code) + text), False, chr(code) + text)
    assert_true(_accepted(String(LAYER_TAR)))
    assert_false(_accepted(String(LAYER_TAR) + "+"))


def main() raises:
    test_the_media_types_are_the_wire_text()
    test_each_layer_type_names_its_encoding_and_back()
    test_the_encodings_order_zstd_first()
    test_a_generic_layer_type_is_never_a_layer()
    test_damaged_media_types_are_never_a_layer()
    test_every_one_byte_cut_and_every_appended_byte_is_refused()
    print("test_media: PASS")
