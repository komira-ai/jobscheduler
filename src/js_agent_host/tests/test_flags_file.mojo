# =============================================================================
# test_flags_file.mojo: `--flags-file` (js_agent_host.flags_file).
#
# Ports crates/js-agent/tests/agent/flags_file.rs: the pair or the attached
# word replaced in place by the words of the file, the line rule of `words`,
# the flag twice or without a path, each rule on the facts of the file with
# its exact text, the owner rule (root and the agent's user accepted, another
# user refused), the cap inclusive, and the system reader on real files in a
# scratch directory. The facts of a file come from `js_agent_host.fake`'s
# FakeFiles, so no real file is needed for the rules.
#
# Catches: an expansion that appends the words or drops what followed the
# flag, the program name read as a flag, a second flag read before it is
# refused, a file of another user trusted (or root refused), a mode bit of
# group or others missed, the order of the checks changed so a text names
# another cause, a cap off by one, a CRLF, blank or comment line turned into
# a word, a nested flags file allowed, and a system reader that does not
# follow a link, reads past the cap or reads a directory.
# =============================================================================

from std.ffi import external_call
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.process_calls import geteuid

from js_agent_host.fake import FakeFiles
from js_agent_host.flags_file import (
    FLAG,
    MAX_BYTES,
    FlagsFileError,
    FlagsFileErrorKind,
    expand,
    expand_with,
    read_system,
    words,
)
from js_agent_host.seams import FileFacts

comptime AT = "/etc/js-agent/flags"
comptime HEAD = "--flags-file /etc/js-agent/flags: "


def _symlink(target: String, link: String) raises:
    """Make `link` a symbolic link to `target`."""
    var t = target
    var l = link
    # SAFETY: `t` and `l` own NUL-terminated paths that outlive this
    # synchronous call; symlink reads both and keeps no pointer.
    var rc = external_call["symlink", Int32](
        t.as_c_string_slice().unsafe_ptr(), l.as_c_string_slice().unsafe_ptr()
    )
    if rc != 0:
        raise Error("test: symlink failed for '" + link + "'")


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _filled(byte: Int, n: Int) -> List[UInt8]:
    """`n` bytes of the value `byte`."""
    var out = List[UInt8]()
    for _ in range(n):
        out.append(UInt8(byte))
    return out^


def _facts(text: String) -> FileFacts:
    """A file as the reader seam gives it: regular, mode 0644, owned by user
    1000."""
    return FileFacts(True, 0o644, UInt32(1000), _bytes(text))


def _with(path: String, text: String) -> FakeFiles:
    """The files with `path` holding `text`, as `_facts` says."""
    return FakeFiles().with_facts(path, _facts(text))


def _show(items: List[String]) -> String:
    """The words as `<a>|<b>`, so one equality shows every word and its place."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += "<" + items[i] + ">"
    return out^


def _args(*items: String) -> List[String]:
    """The words `items` as a command line."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _expanded(args: List[String], files: FakeFiles) raises -> String:
    """The words `args` expand to as euid 1000, shown by `_show`."""
    return _show(expand_with(args, UInt32(1000), files))


def _error(args: List[String], euid: UInt32, files: FakeFiles) -> Optional[FlagsFileError]:
    """The refusal of the expansion, or nothing."""
    try:
        _ = expand_with(args, euid, files)
    except e:
        return Optional[FlagsFileError](e^)
    return None


def _refused(args: List[String], files: FakeFiles) -> String:
    """The text of the refusal of the expansion as euid 1000; `accepted` when
    there is none."""
    var e = _error(args, UInt32(1000), files)
    if e:
        return e.value().message.copy()
    return String("accepted")


def _is(args: List[String], files: FakeFiles, kind: FlagsFileErrorKind) -> Bool:
    """Whether the expansion is refused with the kind `kind` as euid 1000."""
    var e = _error(args, UInt32(1000), files)
    if not e:
        return False
    return e.value().kind == kind


def _words_refusal(text: String) -> String:
    """The text of the refusal of `words` of `text`; `accepted` when none."""
    try:
        _ = words(text)
    except e:
        return e.message.copy()
    return String("accepted")


def _words_is(text: String, kind: FlagsFileErrorKind) -> Bool:
    """Whether `words` of `text` is refused with the kind `kind`."""
    try:
        _ = words(text)
    except e:
        return e.kind == kind
    return False


def _chmod(path: String, mode: Int) raises:
    """Give `path` exactly `mode`."""
    var p = path
    # SAFETY: `p` owns the NUL-terminated path and outlives this synchronous
    # call; chmod reads it and keeps no pointer.
    var rc = external_call["chmod", Int32](
        p.as_c_string_slice().unsafe_ptr(), Int32(mode)
    )
    if rc != 0:
        raise Error("test: chmod failed for '" + path + "'")


def _scratch() raises -> String:
    """A new private directory, as its real path."""
    var dir = realpath(mkdtemp())
    _chmod(dir, 0o700)
    return dir^


def _write(dir: String, name: String, text: String, mode: Int) raises -> String:
    """The file `name` in `dir` holding `text` at `mode`."""
    var path = dir + "/" + name
    with open(path, "w") as f:
        f.write(text)
    _chmod(path, mode)
    return path^


# ---- the expansion --------------------------------------------------------------


def test_the_pair_is_replaced_by_the_words_of_the_file_in_place() raises:
    """`--flags-file /f` between `--a` and `--z=1` becomes the file's words
    there, so what follows the pair is read after them and the program name
    stays first.

    Catches: an expansion that appends the words or drops what followed."""
    var files = _with("/f", "--server=https://leases.example:7300\n--pool\n")
    assert_equal(
        _expanded(_args("js-agent", "--a", "--flags-file", "/f", "--z=1"), files),
        "<js-agent>|<--a>|<--server=https://leases.example:7300>|<--pool>|<--z=1>",
    )


def test_the_attached_spelling_is_replaced_too() raises:
    """`--flags-file=/f` is replaced by the file's words as the pair is, and a
    file of no words leaves the rest.

    Catches: a flag that works as a pair and not attached."""
    assert_equal(
        _expanded(_args("js-agent", "--flags-file=/f", "--x"), _with("/f", "--pool=a")),
        "<js-agent>|<--pool=a>|<--x>",
    )
    assert_equal(
        _expanded(_args("js-agent", "--flags-file=/f"), _with("/f", "")),
        "<js-agent>",
    )


def test_arguments_without_the_flag_are_unchanged_and_read_nothing() raises:
    """A command line with no flags file passes through, a flag that only
    starts with the name is another flag, and an empty list is fine; no file is
    asked for (the files are empty and would fail).

    Catches: a prefix match that takes `--flags-filex` for the flag."""
    assert_equal(
        _expanded(_args("js-agent", "--flags-filex", "--pool=a", "x"), FakeFiles()),
        "<js-agent>|<--flags-filex>|<--pool=a>|<x>",
    )
    assert_equal(_expanded(List[String](), FakeFiles()), "")
    assert_equal(_expanded(_args("js-agent"), FakeFiles()), "<js-agent>")


def test_the_program_name_is_never_read_as_the_flag() raises:
    """A first word of `--flags-file` is the program name: it stays, and what
    follows is read as an argument.

    Catches: a scan that starts at word 0."""
    assert_equal(
        _expanded(_args("--flags-file", "--pool=a"), FakeFiles()),
        "<--flags-file>|<--pool=a>",
    )


def test_the_word_after_the_flag_is_its_path_whatever_it_looks_like() raises:
    """In the pair the next word is the path even when it is `--flags-file` or
    starts with dashes: the path is read as given.

    Catches: a path that is taken for another flag."""
    assert_equal(
        _refused(_args("p", "--flags-file", "--flags-file"), FakeFiles()),
        "--flags-file --flags-file: cannot be read: No such file or directory (os error 2)",
    )
    assert_equal(
        _expanded(_args("p", "--flags-file", "--odd"), _with("--odd", "--pool=a")),
        "<p>|<--pool=a>",
    )


def test_an_empty_attached_path_is_read_as_the_empty_path() raises:
    """`--flags-file=` names the path `""`, which cannot be read.

    Catches: an empty path skipped as if no flag were given."""
    assert_equal(
        _refused(_args("p", "--flags-file="), FakeFiles()),
        "--flags-file : cannot be read: No such file or directory (os error 2)",
    )


def test_the_flag_names_are_constants() raises:
    """The flag is `--flags-file` and a file may hold 65536 bytes.

    Catches: a changed name or cap that is not noticed by the texts."""
    assert_equal(String(FLAG), "--flags-file")
    assert_equal(Int(MAX_BYTES), 65536)


# ---- words ----------------------------------------------------------------------


def test_words_trims_and_skips_blank_and_comment_lines() raises:
    """Whitespace is trimmed, and empty lines, white-space-only lines and
    comment lines are skipped; a CRLF line gives its word without the `\\r`.

    Catches: a `\\r` kept in a word, a blank line taken as a flag, a comment
    taken as a flag."""
    var got = words("# the server\n  --server=https://x.example  \n\n\t\n   # more\n--pool=p\r\n")
    assert_equal(_show(got), "<--server=https://x.example>|<--pool=p>")
    assert_equal(len(words("")), 0)
    assert_equal(len(words("\n\n  \r\n\t\n")), 0)
    assert_equal(len(words("# only a comment")), 0)


def test_a_comment_hides_a_nested_flags_file_and_a_bad_line() raises:
    """A `#` line is skipped whatever follows the `#`, even `--flags-file`.

    Catches: the nested check run before the comment check."""
    assert_equal(len(words("# --flags-file=/x\n#nonsense\n")), 0)
    assert_equal(_show(words("  # --flags-file\n--a")), "<--a>")


def test_a_comment_mark_inside_a_line_is_part_of_the_word() raises:
    """Only a line that starts with `#` is a comment: `--a=#b` is kept whole.

    Catches: a comment cut from the middle of a line."""
    assert_equal(_show(words("--a=#b # not a comment\n")), "<--a=#b # not a comment>")


def test_words_refuses_a_line_that_does_not_start_with_two_dashes() raises:
    """A line that is not a flag is refused with its number: `server` on line
    2, `-s` on line 1, a bare `--` on line 1, and `x` on line 3 after blank and
    comment lines.

    Catches: a wrong line number, a one-dash line taken as a flag, a bare `--`
    taken as a flag (it would end the flags for the parser)."""
    assert_equal(_words_refusal("--a\nserver\n"), "line 2: not a flag (every line must start with --)")
    assert_equal(_words_refusal("-s\n"), "line 1: not a flag (every line must start with --)")
    assert_equal(_words_refusal("--\n"), "line 1: not a flag (every line must start with --)")
    assert_equal(_words_refusal("\n# c\nx"), "line 3: not a flag (every line must start with --)")
    assert_equal(_words_refusal("a"), "line 1: not a flag (every line must start with --)")
    assert_true(_words_is("a", FlagsFileErrorKind.NOT_A_FLAG))
    assert_true(_words_is("--\n", FlagsFileErrorKind.NOT_A_FLAG))


def test_a_line_of_three_bytes_with_two_dashes_is_a_flag() raises:
    """`---`, `--a` and `--=` are three bytes starting with `--` and are kept;
    `--` is two and is not; `- -` is not.

    Catches: the length bound of the bare `--` off by one."""
    assert_equal(_show(words("--a\n---\n--=\n")), "<--a>|<--->|<--=>")
    assert_equal(_words_refusal("--"), "line 1: not a flag (every line must start with --)")
    assert_equal(_words_refusal("- -"), "line 1: not a flag (every line must start with --)")


def test_a_trimmed_line_is_judged_not_the_raw_one() raises:
    """Indented `--a` is a flag and indented `x` is not; a whitespace-led `--`
    is a bare `--`.

    Catches: a rule applied before the trim."""
    assert_equal(_show(words("   --a  \n")), "<--a>")
    assert_equal(_words_refusal("  x  "), "line 1: not a flag (every line must start with --)")
    assert_equal(_words_refusal(" -- "), "line 1: not a flag (every line must start with --)")


def test_words_refuses_a_nested_flags_file() raises:
    """A line that is `--flags-file` or starts with `--flags-file=` is refused
    with its number, in either spelling, after indenting or an earlier flag,
    and for an empty attached path; a flag that only starts with the name is
    another flag.

    Catches: a nested flags file allowed, and a longer flag name refused."""
    var nested = "line 1: --flags-file may not appear in a flags file"
    assert_equal(_words_refusal("--flags-file\n"), nested)
    assert_equal(_words_refusal("--flags-file=/x\n"), nested)
    assert_equal(_words_refusal("--flags-file=\n"), nested)
    assert_equal(_words_refusal("  --flags-file=/x  "), nested)
    assert_equal(
        _words_refusal("--a\n  --flags-file=/x"),
        "line 2: --flags-file may not appear in a flags file",
    )
    assert_equal(
        _words_refusal("--a\n--flags-file"),
        "line 2: --flags-file may not appear in a flags file",
    )
    assert_true(_words_is("--flags-file\n", FlagsFileErrorKind.NESTED))
    assert_equal(_show(words("--flags-files=1\n")), "<--flags-files=1>")
    assert_equal(_show(words("--flags-file-x\n")), "<--flags-file-x>")


def test_the_first_bad_line_is_the_one_named() raises:
    """A nested flags file on line 2 and a non-flag on line 3 name line 2;
    the reverse names line 2 and says it is not a flag.

    Catches: a scan that reports the last bad line or the wrong rule first."""
    assert_equal(
        _words_refusal("--a\n--flags-file\nx\n"),
        "line 2: --flags-file may not appear in a flags file",
    )
    assert_equal(
        _words_refusal("--a\nx\n--flags-file\n"),
        "line 2: not a flag (every line must start with --)",
    )


# ---- the flag twice or without a path ---------------------------------------------


def test_the_flag_twice_in_any_spelling_is_refused() raises:
    """The flag twice as pairs, attached, or one of each is refused as given
    more than once; the second file is not read (only `/a` is listed).

    Catches: a second flags file read, or accepted."""
    var once = _with("/a", "--pool=a")
    var again = "--flags-file: given more than once"
    assert_equal(_refused(_args("p", "--flags-file", "/a", "--flags-file", "/b"), once), again)
    assert_equal(_refused(_args("p", "--flags-file=/a", "--flags-file=/b"), once), again)
    assert_equal(_refused(_args("p", "--flags-file", "/a", "--flags-file=/b"), once), again)
    assert_equal(_refused(_args("p", "--flags-file=/a", "--flags-file", "/b"), once), again)
    assert_true(_is(_args("p", "--flags-file=/a", "--flags-file=/b"), once, FlagsFileErrorKind.REPEATED))


def test_a_second_flag_with_no_path_is_a_missing_path() raises:
    """The second flag as the last word is refused as needing a path (the
    path is looked for before the repeat is known).

    Catches: the two refusals swapped."""
    var once = _with("/a", "--pool=a")
    assert_equal(
        _refused(_args("p", "--flags-file", "/a", "--flags-file"), once),
        "--flags-file: needs a path",
    )


def test_the_first_file_is_judged_before_the_repeat() raises:
    """A bad first file is refused as itself, before the second flag is seen.

    Catches: a repeat check run before the first file is read."""
    var bad = FakeFiles().with_facts("/a", FileFacts(True, 0o666, UInt32(1000), _bytes("--a")))
    assert_equal(
        _refused(_args("p", "--flags-file=/a", "--flags-file=/b"), bad),
        "--flags-file /a: writable by group or others (mode 0666)",
    )


def test_a_flag_without_its_path_is_refused() raises:
    """`--flags-file` as the last word needs a path.

    Catches: a missing path that reads the next-to-last word or panics."""
    var once = _with("/a", "--pool=a")
    assert_equal(_refused(_args("p", "--flags-file"), once), "--flags-file: needs a path")
    assert_true(_is(_args("p", "--flags-file"), once, FlagsFileErrorKind.MISSING_PATH))
    assert_equal(
        _refused(_args("p", "--a", "--flags-file"), once),
        "--flags-file: needs a path",
    )


# ---- the rules on the facts of the file --------------------------------------------


def _changed(regular: Bool, mode: Int, uid: Int, bytes: List[UInt8]) -> FakeFiles:
    """The files with `AT` of these facts."""
    return FakeFiles().with_facts(AT, FileFacts(regular, mode, UInt32(uid), bytes.copy()))


def _flags_args() -> List[String]:
    """The command line that names `AT`."""
    return _args("p", "--flags-file", AT)


def test_an_unreadable_file_is_refused_with_the_reason() raises:
    """A path the reader cannot give is refused with the reader's own words,
    and the kind is UNREADABLE.

    Catches: a read failure that is not named, or loses its reason."""
    assert_equal(
        _refused(_flags_args(), FakeFiles()),
        HEAD + "cannot be read: No such file or directory (os error 2)",
    )
    assert_true(_is(_flags_args(), FakeFiles(), FlagsFileErrorKind.UNREADABLE))
    var e = _error(_args("p", "--flags-file=/f"), UInt32(0), FakeFiles())
    assert_true(e.value().kind == FlagsFileErrorKind.UNREADABLE)


def test_a_file_that_is_not_regular_is_refused() raises:
    """A directory or a pipe, whatever its mode, is refused as not a regular
    file.

    Catches: a non-regular file read."""
    assert_equal(
        _refused(_flags_args(), _changed(False, 0o644, 1000, _bytes("--pool=a"))),
        HEAD + "not a regular file",
    )
    assert_true(_is(_flags_args(), _changed(False, 0o644, 1000, _bytes("--a")), FlagsFileErrorKind.NOT_REGULAR))


def test_a_file_group_or_others_can_write_is_refused_with_its_mode() raises:
    """Modes 0664, 0602, 0666, 0620 and 0702 are refused naming the mode in four
    octal digits; 0640, 0604, 0600, 0400 and 0744 are accepted.

    Catches: one write bit missed, and a mode printed without its padding."""
    for mode in [0o664, 0o602, 0o666, 0o620, 0o022, 0o4664]:
        assert_equal(
            _refused(_flags_args(), _changed(True, mode, 1000, _bytes("--a"))),
            HEAD + "writable by group or others (mode " + _octal4(mode) + ")",
            _octal4(mode),
        )
    for mode in [0o640, 0o604, 0o600, 0o400, 0o744, 0o4700, 0o000]:
        assert_equal(
            _refused(_flags_args(), _changed(True, mode, 1000, _bytes("--a"))),
            "accepted",
            _octal4(mode),
        )
    assert_true(_is(_flags_args(), _changed(True, 0o664, 1000, _bytes("--a")), FlagsFileErrorKind.WRITABLE))


def _octal4(mode: Int) -> String:
    """`mode` as octal of at least four digits."""
    var out = String()
    var m = mode
    if m == 0:
        out = String("0")
    while m > 0:
        out = String(m % 8) + out
        m //= 8
    while out.byte_length() < 4:
        out = "0" + out
    return out^


def test_a_file_owned_by_another_user_is_refused() raises:
    """A file of uid 4242 read by euid 1000 is refused naming the uid; the
    kind is OWNER.

    Catches: an owner check missing, so another user's file is trusted."""
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 4242, _bytes("--pool=a"))),
        HEAD + "owned by user 4242, not by the user running the agent or root",
    )
    assert_true(_is(_flags_args(), _changed(True, 0o600, 4242, _bytes("--a")), FlagsFileErrorKind.OWNER))
    # One user off the agent's own, either side, is another user.
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 1001, _bytes("--a"))),
        HEAD + "owned by user 1001, not by the user running the agent or root",
    )
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 999, _bytes("--a"))),
        HEAD + "owned by user 999, not by the user running the agent or root",
    )


def test_root_and_the_agents_user_are_accepted_as_owners() raises:
    """A file of root (mode 0644), of the agent's user (0600 and 0400) is
    accepted; as euid 0 a file of uid 1000 is another user's.

    Catches: root refused, or the agent's own file refused, or an agent run as
    root trusting every user."""
    var uids: List[Int] = [0, 1000, 1000]
    var modes: List[Int] = [0o644, 0o600, 0o400]
    for i in range(len(uids)):
        assert_equal(
            _expanded(_flags_args(), _changed(True, modes[i], uids[i], _bytes("--a"))),
            "<p>|<--a>",
        )
    var as_root = _error(_flags_args(), UInt32(0), _changed(True, 0o600, 1000, _bytes("--a")))
    assert_equal(
        as_root.value().message,
        HEAD + "owned by user 1000, not by the user running the agent or root",
    )
    var root_ok = _error(_flags_args(), UInt32(0), _changed(True, 0o600, 0, _bytes("--a")))
    assert_false(Bool(root_ok))


def test_the_size_cap_is_inclusive() raises:
    """A file of exactly 65536 bytes is accepted (of comment lines: no
    words), one more is refused with `larger than 65536 bytes`.

    Catches: a cap off by one in either direction."""
    assert_equal(
        _expanded(_flags_args(), _changed(True, 0o600, 0, _filled(35, 65536))),
        "<p>",
    )
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 0, _filled(35, 65537))),
        HEAD + "larger than 65536 bytes",
    )
    assert_true(_is(_flags_args(), _changed(True, 0o600, 0, _filled(35, 65537)), FlagsFileErrorKind.TOO_LARGE))


def test_a_file_that_is_not_utf8_is_refused() raises:
    """Bytes `--` then 0xFF are refused as not UTF-8 text; a cut multibyte
    sequence is too.

    Catches: bytes turned into text without a check."""
    var bad = List[UInt8]()
    bad.append(UInt8(45))
    bad.append(UInt8(45))
    bad.append(UInt8(0xFF))
    assert_equal(_refused(_flags_args(), _changed(True, 0o600, 1000, bad)), HEAD + "not UTF-8 text")
    var cut = _bytes("--a=")
    cut.append(UInt8(0xE2))
    cut.append(UInt8(0x82))
    assert_equal(_refused(_flags_args(), _changed(True, 0o600, 1000, cut)), HEAD + "not UTF-8 text")
    assert_true(_is(_flags_args(), _changed(True, 0o600, 1000, bad), FlagsFileErrorKind.NOT_UTF8))


def test_a_bad_line_is_refused_with_the_file_and_the_line() raises:
    """A line that is not a flag, or a nested flags file, is refused after the
    file's name, with the line number; the kind is LINE and `line_kind` keeps
    the inner kind.

    Catches: a line error that does not name the file."""
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 1000, _bytes("--a\nb"))),
        HEAD + "line 2: not a flag (every line must start with --)",
    )
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 1000, _bytes("--flags-file=/x"))),
        HEAD + "line 1: --flags-file may not appear in a flags file",
    )
    var e = _error(_flags_args(), UInt32(1000), _changed(True, 0o600, 1000, _bytes("--a\nb")))
    assert_true(e.value().kind == FlagsFileErrorKind.LINE)
    assert_true(e.value().line_kind == FlagsFileErrorKind.NOT_A_FLAG)
    var n = _error(_flags_args(), UInt32(1000), _changed(True, 0o600, 1000, _bytes("--flags-file")))
    assert_true(n.value().line_kind == FlagsFileErrorKind.NESTED)


def test_the_checks_run_in_rust_order() raises:
    """A file that breaks several rules is refused by the first of: not
    regular, writable, owner, size, UTF-8, line.

    Catches: checks reordered, so a text names another cause than the first."""
    var big_bad = _filled(0xFF, 65537)
    assert_equal(
        _refused(_flags_args(), _changed(False, 0o666, 4242, big_bad)),
        HEAD + "not a regular file",
    )
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o666, 4242, big_bad)),
        HEAD + "writable by group or others (mode 0666)",
    )
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 4242, big_bad)),
        HEAD + "owned by user 4242, not by the user running the agent or root",
    )
    assert_equal(
        _refused(_flags_args(), _changed(True, 0o600, 1000, big_bad)),
        HEAD + "larger than 65536 bytes",
    )
    var odd = _bytes("x\n")
    odd.append(UInt8(0xFF))
    assert_equal(_refused(_flags_args(), _changed(True, 0o600, 1000, odd)), HEAD + "not UTF-8 text")


def test_a_crlf_file_gives_clean_words() raises:
    """A file with CRLF line ends, a comment, blank lines and indent gives
    the words with no `\\r`, in file order.

    Catches: a `\\r` left on the words, which clap then reads as part of a
    value."""
    var files = _with("/f", "# host\r\n--server=https://s:1\r\n\r\n  --pool=p  \r\n")
    assert_equal(
        _expanded(_args("p", "--flags-file", "/f"), files),
        "<p>|<--server=https://s:1>|<--pool=p>",
    )


def test_a_file_of_one_line_without_a_newline_gives_its_word() raises:
    """The last line needs no newline.

    Catches: a last word dropped."""
    assert_equal(_expanded(_args("p", "--flags-file=/f"), _with("/f", "--pool=a")), "<p>|<--pool=a>")


def test_the_file_is_asked_for_by_the_path_given() raises:
    """The path read is the one on the command line, as written, so a file at
    another path is not found.

    Catches: a path rewritten before it is read."""
    var files = _with("/f/flags", "--pool=a")
    assert_equal(_expanded(_args("p", "--flags-file", "/f/flags"), files), "<p>|<--pool=a>")
    assert_equal(
        _refused(_args("p", "--flags-file", "/f/./flags"), files),
        "--flags-file /f/./flags: cannot be read: No such file or directory (os error 2)",
    )


# ---- the system reader ------------------------------------------------------------


def test_the_system_reader_reports_content_mode_and_owner_and_follows_a_link() raises:
    """A real file's content, mode and owner are reported, and a link gives the
    same facts as its target.

    Catches: a reader that reports a link as the file, or a wrong mode."""
    var dir = _scratch()
    var file = _write(dir, "flags", "--pool=a\n", 0o600)
    var got = read_system(file)
    assert_true(got.regular)
    assert_equal(got.mode, 0o600)
    assert_equal(String(unsafe_from_utf8=Span(got.bytes)), "--pool=a\n")
    assert_equal(got.uid, UInt32(Int(geteuid())))
    var link = dir + "/link"
    _symlink(file, link)
    var through = read_system(link)
    assert_true(through.regular)
    assert_equal(through.mode, 0o600)
    assert_equal(String(unsafe_from_utf8=Span(through.bytes)), "--pool=a\n")


def test_the_system_reader_keeps_only_the_mode_bits() raises:
    """The mode is the permission bits (`st_mode & 0o7777`): no file type bits
    (so a regular file of mode 0644 reads as 420, not 0o100644).

    Catches: a mode with the file type in it, which prints as five digits."""
    var dir = _scratch()
    var file = _write(dir, "m", "--a\n", 0o644)
    assert_equal(read_system(file).mode, 0o644)
    var setuid = _write(dir, "s", "--a\n", 0o4600)
    assert_equal(read_system(setuid).mode, 0o4600)


def test_the_system_reader_stops_one_byte_past_the_cap() raises:
    """A file longer than the cap gives the cap plus one bytes, no more; one of
    exactly the cap gives the cap.

    Catches: a reader that reads a file of any size into memory, or that stops
    at the cap and cannot tell a full file from a larger one."""
    var dir = _scratch()
    var big = _write(dir, "big", String(_text_of(35, Int(MAX_BYTES) + 10)), 0o600)
    assert_equal(len(read_system(big).bytes), Int(MAX_BYTES) + 1)
    var full = _write(dir, "full", String(_text_of(35, Int(MAX_BYTES))), 0o600)
    assert_equal(len(read_system(full).bytes), Int(MAX_BYTES))


def _text_of(byte: Int, n: Int) -> String:
    """The text of `n` bytes of the ASCII value `byte`."""
    var out = String()
    var chunk = String()
    for _ in range(100):
        chunk += chr(byte)
    for _ in range(n // 100):
        out += chunk
    for _ in range(n % 100):
        out += chr(byte)
    return out^


def test_the_system_reader_refuses_a_directory_and_a_missing_file() raises:
    """A directory is not regular and its content is not read; a missing file
    raises `ReadFailed` with a reason.

    Catches: a directory read as a file, or a missing file taken as empty."""
    var dir = _scratch()
    var seen = read_system(dir)
    assert_false(seen.regular)
    assert_equal(len(seen.bytes), 0)
    var failed = False
    try:
        _ = read_system(dir + "/missing")
    except e:
        failed = True
        assert_true(e.message.byte_length() > 0)
    assert_true(failed)


def test_expand_reads_the_system_file_and_applies_the_rules() raises:
    """`expand` reads a real file as the user running the test: a 0640 file
    gives its words, a 0664 file is refused with its mode, a directory is not a
    regular file.

    Catches: `expand` that does not use the system reader or the euid."""
    var dir = _scratch()
    var good = _write(dir, "good", "--pool=a\n", 0o640)
    assert_equal(_show(expand(_args("p", "--flags-file", good))), "<p>|<--pool=a>")
    var loose = _write(dir, "loose", "--pool=a\n", 0o664)
    var why = String()
    try:
        _ = expand(_args("p", "--flags-file", loose))
    except e:
        why = e.message.copy()
    assert_equal(why, "--flags-file " + loose + ": writable by group or others (mode 0664)")
    var why_dir = String()
    try:
        _ = expand(_args("p", "--flags-file=" + dir))
    except e:
        why_dir = e.message.copy()
    assert_equal(why_dir, "--flags-file " + dir + ": not a regular file")


def main() raises:
    test_the_pair_is_replaced_by_the_words_of_the_file_in_place()
    test_the_attached_spelling_is_replaced_too()
    test_arguments_without_the_flag_are_unchanged_and_read_nothing()
    test_the_program_name_is_never_read_as_the_flag()
    test_the_word_after_the_flag_is_its_path_whatever_it_looks_like()
    test_an_empty_attached_path_is_read_as_the_empty_path()
    test_the_flag_names_are_constants()
    test_words_trims_and_skips_blank_and_comment_lines()
    test_a_comment_hides_a_nested_flags_file_and_a_bad_line()
    test_a_comment_mark_inside_a_line_is_part_of_the_word()
    test_words_refuses_a_line_that_does_not_start_with_two_dashes()
    test_a_line_of_three_bytes_with_two_dashes_is_a_flag()
    test_a_trimmed_line_is_judged_not_the_raw_one()
    test_words_refuses_a_nested_flags_file()
    test_the_first_bad_line_is_the_one_named()
    test_the_flag_twice_in_any_spelling_is_refused()
    test_a_second_flag_with_no_path_is_a_missing_path()
    test_the_first_file_is_judged_before_the_repeat()
    test_a_flag_without_its_path_is_refused()
    test_an_unreadable_file_is_refused_with_the_reason()
    test_a_file_that_is_not_regular_is_refused()
    test_a_file_group_or_others_can_write_is_refused_with_its_mode()
    test_a_file_owned_by_another_user_is_refused()
    test_root_and_the_agents_user_are_accepted_as_owners()
    test_the_size_cap_is_inclusive()
    test_a_file_that_is_not_utf8_is_refused()
    test_a_bad_line_is_refused_with_the_file_and_the_line()
    test_the_checks_run_in_rust_order()
    test_a_crlf_file_gives_clean_words()
    test_a_file_of_one_line_without_a_newline_gives_its_word()
    test_the_file_is_asked_for_by_the_path_given()
    test_the_system_reader_reports_content_mode_and_owner_and_follows_a_link()
    test_the_system_reader_keeps_only_the_mode_bits()
    test_the_system_reader_stops_one_byte_past_the_cap()
    test_the_system_reader_refuses_a_directory_and_a_missing_file()
    test_expand_reads_the_system_file_and_applies_the_rules()
    print("test_flags_file: PASS")
