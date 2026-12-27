# =============================================================================
# test_path.mojo: the one type a path takes on its way into a profile, and the
# port lists of the network levels.
#
# Ports these tests of crates/js-mac-pool/tests/hostile.rs, in its order:
# paths_that_are_not_plain_absolute_normal_text_are_refused,
# a_path_that_is_not_utf8_is_refused,
# the_longest_path_and_non_ascii_text_are_accepted, every_error_says_what_is_wrong,
# port_lists_that_are_empty_zero_or_too_long_are_refused,
# a_port_list_keeps_each_port_once_lowest_first,
# a_child_is_one_more_normal_component and under_is_by_whole_components.
#
# Differences from the Rust tests: Rust's `AbsPath::new(&Path)` is `AbsPath.from_bytes`
# here (the bytes of a path), and a control character is written with `chr`.
#
# Tests with no Rust counterpart: a_control_character_of_the_c1_block_is_refused,
# a_path_is_ordered_by_its_bytes and a_ports_error_is_a_value.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import AbsPath, MAX_PATH_BYTES, MAX_PORTS, PathError, Ports, PortsError


def _rep(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _refusal(text: String) raises -> PathError:
    """The error `AbsPath.parse` gives `text`; fails the test when it is accepted."""
    try:
        _ = AbsPath.parse(text)
    except e:
        return e^
    raise Error("accepted: " + text)


def _ports_refusal(list: List[UInt16]) raises -> PortsError:
    try:
        _ = Ports.new(list)
    except e:
        return e^
    raise Error("accepted a port list")


def _ports(list: List[UInt16]) raises -> Ports:
    return Ports.new(list)


def test_paths_that_are_not_plain_absolute_normal_text_are_refused() raises:
    var texts = List[String]()
    var errors = List[PathError]()
    texts.append("")
    errors.append(PathError.not_absolute())
    texts.append("relative/path")
    errors.append(PathError.not_absolute())
    texts.append("./run")
    errors.append(PathError.not_absolute())
    texts.append("/")
    errors.append(PathError.root())
    texts.append("/a/../b")
    errors.append(PathError.not_normal())
    texts.append("/a/..")
    errors.append(PathError.not_normal())
    texts.append("/a/./b")
    errors.append(PathError.not_normal())
    texts.append("/a//b")
    errors.append(PathError.not_normal())
    texts.append("//a")
    errors.append(PathError.not_normal())
    texts.append("/a/b/")
    errors.append(PathError.not_normal())
    texts.append("/a" + chr(10) + "b")
    errors.append(PathError.control())
    texts.append("/a" + chr(13) + "b")
    errors.append(PathError.control())
    texts.append("/a" + chr(0) + "b")
    errors.append(PathError.control())
    texts.append("/a" + chr(9) + "b")
    errors.append(PathError.control())
    texts.append("/a" + chr(27) + "[0mb")
    errors.append(PathError.control())
    texts.append("/a" + chr(127) + "b")
    errors.append(PathError.control())
    texts.append("/var/folders/ab")
    errors.append(PathError.linked("var"))
    texts.append("/tmp/work")
    errors.append(PathError.linked("tmp"))
    texts.append("/etc/hosts")
    errors.append(PathError.linked("etc"))
    for i in range(len(texts)):
        assert_true(_refusal(texts[i]) == errors[i], texts[i])
    var long = "/" + _rep("a", MAX_PATH_BYTES)
    assert_true(_refusal(long) == PathError.too_long())


def test_a_path_that_is_not_utf8_is_refused() raises:
    var bytes = List[UInt8]()
    for b in String("/Volumes/a").as_bytes():
        bytes.append(b)
    bytes.append(0xFF)
    bytes.append(UInt8(ord("b")))
    var refused = False
    try:
        _ = AbsPath.from_bytes(bytes)
    except e:
        refused = e == PathError.not_utf8()
    assert_true(refused)


def test_the_longest_path_and_non_ascii_text_are_accepted() raises:
    var longest = "/" + _rep("a", MAX_PATH_BYTES - 1)
    assert_equal(AbsPath.parse(longest).as_str(), longest)
    var accented = AbsPath.parse("/Volumes/w\u00f6rk/\u00fcber")
    assert_equal(accented.as_str(), "/Volumes/w\u00f6rk/\u00fcber")
    var text = String("/private/var/folders/ab")
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    assert_equal(AbsPath.from_bytes(bytes).as_str(), "/private/var/folders/ab")


def test_every_error_says_what_is_wrong() raises:
    assert_equal(String(PathError.not_utf8()), "path is not valid UTF-8")
    assert_equal(String(PathError.too_long()), "path is too long")
    assert_equal(String(PathError.not_absolute()), "path is not absolute")
    assert_equal(String(PathError.control()), "path contains a control character")
    assert_equal(String(PathError.root()), "path is the root directory")
    assert_equal(String(PathError.not_normal()), "path is not in normal form")
    assert_equal(
        String(PathError.linked("var")),
        "path starts with /var, a symbolic link; use the canonical /private spelling",
    )
    assert_equal(String(PortsError.Empty), "no ports listed")
    assert_equal(String(PortsError.Zero), "port 0 listed")
    assert_equal(String(PortsError.TooMany), "too many ports listed")


def test_port_lists_that_are_empty_zero_or_too_long_are_refused() raises:
    var none = List[UInt16]()
    assert_true(_ports_refusal(none) == PortsError.Empty)
    var zero = List[UInt16]()
    zero.append(80)
    zero.append(0)
    assert_true(_ports_refusal(zero) == PortsError.Zero)
    var many = List[UInt16]()
    for i in range(1, MAX_PORTS + 2):
        many.append(UInt16(i))
    assert_true(_ports_refusal(many) == PortsError.TooMany)
    var at_bound = List[UInt16]()
    for i in range(1, MAX_PORTS + 1):
        at_bound.append(UInt16(i))
    assert_equal(len(_ports(at_bound).list()), MAX_PORTS)


def test_a_port_list_keeps_each_port_once_lowest_first() raises:
    var given = List[UInt16]()
    given.append(9000)
    given.append(80)
    given.append(9000)
    given.append(443)
    var ports = _ports(given).list()
    assert_equal(len(ports), 3)
    assert_equal(ports[0], UInt16(80))
    assert_equal(ports[1], UInt16(443))
    assert_equal(ports[2], UInt16(9000))


def test_a_child_is_one_more_normal_component() raises:
    var base = AbsPath.parse("/Volumes/work/run")
    assert_equal(base.child("stub.c").as_str(), "/Volumes/work/run/stub.c")
    var names = List[String]()
    var errors = List[PathError]()
    names.append("")
    errors.append(PathError.not_normal())
    names.append(".")
    errors.append(PathError.not_normal())
    names.append("..")
    errors.append(PathError.not_normal())
    names.append("a/b")
    errors.append(PathError.not_normal())
    names.append("/etc")
    errors.append(PathError.not_normal())
    names.append("a" + chr(10) + "b")
    errors.append(PathError.control())
    for i in range(len(names)):
        var got = PathError.root()
        try:
            _ = base.child(names[i])
        except e:
            got = e^
        assert_true(got == errors[i], names[i])


def test_under_is_by_whole_components() raises:
    var dir = AbsPath.parse("/Volumes/work/store")
    assert_true(dir.starts_with(dir))
    assert_true(AbsPath.parse("/Volumes/work/store/v1/x").starts_with(dir))
    assert_false(AbsPath.parse("/Volumes/work/store2/x").starts_with(dir))
    assert_false(AbsPath.parse("/Volumes/work").starts_with(dir))


def test_a_control_character_of_the_c1_block_is_refused() raises:
    # U+0085 is two bytes, C2 85: a control character that is not ASCII.
    assert_true(_refusal("/a\u0085b") == PathError.control())
    assert_true(_refusal("/a\u009fb") == PathError.control())
    # U+00A0 is the first character after the block, and an ordinary one.
    assert_equal(AbsPath.parse("/a\u00a0b").as_str(), "/a\u00a0b")


def test_a_path_is_ordered_by_its_bytes() raises:
    var a = AbsPath.parse("/Library/Keychains/System.keychain")
    var b = AbsPath.parse("/Volumes/work/state")
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_true(a != b)
    assert_true(a == AbsPath.parse("/Library/Keychains/System.keychain"))
    assert_false(b < a)
    assert_equal(String(a), "/Library/Keychains/System.keychain")


def test_a_ports_error_is_a_value() raises:
    assert_true(PortsError.Empty != PortsError.Zero)
    assert_true(PortsError.Zero != PortsError.TooMany)
    var one = List[UInt16]()
    one.append(443)
    var other = List[UInt16]()
    other.append(443)
    other.append(80)
    assert_true(_ports(one) == _ports(one))
    assert_true(_ports(one) != _ports(other))


def main() raises:
    test_paths_that_are_not_plain_absolute_normal_text_are_refused()
    test_a_path_that_is_not_utf8_is_refused()
    test_the_longest_path_and_non_ascii_text_are_accepted()
    test_every_error_says_what_is_wrong()
    test_port_lists_that_are_empty_zero_or_too_long_are_refused()
    test_a_port_list_keeps_each_port_once_lowest_first()
    test_a_child_is_one_more_normal_component()
    test_under_is_by_whole_components()
    test_a_control_character_of_the_c1_block_is_refused()
    test_a_path_is_ordered_by_its_bytes()
    test_a_ports_error_is_a_value()
    print("test_path: PASS")
