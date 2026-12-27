# =============================================================================
# test_command_line.mojo: the words of a supervisor's command line, and the lease
# the fourth of them names.
#
# Ports these tests of crates/js-supervise/src/tests.rs, in their order:
#   the_words_of_a_command_line_are_read_from_a_macos_argument_area and
#   a_lease_is_the_fourth_word_of_a_command_line.
#
# `split_nul` (the Rust `cmdline.split(|byte| *byte == 0)` of linux.rs) has a
# test of its own here. The argument area is built by the test, so both run on
# every platform; the count is written little-endian, as the package reads it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_supervise import arguments, names_lease, no_argument_area, split_nul, IdentityError


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _area(count: Int, path: String, pad: Int, words: List[String]) -> List[UInt8]:
    """A `KERN_PROCARGS2` area: the count, the path, `pad` NUL bytes after the
    path's own, then `words` each ended by a NUL."""
    var area = List[UInt8]()
    for i in range(4):
        area.append(UInt8((count >> (8 * i)) & 0xFF))
    area.extend(Span(path.as_bytes()))
    for _ in range(pad + 1):
        area.append(0)
    for word in words:
        area.extend(Span(word.as_bytes()))
        area.append(0)
    return area^


def _words_of(area: List[UInt8]) -> Optional[List[String]]:
    """The words `arguments` reads from `area`, as text."""
    var found = arguments(Span(area))
    if not found:
        return None
    var out = List[String]()
    for word in found.value():
        out.append(String(unsafe_from_utf8=Span(word)))
    return Optional[List[String]](out^)


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def test_the_words_of_a_command_line_are_read_from_a_macos_argument_area() raises:
    """The command line is the count's words after the path and its padding, and
    not the environment after them; a count larger than the words there yields
    what is there; a count of 0 yields none. An area too short for the count,
    one whose path has no end, and a negative count are refused."""
    var line = _strings("js-agent", "__supervise-run", "/usr/bin/crun", "/lease", "name")
    var area = _area(5, "/usr/local/bin/js-agent", 3, line)
    var environment = "HOME=/var/root" + chr(0) + "PATH=/usr/bin" + chr(0)
    area.extend(Span(environment.as_bytes()))
    var read = _words_of(area)
    assert_true(Bool(read))
    assert_true(read.value() == line)

    assert_true(_words_of(_area(0, "/bin/sh", 0, _strings("sh"))).value() == List[String]())
    assert_true(
        _words_of(_area(4, "/bin/sh", 0, _strings("sh", "-c"))).value() == _strings("sh", "-c", "")
    )
    assert_true(_words_of(_area(2, "/bin/sh", 0, List[String]())).value() == _strings(""))
    var short = List[UInt8]()
    short.append(1)
    short.append(0)
    short.append(0)
    assert_false(Bool(_words_of(short)))
    var no_end = _area(1, "/bin/sh", 0, List[String]())
    assert_false(Bool(_words_of(List[UInt8](no_end[0:11]))))
    assert_false(Bool(_words_of(_area(-1, "/bin/sh", 0, _strings("sh")))))
    assert_false(Bool(_words_of(List[UInt8]())))
    print("  test_the_words_of_a_command_line_are_read_from_a_macos_argument_area: PASS")


def _named(line: List[String], lease: String) -> Bool:
    var words = List[List[UInt8]]()
    for word in line:
        words.append(_bytes(word))
    return names_lease(words, lease)


def test_a_lease_is_the_fourth_word_of_a_command_line() raises:
    """The same path as the fourth word names the lease; the path as another
    word, another path, a path with a slash more and a line of three words do
    not."""
    var lease = "/state/lease-1"
    assert_true(_named(_strings("agent", "mode", "crun", "/state/lease-1", "x"), lease))
    assert_true(_named(_strings("agent", "mode", "crun", "/state/lease-1"), lease))
    assert_false(_named(_strings("agent", "mode", "/state/lease-1", "crun"), lease))
    assert_false(_named(_strings("agent", "mode", "crun", "/state/lease-2"), lease))
    assert_false(_named(_strings("agent", "mode", "crun", "/state/lease-1/"), lease))
    assert_false(_named(_strings("agent", "mode", "crun"), lease))
    assert_false(_named(List[String](), lease))
    print("  test_a_lease_is_the_fourth_word_of_a_command_line: PASS")


def test_a_command_line_is_split_at_its_nul_bytes() raises:
    """There is one piece more than there are NUL bytes: an empty piece after a
    final NUL, an empty piece between two, and the whole bytes when there is
    none."""
    var joined = "a" + chr(0) + "bc" + chr(0) + chr(0) + "d" + chr(0)
    var pieces = split_nul(Span(_bytes(joined)))
    assert_equal(len(pieces), 5)
    assert_true(pieces[0] == _bytes("a"))
    assert_true(pieces[1] == _bytes("bc"))
    assert_true(pieces[2] == List[UInt8]())
    assert_true(pieces[3] == _bytes("d"))
    assert_true(pieces[4] == List[UInt8]())
    var whole = split_nul(Span(_bytes("none")))
    assert_equal(len(whole), 1)
    assert_true(whole[0] == _bytes("none"))
    var empty = split_nul(Span(List[UInt8]()))
    assert_equal(len(empty), 1)
    assert_equal(len(empty[0]), 0)
    print("  test_a_command_line_is_split_at_its_nul_bytes: PASS")


def test_macos_says_why_it_cannot_read_a_command_line() raises:
    """The refusal `supervises` gives on macOS, where komira has no call that
    reads the argument area, names the process and the missing call in full."""
    assert_equal(
        String(no_argument_area(UInt32(42))),
        "process 42: the command line cannot be read on macOS: komira's macos_sys has no sysctl(KERN_PROCARGS2) call",
    )
    assert_true(no_argument_area(UInt32(1)) == no_argument_area(UInt32(1)))
    assert_false(no_argument_area(UInt32(1)) == no_argument_area(UInt32(2)))
    assert_false(no_argument_area(UInt32(1)) == IdentityError(UInt32(1), "other"))
    print("  test_macos_says_why_it_cannot_read_a_command_line: PASS")


def main() raises:
    test_the_words_of_a_command_line_are_read_from_a_macos_argument_area()
    test_a_lease_is_the_fourth_word_of_a_command_line()
    test_a_command_line_is_split_at_its_nul_bytes()
    test_macos_says_why_it_cannot_read_a_command_line()
    print("test_command_line: PASS")
