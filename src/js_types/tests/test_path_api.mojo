# =============================================================================
# test_path_api.mojo: the path rules the server and the agent share
# (`js_types.path`), each at both sides of its bound, and the character class
# they refuse (`js_types.text.hidden`).
#
# The port of the tests of crates/js-types/tests/path.rs, with the order of the
# faults, the runtime places one by one and the words of each fault added.
# `RUNTIME_PLACES` is a private list in Mojo: its nine entries are pinned by
# `RUNTIME_PLACES_LEN` and by a target at each of them being refused.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types.path import (
    MAX_PATH_LEN,
    RUNTIME_PLACES_LEN,
    PathFault,
    absolute,
    disjoint,
    distinct,
    relative,
    target,
)
from js_types.text import hidden


def _ok() -> String:
    return String("ok")


def _relative(value: String, allow_empty: Bool) -> String:
    """`ok`, or the text of the fault `relative` raises."""
    try:
        relative(value, allow_empty)
    except e:
        return String(e)
    return _ok()


def _absolute(value: String) -> String:
    try:
        absolute(value)
    except e:
        return String(e)
    return _ok()


def _target(value: String) -> String:
    try:
        target(value)
    except e:
        return String(e)
    return _ok()


def _disjoint(paths: List[String]) -> String:
    try:
        disjoint(paths)
    except e:
        return String(e)
    return _ok()


def _distinct(paths: List[String]) -> String:
    try:
        distinct(paths)
    except e:
        return String(e)
    return _ok()


def _rooted(length: Int) -> String:
    """`/` and then `length - 1` bytes of the letter `a`: an absolute path of
    `length` bytes."""
    return String("/") + String("a") * (length - 1)


def _upper(text: String) -> String:
    """`text` with the ASCII letters in upper case."""
    var out = List[UInt8]()
    var b = text.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c >= UInt8(ord("a")) and c <= UInt8(ord("z")):
            out.append(c - UInt8(32))
        else:
            out.append(c)
    return String(unsafe_from_utf8=Span(out))


def _cp(value: Int) -> Codepoint:
    return Codepoint.from_u32(UInt32(value)).value()


def _places() -> List[String]:
    """The nine places of `RUNTIME_PLACES`, as the Rust test pins them."""
    var places: List[String] = [
        "/proc",
        "/dev",
        "/sys",
        "/run/js-files",
        "/scratch",
        "/root",
        "/tmp",
        "/var/tmp",
        "/run",
    ]
    return places^


def test_a_relative_path_keeps_the_run_directory_rules() raises:
    assert_equal(_relative("", True), _ok())
    assert_equal(_relative("", False), String(PathFault.Empty))
    assert_equal(_relative("a/b.c/d-e_f", False), _ok())
    assert_equal(_relative(String("a") * MAX_PATH_LEN, False), _ok())
    var long = String("a") * (MAX_PATH_LEN + 1)
    assert_equal(_relative(long, False), String(PathFault.TooLong))
    var bad_chars: List[String] = [
        "caf" + String(chr(0xE9)),
        "a:b",
        "a,b",
        "a\\b",
        "a\nb",
        "a" + String(chr(0x202E)) + "b",
        "a" + String(chr(0)) + "b",
    ]
    for bad in bad_chars:
        assert_equal(_relative(bad, False), String(PathFault.BadChars), msg=bad)
    var escapes: List[String] = ["/a", "..", "a/../b", "a/.."]
    for bad in escapes:
        assert_equal(_relative(bad, False), String(PathFault.Escapes), msg=bad)
    var empties: List[String] = ["a//b", "a/", "./a", "a/./b", "."]
    for bad in empties:
        assert_equal(_relative(bad, False), String(PathFault.Empty), msg=bad)


def test_an_absolute_path_is_in_normal_form() raises:
    var good: List[String] = [
        "/a",
        "/srv/trees/ab:cd,ef",
        "/data/caf" + String(chr(0xE9)),
        "/a b/c",
    ]
    for g in good:
        assert_equal(_absolute(g), _ok(), msg=g)
    assert_equal(_absolute(_rooted(MAX_PATH_LEN)), _ok())
    assert_equal(
        _absolute(_rooted(MAX_PATH_LEN + 1)), String(PathFault.TooLong)
    )
    var empties: List[String] = ["", "/", "/a/", "/a//b", "/a/./b", "/."]
    for bad in empties:
        assert_equal(_absolute(bad), String(PathFault.Empty), msg=bad)
    var escapes: List[String] = ["a", "a/b", "./a", "/..", "/a/../b", "/a/../"]
    for bad in escapes:
        assert_equal(_absolute(bad), String(PathFault.Escapes), msg=bad)
    var bad_chars: List[String] = [
        "/a" + String(chr(0)) + "b",
        "/a\nb",
        "/a" + String(chr(0x7F)),
        "/a" + String(chr(0x202E)) + "b",
    ]
    for bad in bad_chars:
        assert_equal(_absolute(bad), String(PathFault.BadChars), msg=bad)


def test_a_target_is_outside_the_runtime_places() raises:
    var places = _places()
    assert_equal(len(places), RUNTIME_PLACES_LEN)
    assert_equal(RUNTIME_PLACES_LEN, 9)
    for place in places:
        var below = place + "/x"
        var upper = _upper(place)
        assert_equal(_target(place), String(PathFault.RuntimePlace), msg=place)
        assert_equal(_target(below), String(PathFault.RuntimePlace), msg=below)
        assert_equal(_target(upper), String(PathFault.RuntimePlace), msg=upper)
    var good: List[String] = [
        "/work",
        "/work/sdk",
        "/procfs",
        "/runner",
        "/var",
        "/var/tmpx",
        "/tmp2",
    ]
    for g in good:
        assert_equal(_target(g), _ok(), msg=g)


def test_a_target_is_an_absolute_ascii_path_in_normal_form() raises:
    assert_equal(_target(_rooted(MAX_PATH_LEN)), _ok())
    assert_equal(
        _target(_rooted(MAX_PATH_LEN + 1)), String(PathFault.TooLong)
    )
    var empties: List[String] = ["", "/", "/work/", "/work//sdk", "/work/./sdk"]
    for bad in empties:
        assert_equal(_target(bad), String(PathFault.Empty), msg=bad)
    var escapes: List[String] = ["work", "work/sdk", "/work/../proc", "/.."]
    for bad in escapes:
        assert_equal(_target(bad), String(PathFault.Escapes), msg=bad)
    var bad_chars: List[String] = [
        "/a:b",
        "/a,b",
        "/a\\b",
        "/caf" + String(chr(0xE9)),
        "/a" + String(chr(0)) + "b",
    ]
    for bad in bad_chars:
        assert_equal(_target(bad), String(PathFault.BadChars), msg=bad)
    assert_equal(
        _target("/caf" + String(chr(0xE9)) + "/.."),
        String(PathFault.BadChars),
    )
    assert_equal(_target("/a/..//b"), String(PathFault.Escapes))
    assert_equal(_relative("a/../b//", False), String(PathFault.Escapes))
    assert_equal(_absolute("/a/..//b"), String(PathFault.Escapes))


def test_lists_of_paths_refuse_repeats_and_disjoint_ones_nesting() raises:
    var dup: List[String] = ["a", "A"]
    assert_equal(_disjoint(dup), String(PathFault.Duplicate))
    var nested: List[String] = ["a/b", "a"]
    assert_equal(_disjoint(nested), String(PathFault.Nested))
    var nested_case: List[String] = ["a", "A/b"]
    assert_equal(_disjoint(nested_case), String(PathFault.Nested))
    var empties: List[String] = ["", ""]
    assert_equal(_disjoint(empties), String(PathFault.Duplicate))
    var siblings: List[String] = ["a/b", "a/bc", "", "c"]
    assert_equal(_disjoint(siblings), _ok())
    assert_equal(_disjoint(List[String]()), _ok())
    var mounts: List[String] = ["/work", "/work/sdk", "/WORK/lib"]
    assert_equal(_distinct(mounts), _ok())
    var repeated: List[String] = ["/work/sdk", "/a", "/Work/SDK"]
    assert_equal(_distinct(repeated), String(PathFault.Duplicate))
    assert_equal(_distinct(List[String]()), _ok())


def test_a_fault_names_its_rule_alone() raises:
    assert_equal(
        String(PathFault.Empty), "is empty or has an empty or `.` part"
    )
    assert_equal(String(PathFault.TooLong), "is longer than the cap")
    assert_equal(
        String(PathFault.BadChars), "holds a character that is not allowed"
    )
    assert_equal(String(PathFault.Escapes), "leaves its root")
    assert_equal(String(PathFault.Duplicate), "repeats another path")
    assert_equal(String(PathFault.Nested), "lies below another path")
    assert_equal(
        String(PathFault.RuntimePlace),
        "names a place the runtime keeps for itself",
    )


def test_hidden_is_a_control_or_a_format_character() raises:
    var hid: List[Int] = [0, 0x0A, 0x7F, 0xAD, 0x202E, 0x2028, 0xE007F]
    for c in hid:
        assert_true(hidden(_cp(c)), msg=String(c))
    var shown: List[Int] = [ord("a"), ord(" "), 0xAC, 0xAE, 0xE9]
    for c in shown:
        assert_false(hidden(_cp(c)), msg=String(c))


# ---- the cases the ported tests leave out -----------------------------------


def test_faults_compare_by_rule() raises:
    assert_true(PathFault.Empty == PathFault.Empty)
    assert_true(PathFault.Empty != PathFault.TooLong)
    assert_true(PathFault.Duplicate != PathFault.Nested)
    assert_equal(MAX_PATH_LEN, 4096)


def test_the_empty_path_is_checked_before_the_length_and_characters() raises:
    assert_equal(_absolute(""), String(PathFault.Empty))
    assert_equal(_target(""), String(PathFault.Empty))
    # Too long wins over a refused character.
    var long_bad = String(chr(0xE9)) * (MAX_PATH_LEN + 1)
    assert_equal(_relative(long_bad, False), String(PathFault.TooLong))
    var long_hidden = "/" + String(chr(0)) * MAX_PATH_LEN
    assert_equal(_absolute(long_hidden), String(PathFault.TooLong))


def test_a_bound_counts_bytes_not_characters() raises:
    # 2048 two-byte letters are 4096 bytes, within the cap, so a relative path
    # of them is refused for its characters; with the leading `/` they are 4097
    # bytes and an absolute path of them is too long.
    var wide = String(chr(0xE9)) * 2048
    assert_equal(_relative(wide, False), String(PathFault.BadChars))
    assert_equal(_absolute("/" + wide), String(PathFault.TooLong))
    assert_equal(_absolute(_rooted(1)), String(PathFault.Empty))


def test_dot_and_dot_dot_look_like_names_only_inside_a_longer_part() raises:
    var names: List[String] = ["..a", "a/..b", "...", ".hidden", "a/.b/c.", "a.."]
    for n in names:
        assert_equal(_relative(n, False), _ok(), msg=n)
        assert_equal(_absolute("/" + n), _ok(), msg=n)
        assert_equal(_target("/" + n), _ok(), msg=n)


def test_an_absolute_path_without_a_root_escapes_before_its_parts_are_read() raises:
    assert_equal(_absolute("a//b"), String(PathFault.Escapes))
    assert_equal(_absolute("a/../b"), String(PathFault.Escapes))
    assert_equal(_absolute("/a/.."), String(PathFault.Escapes))
    assert_equal(_absolute("/a/..b"), _ok())


def test_a_target_checks_length_then_root_then_the_relative_rules() raises:
    assert_equal(_target(String("a") * MAX_PATH_LEN), String(PathFault.Escapes))
    assert_equal(
        _target(String("a") * (MAX_PATH_LEN + 1)), String(PathFault.TooLong)
    )
    assert_equal(_target("/a/../b"), String(PathFault.Escapes))
    assert_equal(_target("/a\\..//b"), String(PathFault.BadChars))


def test_a_target_below_a_runtime_place_is_refused_in_any_case() raises:
    assert_equal(_target("/Run/Js-Files/x"), String(PathFault.RuntimePlace))
    assert_equal(_target("/run/js-filesx"), String(PathFault.RuntimePlace))
    assert_equal(_target("/VAR/TMP/x"), String(PathFault.RuntimePlace))
    assert_equal(_target("/var/tmp"), String(PathFault.RuntimePlace))
    assert_equal(_target("/run/other"), String(PathFault.RuntimePlace))
    assert_equal(_target("/var/log"), _ok())
    assert_equal(_target("/scratchpad"), _ok())
    assert_equal(_target("/rootfs"), _ok())
    assert_equal(_target("/devices"), _ok())
    assert_equal(_target("/system"), _ok())


def test_the_first_pair_in_list_order_decides_the_fault() raises:
    var nested_first: List[String] = ["a", "a/b", "a"]
    assert_equal(_disjoint(nested_first), String(PathFault.Nested))
    var duplicate_first: List[String] = ["a", "a", "a/b"]
    assert_equal(_disjoint(duplicate_first), String(PathFault.Duplicate))
    var deep: List[String] = ["a/b", "a/b/c"]
    assert_equal(_disjoint(deep), String(PathFault.Nested))
    var shared_prefix: List[String] = ["a", "ab", "a-b"]
    assert_equal(_disjoint(shared_prefix), _ok())
    var triple: List[String] = ["x", "y", "X"]
    assert_equal(_distinct(triple), String(PathFault.Duplicate))
    var alone: List[String] = ["a"]
    assert_equal(_disjoint(alone), _ok())
    assert_equal(_distinct(alone), _ok())
    var empty_beside: List[String] = ["", "a"]
    assert_equal(_disjoint(empty_beside), _ok())
    var empty_repeats: List[String] = ["", "a", ""]
    assert_equal(_distinct(empty_repeats), String(PathFault.Duplicate))


def main() raises:
    test_a_relative_path_keeps_the_run_directory_rules()
    test_an_absolute_path_is_in_normal_form()
    test_a_target_is_outside_the_runtime_places()
    test_a_target_is_an_absolute_ascii_path_in_normal_form()
    test_lists_of_paths_refuse_repeats_and_disjoint_ones_nesting()
    test_a_fault_names_its_rule_alone()
    test_hidden_is_a_control_or_a_format_character()
    test_faults_compare_by_rule()
    test_the_empty_path_is_checked_before_the_length_and_characters()
    test_a_bound_counts_bytes_not_characters()
    test_dot_and_dot_dot_look_like_names_only_inside_a_longer_part()
    test_an_absolute_path_without_a_root_escapes_before_its_parts_are_read()
    test_a_target_checks_length_then_root_then_the_relative_rules()
    test_a_target_below_a_runtime_place_is_refused_in_any_case()
    test_the_first_pair_in_list_order_decides_the_fault()
    print("test_path_api: PASS")
