# =============================================================================
# test_caps.mojo: the capabilities frame (`Caps`), the `bundle` capability
# value, the Xcode build id and the read model (caps.mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.caps import (
    Caps,
    LOG_UPLOAD_CAPABILITY,
    ONE_JOB_CAPABILITY,
    ReadModel,
    bundle_capability,
    is_xcode_build,
)
from js_wire.codec import DecodeError, parse_document
from js_wire.error import Rule, ValidationError
from js_wire.limits import (
    MAX_BUNDLE_CAPABILITY_DIGESTS,
    MAX_BUNDLE_CAPABILITY_VALUE_LEN,
    MAX_CAPS_BUNDLES,
    MAX_CAPS_XCODES,
    MAX_XCODE_BUILD_LEN,
    capability_value_max,
)
from js_wire.refusal import INVALID_CAPS


def _hex2(n: Int) -> String:
    var digits = "0123456789abcdef"
    return String(digits[byte = n // 16 : n // 16 + 1]) + String(digits[byte = n % 16 : n % 16 + 1])


def digest(n: Int) -> String:
    var out = String("sha256:")
    for _ in range(32):
        out += _hex2(n)
    return out^


def wide_digest(n: Int) -> String:
    """`sha256:` and the 64 hex digits of `n`."""
    var digits = "0123456789abcdef"
    var hex = String()
    var v = n
    for _ in range(64):
        var d = v % 16
        var joined = String(digits[byte = d : d + 1]) + hex
        hex = joined^
        v = v // 16
    return String("sha256:") + hex


def caps() -> Caps:
    return Caps(
        [digest(1), digest(2)],
        "/Volumes/work/bundles",
        ReadModel.Allow,
        ["16C5032a", "15F31d"],
    )


def refused(frame: Caps) -> ValidationError:
    try:
        frame.validate()
    except e:
        return e
    return ValidationError("", Rule.Empty, "accepted")


def expect_refused(frame: Caps, field: String, rule: Rule) raises:
    var e = refused(frame)
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, String(field) + ": " + String(e.rule))
    assert_equal(e.code, INVALID_CAPS)


def test_a_caps_frame_has_one_wire_form_and_defaults() raises:
    """A frame writes its four members in order with the read model spelled
    `allow`, reads back the same, and a frame of `{}` reads as the empty frame
    with the open read model, which validates."""
    var text = caps().encode()
    assert_equal(
        text,
        '{"bundles":["' + digest(1) + '","' + digest(2) + '"],"bundle_root":"/Volumes/work/bundles",'
        + '"read_model":"allow","xcode":["16C5032a","15F31d"]}',
    )
    assert_true(Caps.decode(text) == caps())
    assert_false(Caps.decode(text) != caps())
    var empty = Caps.decode("{}")
    assert_true(empty == Caps())
    assert_true(empty.read_model == ReadModel.Open)
    empty.validate()
    caps().validate()
    assert_equal(Caps().encode(), '{"bundles":[],"bundle_root":"","read_model":"open","xcode":[]}')


def test_caps_decode_refusals() raises:
    """A frame that is not an object, a read model that is not a known
    string, a member of the wrong type and a `null` member are decode errors,
    never a default."""
    for bad in [
        "[]",
        '{"read_model":"wide"}',
        '{"read_model":1}',
        '{"read_model":null}',
        '{"bundles":"x"}',
        '{"bundles":null}',
        '{"bundle_root":1}',
        '{"xcode":[1]}',
        '{"bundle_root":"a","bundle_root":"b"}',
    ]:
        var got = False
        try:
            _ = Caps.decode(bad)
        except e:
            got = True
        assert_true(got, bad)


def test_the_read_model_spells_open_and_allow() raises:
    """The read model is `open` or `allow` on the wire and as text, defaults
    to open, and an unknown text is refused naming it."""
    assert_equal(String(ReadModel.Open), "open")
    assert_equal(String(ReadModel.Allow), "allow")
    assert_true(ReadModel.default() == ReadModel.Open)
    assert_true(ReadModel.Open != ReadModel.Allow)
    assert_true(ReadModel.from_json(parse_document('"allow"')) == ReadModel.Allow)
    assert_true(ReadModel.from_json(parse_document('"open"')) == ReadModel.Open)
    var message = String()
    try:
        _ = ReadModel.from_json(parse_document('"Open"'))
    except e:
        message = String(e)
    assert_equal(message, "unknown variant `Open` for `ReadModel`")
    var buf = List[UInt8]()
    ReadModel.Allow.write_json(buf)
    assert_equal(String(unsafe_from_utf8=Span(buf)), '"allow"')


def test_a_malformed_caps_frame_is_refused() raises:
    """Each malformed frame is refused `invalid-caps` naming the field: a
    short, upper case or other-algorithm digest, digests out of order or
    repeated, too many of them, a relative or control-character root, an Xcode
    build with a bad byte, too long, empty, repeated or too many."""
    var f = caps()
    f.bundles = ["sha256:ab"]
    expect_refused(f, "caps.bundles", Rule.BadChars)
    f = caps()
    f.bundles = [digest(1).upper()]
    expect_refused(f, "caps.bundles", Rule.BadChars)
    f = caps()
    var other = digest(1)
    f.bundles = ["sha512" + String(other[byte=6:])]
    expect_refused(f, "caps.bundles", Rule.BadChars)
    f = caps()
    f.bundles = ["sha256:" + String("g") * 64]
    expect_refused(f, "caps.bundles", Rule.BadChars)
    f = caps()
    f.bundles = [digest(2), digest(1)]
    expect_refused(f, "caps.bundles", Rule.Inconsistent)
    f = caps()
    f.bundles = [digest(1), digest(1)]
    expect_refused(f, "caps.bundles", Rule.Inconsistent)
    f = caps()
    f.bundles = List[String]()
    for n in range(MAX_CAPS_BUNDLES + 1):
        f.bundles.append(wide_digest(n))
    expect_refused(f, "caps.bundles", Rule.TooMany)
    f.bundles.pop()
    f.validate()
    f = caps()
    f.bundle_root = "bundles"
    expect_refused(f, "caps.bundle_root", Rule.Escapes)
    f = caps()
    f.bundle_root = "/a\nb"
    expect_refused(f, "caps.bundle_root", Rule.BadChars)
    f = caps()
    f.xcode = ["a b"]
    expect_refused(f, "caps.xcode", Rule.BadChars)
    f = caps()
    f.xcode = [""]
    expect_refused(f, "caps.xcode", Rule.Empty)
    f = caps()
    f.xcode = [String("a") * (MAX_XCODE_BUILD_LEN + 1)]
    expect_refused(f, "caps.xcode", Rule.TooLong)
    f.xcode = [String("a") * MAX_XCODE_BUILD_LEN]
    f.validate()
    f = caps()
    f.xcode = ["a", "a"]
    expect_refused(f, "caps.xcode", Rule.Duplicate)
    f = caps()
    f.xcode = List[String]()
    for n in range(MAX_CAPS_XCODES + 1):
        f.xcode.append("b" + String(n))
    expect_refused(f, "caps.xcode", Rule.TooMany)
    f.xcode.pop()
    f.validate()


def test_the_bundle_capability_lists_digests_and_stops_at_the_wire_cap() raises:
    """The capability value lists the digests with commas, and a host that
    holds more than the wire takes reports the first of them."""
    assert_equal(bundle_capability(List[String]()), "")
    assert_equal(bundle_capability([digest(1)]), digest(1))
    assert_equal(bundle_capability([digest(1), digest(2)]), digest(1) + "," + digest(2))
    var all = List[String]()
    for n in range(40):
        all.append(digest(n))
    var shown = bundle_capability(all)
    assert_equal(len(shown.split(",")), MAX_BUNDLE_CAPABILITY_DIGESTS)
    assert_equal(shown.byte_length(), MAX_BUNDLE_CAPABILITY_VALUE_LEN)
    assert_true(shown.startswith(digest(0)))


def test_only_the_bundle_capability_may_be_long() raises:
    """The `bundle` key has its own value cap and the other keys the common
    one."""
    assert_equal(capability_value_max("bundle"), MAX_BUNDLE_CAPABILITY_VALUE_LEN)
    assert_equal(capability_value_max("os"), 128)
    assert_equal(capability_value_max("bundles"), 128)


def test_is_xcode_build_follows_the_build_id_rule() raises:
    """A build id is 1 to 32 bytes of `[A-Za-z0-9._-]` starting with a letter
    or digit; it never holds the comma that joins builds."""
    assert_true(is_xcode_build("16C5032a"))
    assert_true(is_xcode_build("1"))
    assert_true(is_xcode_build("1.2_3-4"))
    assert_true(is_xcode_build(String("a") * MAX_XCODE_BUILD_LEN))
    assert_false(is_xcode_build(""))
    assert_false(is_xcode_build("16C5032a,16E140"))
    assert_false(is_xcode_build(".16C"))
    assert_false(is_xcode_build("-16C"))
    assert_false(is_xcode_build("16C 5032a"))
    assert_false(is_xcode_build(String("a") * (MAX_XCODE_BUILD_LEN + 1)))


def test_the_capability_names() raises:
    """The two capability keys are spelled as agents already report them."""
    assert_equal(ONE_JOB_CAPABILITY, "one-job")
    assert_equal(LOG_UPLOAD_CAPABILITY, "log-upload")


def main() raises:
    test_a_caps_frame_has_one_wire_form_and_defaults()
    test_caps_decode_refusals()
    test_the_read_model_spells_open_and_allow()
    test_a_malformed_caps_frame_is_refused()
    test_the_bundle_capability_lists_digests_and_stops_at_the_wire_cap()
    test_only_the_bundle_capability_may_be_long()
    test_is_xcode_build_follows_the_build_id_rule()
    test_the_capability_names()
    print("test_caps: PASS")
