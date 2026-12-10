# =============================================================================
# test_version_fields.mojo: the `--version --json` objects `Version.parse`
# reads, and the value it reads from each.
#
# The ported cases of `the_version_object_is_read_by_its_fields`,
# `the_version_object_ignores_a_field_it_does_not_know`,
# `the_version_object_may_carry_seq`, `..._a_relay_level` and
# `..._the_full_commit` (crates/js-types/src/sched/version.rs), with the
# boundaries of a number member and of an optional member given `null`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Version

comptime SHORT = "0123456789ab"
comptime FULL = "0123456789abcdef0123456789abcdef01234567"
# The object of the Rust tests' `json(COMMIT, "release")`.
comptime SHAPE = '{"admin_protocol":1,"commit":"0123456789ab","meta_log":4,"min_protocol":3,"profile":"release","protocol":4,"state_schema":7,"version":"0.1.0"}'
# What a build before `admin_protocol`, `meta_log` and `seq` printed.
comptime OLD = '{"commit":"0123456789ab","min_protocol":3,"profile":"release","protocol":4,"state_schema":7,"version":"0.1.0"}'


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _parse(text: String) raises -> Version:
    return Version.parse(_bytes(text))


def _with(extra: String) -> String:
    """SHAPE with `extra` (`,"name":value`) added after its last member."""
    return String(SHAPE).replace("}", extra + "}")


def test_the_version_object_is_read_by_its_fields() raises:
    var expected = Version(
        Optional[UInt64](UInt64(1)),
        String(SHORT),
        Optional[String](),
        Optional[UInt64](UInt64(4)),
        UInt64(3),
        UInt64(4),
        String("release"),
        Optional[UInt64](),
        Optional[UInt64](),
        UInt64(7),
        String("0.1.0"),
        Optional[String](),
    )
    var v = _parse(SHAPE)
    assert_true(v == expected)
    assert_false(v != expected)
    # Each field is compared: one differing value makes the two unequal.
    var other = _parse(String(SHAPE).replace('"protocol":4', '"protocol":5'))
    assert_true(v != other)


def test_an_older_build_without_the_later_fields_reads() raises:
    var old = _parse(OLD)
    assert_false(Bool(old.admin_protocol))
    assert_false(Bool(old.meta_log))
    assert_false(Bool(old.seq))
    assert_false(Bool(old.relay))
    assert_false(Bool(old.commit_full))
    assert_false(Bool(old.platform))
    assert_equal(old.commit, SHORT)
    assert_equal(old.state_schema, UInt64(7))
    # An absent optional field and a present one are not the same version.
    assert_true(old != _parse(SHAPE))


def test_the_platform_is_read_when_the_build_says() raises:
    var v = _parse(_with(',"platform":"linux-arm64"'))
    assert_equal(v.platform.value(), "linux-arm64")
    assert_true(v == _parse(_with(',"platform":"linux-arm64"')))
    assert_true(v != _parse(_with(',"platform":"linux-x86_64"')))
    assert_true(v != _parse(SHAPE))


def test_a_field_it_does_not_know_is_ignored() raises:
    var extras = List[String]()
    extras.append(',"future":true')
    extras.append(',"future":{"a":[1,2,{"b":null}]},"other":"x"')
    # A member it does not know may repeat: serde skips it unread.
    extras.append(',"future":1,"future":"two"')
    for i in range(len(extras)):
        assert_true(_parse(_with(extras[i])) == _parse(SHAPE), extras[i])


def test_the_seq_is_read_and_zero_is_a_value() raises:
    assert_false(Bool(_parse(SHAPE).seq))
    assert_equal(_parse(_with(',"seq":812')).seq.value(), UInt64(812))
    # 0 means the build could not count its commits: a value, not an absent field.
    assert_equal(_parse(_with(',"seq":0')).seq.value(), UInt64(0))


def test_the_relay_level_is_read() raises:
    assert_false(Bool(_parse(SHAPE).relay))
    for level in range(3):
        var v = _parse(_with(String(',"relay":') + String(level)))
        assert_equal(v.relay.value(), UInt64(level))


def test_the_full_commit_is_read_beside_the_short_one() raises:
    assert_false(Bool(_parse(SHAPE).commit_full))
    var v = _parse(_with(String(',"commit_full":"') + FULL + '"'))
    assert_equal(v.commit_full.value(), FULL)
    assert_equal(v.commit, SHORT)
    assert_true(v == _parse(_with(String(',"commit_full":"') + FULL + '"')))


def test_an_optional_field_given_null_reads_as_absent() raises:
    # serde reads `null` into an `Option` field as `None`.
    var v = _parse(
        String(OLD).replace(
            "}",
            ',"admin_protocol":null,"commit_full":null,"meta_log":null,"relay":null,"seq":null,"platform":null}',
        )
    )
    assert_true(v == _parse(OLD))


def test_a_number_field_reads_up_to_the_largest_u64() raises:
    var v = _parse(
        String(SHAPE).replace('"protocol":4', '"protocol":18446744073709551615')
    )
    assert_equal(v.protocol, UInt64(18446744073709551615))
    assert_equal(_parse(_with(',"seq":18446744073709551615')).seq.value(), UInt64(18446744073709551615))


def test_white_space_around_the_object_is_read() raises:
    assert_true(_parse(String(" \n\t") + SHAPE + "\r\n ") == _parse(SHAPE))


def main() raises:
    test_the_version_object_is_read_by_its_fields()
    test_an_older_build_without_the_later_fields_reads()
    test_the_platform_is_read_when_the_build_says()
    test_a_field_it_does_not_know_is_ignored()
    test_the_seq_is_read_and_zero_is_a_value()
    test_the_relay_level_is_read()
    test_the_full_commit_is_read_beside_the_short_one()
    test_an_optional_field_given_null_reads_as_absent()
    test_a_number_field_reads_up_to_the_largest_u64()
    test_white_space_around_the_object_is_read()
    print("test_version_fields: PASS")
