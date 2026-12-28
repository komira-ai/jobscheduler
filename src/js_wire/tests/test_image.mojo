# =============================================================================
# test_image.mojo: the image reference grammar and the pin checks of an image
# and of a bundle (`image`, `pinned`, `bundle`, `bundle_pinned`).
#
# The port of the grammar tests of crates/js-agent-wire/tests/hostile_refs.rs,
# of tests/pinned_image.rs and of the table of tests/pinned_bundle.rs. The Rust
# tests reach the checks through `JobSpec`, which is not ported yet; here each
# runs the same functions `JobSpec.validate` and `require_pinned` call, under
# the field and code each uses.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_wire.check import At
from js_wire.error import Rule, ValidationError
from js_wire.image import bundle, bundle_pinned, image, pinned
from js_wire.limits import MAX_IMAGE_LEN
from js_wire.refusal import (
    BUNDLE_DIGEST_REQUIRED,
    IMAGE_DIGEST_REQUIRED,
    INVALID_BUNDLE,
    INVALID_IMAGE,
)

comptime ACCEPTED = 0
comptime UNPINNED = 1
comptime MALFORMED = 2


def _long(n: Int) -> String:
    return String("a") * n


def _hex(n: Int) -> String:
    var digits = String("0123456789abcdef")
    var out = String()
    for i in range(n):
        out += String(digits[byte = i % 16 : i % 16 + 1])
    return out^


def _grammar(value: String) -> Optional[ValidationError]:
    try:
        image(At("image", INVALID_IMAGE), value)
    except e:
        return Optional[ValidationError](e)
    return None


def _image_verdict(value: String) raises -> Int:
    """What `JobSpec.validate` then `require_pinned` say of an image."""
    var grammar = _grammar(value)
    if grammar:
        assert_equal(String(grammar.value().code), String(INVALID_IMAGE))
        return MALFORMED
    try:
        pinned(At("image", IMAGE_DIGEST_REQUIRED), value)
    except e:
        assert_equal(String(e.field), "image")
        assert_true(e.rule == Rule.NotPinned)
        assert_equal(String(e.code), String(IMAGE_DIGEST_REQUIRED))
        return UNPINNED
    return ACCEPTED


def _bundle_verdict(value: String) raises -> Int:
    """What `JobSpec.validate` then `require_pinned` say of a bundle."""
    try:
        bundle(At("bundle", INVALID_BUNDLE), value)
    except e:
        assert_equal(String(e.field), "bundle")
        assert_equal(String(e.code), String(INVALID_BUNDLE))
        return MALFORMED
    try:
        bundle_pinned(At("bundle", BUNDLE_DIGEST_REQUIRED), value)
    except e:
        assert_equal(String(e.field), "bundle")
        assert_true(e.rule == Rule.NotPinned)
        assert_equal(String(e.code), String(BUNDLE_DIGEST_REQUIRED))
        return UNPINNED
    return ACCEPTED


def _bad_grammar(value: String) raises:
    var fault = _grammar(value)
    assert_true(Bool(fault))
    var e = fault.value()
    assert_equal(String(e.field), "image")
    assert_true(e.rule == Rule.BadChars)
    assert_equal(String(e.code), String(INVALID_IMAGE))


def test_an_image_cannot_name_a_transport() raises:
    """A reference a container tool would read as a local transport and a host
    path is refused as `invalid-image`, even where the rest would parse as a
    tag."""
    var images: List[String] = [
        "oci:/var/lib/x",
        "dir:/etc",
        "docker-archive:/tmp/a.tar",
        "docker://x",
        "docker://registry.example.com/x",
        "containers-storage:foo",
        "oci-archive:/a",
        "docker-daemon:img",
        "ostree:x@/y",
        "sif:/x",
        "tarball:/x",
        "docker:x",
        "oci:latest",
        "dir:5000/x",
    ]
    for value in images:
        _bad_grammar(value)


def test_an_image_follows_the_reference_grammar() raises:
    """The grammar `name[:tag][@digest]`: a bad component, port, tag or digest
    is refused; each entry is a different defect (empty or doubled `/`, an
    empty or malformed port, an empty, over-long or badly started tag, a
    short, upper-case or unnamed digest, a path component in upper case or
    ending in a separator, an IPv6 host, and a second `@`)."""
    var sha = "sha256:" + _hex(64)
    var images: List[String] = [
        "a//b",
        "a/",
        "/a",
        "a:",
        "a:-1",
        "a:.b",
        "a:b c",
        "a@",
        "a@sha256",
        "a@sha256:",
        "a@sha256:xyz",
        "A_/x",
        "a/B",
        "a/b/C",
        "a/b__",
        "a___b",
        "a-.b",
        "a..b",
        "a.-b",
        "-a",
        "a-",
        ".a",
        "a:b:c",
        "a:b/c",
        "host:/x",
        "host:1:2/x",
        "[::1]:5000/x",
        "ho st/x",
        "\u00e9/x",
        "a/\u00e9",
        "a:" + _long(129),
        "a@sha256:" + _hex(31),
        "a@sha256:" + _hex(64).upper(),
        "a@Sha256:" + _hex(64),
        "a@:" + _hex(64),
        "a@" + sha + "@" + sha,
        "a@sha..256:" + _hex(64),
        "a@sha256+:" + _hex(64),
        "a@sha256:" + _hex(40) + ":" + _hex(1),
        "a/b:t:u",
        "h:/b",
        "-h/x",
        "h-/x",
        "h..x/y",
        "a.b:12a/x",
        "a b",
    ]
    for value in images:
        _bad_grammar(value)


def test_real_image_references_pass() raises:
    """Real references pass: bare names, tags, digests (the shortest and an
    unusual algorithm), registries with and without a port, an upper-case
    domain, an IP domain, `_`, `__` and `-` runs in a path, and a tag of
    exactly 128 bytes."""
    var sha = "sha256:" + _hex(64)
    var images: List[String] = [
        "alpine",
        "alpine:3.19",
        "a/b",
        "ghcr.io/org/app:v1",
        "registry.example.com:5000/team/app:v1",
        "localhost:5000/x",
        "localhost/x",
        "Registry.Example.COM/x",
        "192.0.2.1:5000/x",
        "team_a/app__x--y.z",
        "a:_x",
        "a:1.2-rc_1",
        "a.b/c",
        "a-b.c/d",
        "a:" + _long(128),
        "a@sha256:" + _hex(32),
        "a@sha512:" + _hex(128),
        "a@multi+hash.v2_x-y:" + _hex(40),
        "host:5000/a/b/c:tag@" + sha,
        "a:v1@" + sha,
        _long(MAX_IMAGE_LEN),
    ]
    for value in images:
        assert_true(not Bool(_grammar(value)))


def test_an_image_is_non_empty_and_within_the_cap() raises:
    """An empty reference is `empty` and one over `MAX_IMAGE_LEN` bytes is
    `too-long`, both under `invalid-image`; the cap itself passes."""
    var empty = _grammar("")
    assert_true(empty.value().rule == Rule.Empty)
    assert_equal(String(empty.value().code), String(INVALID_IMAGE))
    var long = _grammar(_long(MAX_IMAGE_LEN + 1))
    assert_true(long.value().rule == Rule.TooLong)
    assert_equal(String(long.value().field), "image")
    assert_true(not Bool(_grammar(_long(MAX_IMAGE_LEN))))


def test_an_image_without_a_sha256_digest_is_refused() raises:
    """A tag-only image, a bare name, a short digest and other algorithms are
    refused `image-digest-required` naming `image`."""
    var images: List[String] = [
        "ubuntu:24.04",
        "alpine",
        "ghcr.io/o/i:v1",
        "a@sha256:" + _hex(40),
        "a@sha256:" + _hex(65),
        "a@sha512:" + _hex(128),
    ]
    for value in images:
        assert_equal(_image_verdict(value), UNPINNED)


def test_a_malformed_digest_is_an_invalid_image() raises:
    """Digests that break the grammar itself (upper case hex, fewer than 32
    digits, no algorithm) are refused as `invalid-image` before the pin is
    looked at."""
    var images: List[String] = [
        "a@sha256:" + _hex(64).upper(),
        "a@sha256:" + _hex(31),
        "a@sha256",
        "a@:abc",
    ]
    for value in images:
        assert_equal(_image_verdict(value), MALFORMED)


def test_a_digest_with_or_without_a_tag_passes() raises:
    """A digest alone, and a tag with a digest, pass the grammar and the pin."""
    var images: List[String] = [
        "a@sha256:" + _hex(64),
        "ghcr.io/o/i:v1@sha256:" + _hex(64),
        "localhost:5000/x/y:1.2-rc_1@sha256:" + _hex(64),
    ]
    for value in images:
        assert_equal(_image_verdict(value), ACCEPTED)


def test_images_and_bundles_accept_and_refuse_the_same_pins() raises:
    """One table of references run through the image checks and the bundle
    checks gives the same verdict for both: accepted, unpinned or malformed."""
    var hx = _hex(64)
    var values: List[String] = [
        "a@sha256:" + hx,
        "ghcr.io/o/i:v1@sha256:" + hx,
        "localhost:5000/x/y:1.2-rc_1@sha256:" + hx,
        "ubuntu:24.04",
        "alpine",
        "a@sha256:" + _hex(40),
        "a@sha256:" + _hex(63),
        "a@sha256:" + hx + "0",
        "a@sha512:" + hx + hx,
        "a@sha256:" + _hex(31),
        "a@sha256:" + hx.upper(),
        "a@sha256",
        "a@sha256:",
        "a@:abc",
        "A@sha256:" + hx,
        "oci:foo@sha256:" + hx,
        "a" + chr(0) + "b@sha256:" + hx,
        "two words",
        _long(MAX_IMAGE_LEN) + "@sha256:" + hx,
    ]
    var wants: List[Int] = [
        ACCEPTED,
        ACCEPTED,
        ACCEPTED,
        UNPINNED,
        UNPINNED,
        UNPINNED,
        UNPINNED,
        UNPINNED,
        UNPINNED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
        MALFORMED,
    ]
    for i in range(len(values)):
        assert_equal(_image_verdict(values[i]), wants[i])
        assert_equal(_bundle_verdict(values[i]), wants[i])


def test_a_bundle_is_refused_by_its_own_code() raises:
    """A tag-only bundle is refused `bundle-digest-required` naming `bundle`,
    a malformed one `invalid-bundle` with the rule of the grammar (bad
    characters, too long, empty)."""
    assert_equal(_bundle_verdict("toolchain:latest"), UNPINNED)
    var cases: List[String] = ["Bad Name@sha256:00", _long(MAX_IMAGE_LEN + 1), ""]
    var rules: List[Rule] = [Rule.BadChars, Rule.TooLong, Rule.Empty]
    for i in range(len(cases)):
        var failed = False
        try:
            bundle(At("bundle", INVALID_BUNDLE), cases[i])
        except e:
            failed = True
            assert_equal(String(e.field), "bundle")
            assert_true(e.rule == rules[i])
            assert_equal(String(e.code), String(INVALID_BUNDLE))
        assert_true(failed)


def main() raises:
    test_an_image_cannot_name_a_transport()
    test_an_image_follows_the_reference_grammar()
    test_real_image_references_pass()
    test_an_image_is_non_empty_and_within_the_cap()
    test_an_image_without_a_sha256_digest_is_refused()
    test_a_malformed_digest_is_an_invalid_image()
    test_a_digest_with_or_without_a_tag_passes()
    test_images_and_bundles_accept_and_refuse_the_same_pins()
    test_a_bundle_is_refused_by_its_own_code()
    print("test_image: PASS")
