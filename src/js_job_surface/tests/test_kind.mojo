# =============================================================================
# test_kind.mojo: what each of `Kind`'s makers holds, for every code: the
# enum values only for an enum or a map of enum values, and a key and a value
# only for a map.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_job_surface import Choice, Kind


def test_a_scalar_holds_its_code_and_nothing_else() raises:
    var codes: List[Int] = [Kind.BOOL, Kind.I32, Kind.I64, Kind.U32, Kind.U64, Kind.F32, Kind.F64, Kind.TEXT]
    for i in range(len(codes)):
        var kind = Kind.scalar(codes[i])
        assert_equal(kind.code, codes[i])
        assert_equal(len(kind.choices), 0)
        assert_false(Bool(kind.key))
        assert_false(Bool(kind.value))


def test_seconds_and_a_file_hold_their_code_only() raises:
    var seconds = Kind.seconds()
    assert_equal(seconds.code, Kind.SECONDS)
    assert_equal(len(seconds.choices), 0)
    assert_false(Bool(seconds.key))
    assert_false(Bool(seconds.value))
    var file = Kind.file()
    assert_equal(file.code, Kind.FILE)
    assert_equal(len(file.choices), 0)
    assert_false(Bool(file.key))
    assert_false(Bool(file.value))


def test_an_enum_holds_its_values_in_order() raises:
    var choices: List[Choice] = [Choice("unspecified", "SHADE_UNSPECIFIED"), Choice("dark-grey", "SHADE_DARK_GREY")]
    var kind = Kind.enumeration(choices^)
    assert_equal(kind.code, Kind.ENUM)
    assert_equal(len(kind.choices), 2)
    assert_equal(kind.choices[1].short, "dark-grey")
    assert_equal(kind.choices[1].name, "SHADE_DARK_GREY")
    assert_false(Bool(kind.key))
    assert_false(Bool(kind.value))


def test_a_map_holds_its_key_its_value_and_the_values_of_an_enum_value() raises:
    var text = Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]())
    assert_equal(text.code, Kind.PAIR)
    assert_equal(text.key.value(), Kind.TEXT)
    assert_equal(text.value.value(), Kind.TEXT)
    assert_equal(len(text.choices), 0)
    var choices: List[Choice] = [Choice("dark-grey", "SHADE_DARK_GREY")]
    var shades = Kind.pair(Kind.U32, Kind.ENUM, choices^)
    assert_equal(shades.key.value(), Kind.U32)
    assert_equal(shades.value.value(), Kind.ENUM)
    assert_equal(shades.choices[0].name, "SHADE_DARK_GREY")
    assert_true(shades.code != Kind.ENUM)


def main() raises:
    test_a_scalar_holds_its_code_and_nothing_else()
    test_seconds_and_a_file_hold_their_code_only()
    test_an_enum_holds_its_values_in_order()
    test_a_map_holds_its_key_its_value_and_the_values_of_an_enum_value()
    print("test_kind: PASS")
