# =============================================================================
# test_cordon_page.mojo: the reference page of `js-agent cordon` (docs/runbooks/cordon-a-node.md) says
# what the verb does.
#
# The page is staged by `test_data` as pages/docs/runbooks/cordon-a-node.md in the directory the test runs in
# and read here. Every claim of it that the verb decides is read from the page and checked against the verb run on
# fakes (js_agent_admin.fake), so an edit of the page or of the verb that makes them differ fails: the output
# line forms of the table "What it prints" (each form on the page is a form the verb prints, and each form the verb
# prints is on the page), the exit statuses of the table after it (each is a status the verb ends with, with its
# meaning), the flags the page names (each is a flag of the verb, and each flag of the verb that is not hidden is on
# the page), the defaults and bounds it gives (the lease length of 300 s and at most 3600, the holder of 1 to 63
# characters of `[a-z0-9._-]`, the name made for a run, the read of the host every 5 seconds, a renewal every third of the
# lease), the flags it says may not be given beside `--flags-file`, the signals it names (which the help names too), and the
# command lines of its examples (which must not be usage errors).
#
# Catches: a line form on the page that the verb does not print, a line the verb prints that the page leaves out, a
# status renumbered, a flag removed from the verb and left on the page, a flag added to the verb and left off the
# page, a default or bound changed in one place, a flag that stopped conflicting with `--flags-file`, and an example
# command that the verb refuses.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_agent_host.seams import FileFacts

from js_agent_admin.cordon import EXIT_FAILED, EXIT_OK, EXIT_OTHER_HOLDER, EXIT_USAGE, default_holder_name
from js_agent_admin.cordon_args import help_text, hidden_flag_names, visible_flag_names
from js_agent_admin.cordon_hold import IDLE_POLL_MS
from js_agent_admin.fake import (
    EDIT_LAPSE,
    EDIT_OTHER_HOLDER,
    Effect,
    FakeLease,
    FakePace,
    KIND_CORDON,
    Machine,
    drive,
    linux_machine,
)
from js_agent_admin.own_host import LeaseError, MAX_CORDON_SECS

comptime PAGE = "pages/docs/runbooks/cordon-a-node.md"
comptime FLAGS = "/etc/js-agent/flags"
comptime FACTS = "/var/lib/hostkeeper/facts.json"


# ---- reading the page --------------------------------------------------------------------------------------------------


def _page() raises -> String:
    return Path(String(PAGE)).read_text()


def _flat(text: String) -> String:
    """`text` with every line break a space, so a sentence the page wraps reads as one."""
    return text.replace("\n", " ")


def _slice(text: String, a: Int, b: Int) -> String:
    return String(text[byte=a:b])


def _number_after(text: String, anchor: String) raises -> UInt64:
    """The whole number that follows the first `anchor` of `text`."""
    var at = text.find(anchor).or_else(-1)
    assert_true(at >= 0, "the page has no `" + anchor + "`")
    var bytes = text.as_bytes()
    var i = at + anchor.byte_length()
    var n: UInt64 = 0
    var seen = False
    while i < len(bytes) and bytes[i] >= UInt8(48) and bytes[i] <= UInt8(57):
        n = n * 10 + UInt64(Int(bytes[i]) - 48)
        seen = True
        i += 1
    assert_true(seen, "no number after `" + anchor + "`")
    return n


def _code_spans(text: String) -> List[String]:
    """The texts between backticks, in order."""
    var out = List[String]()
    var parts = text.split("`")
    var i = 1
    while i < len(parts):
        out.append(String(parts[i]))
        i += 2
    return out^


def _lowercase(b: UInt8) -> Bool:
    return b >= UInt8(97) and b <= UInt8(122)


def _long_flags(text: String) -> List[String]:
    """Every long flag (`--name`, lower case and hyphens) the text names, once each, in order."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var i = 0
    while i + 2 < len(bytes):
        if bytes[i] == UInt8(45) and bytes[i + 1] == UInt8(45) and _lowercase(bytes[i + 2]) and (
            i == 0 or bytes[i - 1] != UInt8(45)
        ):
            var j = i + 2
            while j < len(bytes) and (_lowercase(bytes[j]) or bytes[j] == UInt8(45)):
                j += 1
            while bytes[j - 1] == UInt8(45):
                j -= 1
            var name = _slice(text, i, j)
            var known = False
            for have in out:
                if have == name:
                    known = True
            if not known:
                out.append(name^)
            i = j
        else:
            i += 1
    return out^


def _section(page: String, start: String, end: String) raises -> String:
    var a = page.find(start).or_else(-1)
    assert_true(a >= 0, "the page has no `" + start + "`")
    var b = page.find(end, a).or_else(-1)
    assert_true(b > a, "the page has no `" + end + "` after `" + start + "`")
    return _slice(page, a, b)


def _shape(line: String, printed: Bool) -> String:
    """A line of output (`printed`), or a form of the page, with the value of each `key=value` word made `<*>`: on the page
    when the value is a placeholder (starts with `<`; `<h or ->` is one), in a printed line whatever it is but a `reason`,
    which is a word of the form."""
    var words = line.replace("<h or ->", "<h>").replace("<h|->", "<h>").split(" ")
    var out = String()
    for i in range(len(words)):
        var word = String(words[i])
        if i > 0:
            out += " "
        var eq = word.find("=").or_else(-1)
        var key = String()
        if eq > 0:
            key = _slice(word, 0, eq)
        if eq > 0 and key != "reason" and (printed or word[byte = eq + 1 :].startswith("<")):
            out += key + "=<*>"
        else:
            out += word
    return out^


def _strip(text: String) -> String:
    return String(text.strip())


def _contains(items: List[String], item: String) -> Bool:
    for have in items:
        if have == item:
            return True
    return False


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _root_file(text: String, mode: Int) -> FileFacts:
    return FileFacts(True, mode, UInt32(0), _bytes(text))


def _certified() -> String:
    return (
        "--server=https://leases.example:7300\n--pool=farm\n--host-id-from-facts="
        + String(FACTS)
        + "\n--ca-cert=/etc/js-agent/ca.pem\n--host-cert=/var/lib/hostkeeper/identity/host.crt\n"
        + "--host-key=/var/lib/hostkeeper/identity/host.key\n"
    )


def _machine() -> Machine:
    """A Linux host with the agent's flags file (certificate and key named) and the facts file naming `web-04`."""
    return linux_machine().with_facts(FLAGS, _root_file(_certified(), 0o644)).with_facts(
        FACTS, _root_file('{"schema":1,"host_id":"web-04"}', 0o644)
    )


def _w(text: String) -> List[String]:
    var out = List[String]()
    for piece in text.split(" "):
        if piece.byte_length() > 0:
            out.append(String(piece))
    return out^


def _base(more: String) -> List[String]:
    return _w(
        "--server http://127.0.0.1:7300 --host-cert /host.crt --host-key /host.key --host-id h-1 " + more
    )


def _shapes_of(text: String, mut found: List[String]):
    for line in text.split("\n"):
        var piece = String(line)
        if piece.byte_length() > 0:
            var shape = _shape(piece, True)
            if not _contains(found, shape):
                found.append(shape^)


# ---- the tests -----------------------------------------------------------------------------------------------------------


def test_the_lines_the_page_shows_are_the_lines_the_verb_prints() raises:
    """Each form of the table "What it prints" is the shape of a line the verb prints in some window, and each line the
    verb prints in a window that places, keeps, lapses and lifts is a form of the table: six forms, no more and no less.

    Catches: a line form on the page that the verb does not print, and a line the verb prints that the page leaves out."""
    var section = _section(_page(), "## What it prints", "| exit status |")
    var forms = List[String]()
    for line in section.split("\n"):
        var text = String(line)
        if text.startswith("| `"):
            var spans = _code_spans(text)
            assert_true(len(spans) > 0)
            forms.append(_shape(spans[0], False))
    assert_equal(len(forms), 6, "the table lists six line forms")

    var printed = List[String]()
    # held to the end: cordoned, idle, lifted
    var ran = drive(_base("--for 10m --holder me"), linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    _shapes_of(ran.out, printed)
    # the cordon lapsed by the end: lapsed
    var lapsing = FakeLease()
    var pace = FakePace()
    pace.at_wait(lapsing, 1, EDIT_LAPSE)
    ran = drive(_base("--for 100s --holder me"), linux_machine(), lapsing, pace)
    _shapes_of(ran.out, printed)
    # another holder's cordon found when the verb asked: kept already_cordoned
    var found = FakeLease()
    found.set_cordoned(True)
    found.set_holder(Optional[String]("someone"))
    ran = drive(_base("--for 1h --holder me"), linux_machine(), found, FakePace())
    _shapes_of(ran.out, printed)
    # the cordon became another holder's during the window: kept taken_over
    var taken = FakeLease()
    var late = FakePace()
    late.at_wait(taken, 1, EDIT_OTHER_HOLDER)
    ran = drive(_base("--for 1h --holder me"), linux_machine(), taken, late)
    _shapes_of(ran.out, printed)

    for form in forms:
        assert_true(_contains(printed, form), "the page shows `" + form + "`, which the verb does not print")
    for shape in printed:
        assert_true(_contains(forms, shape), "the verb prints `" + shape + "`, which the page does not show")
    assert_equal(len(printed), 6)


def test_the_exit_statuses_the_page_gives_are_the_ones_the_verb_ends_with() raises:
    """Each row of the table of exit statuses is a status the verb ends with in the case the row names, and the table has
    those four rows.

    Catches: a status renumbered, and a meaning on the page that the verb does not give that status for."""
    var section = _section(_page(), "| exit status |", "A process killed with SIGKILL")
    var statuses = List[Int]()
    var meanings = List[String]()
    for line in section.split("\n"):
        var text = String(line)
        if text.startswith("| ") and text.byte_length() > 4:
            var cells = text.split("|")
            var first = _strip(String(cells[1]))
            var bytes = first.as_bytes()
            if len(bytes) == 1 and bytes[0] >= UInt8(48) and bytes[0] <= UInt8(57):
                statuses.append(Int(bytes[0]) - 48)
                meanings.append(_strip(String(cells[2])))
    assert_equal(len(statuses), 4)
    for i in range(4):
        assert_equal(statuses[i], i)

    var held = drive(_base("--for 1m"), linux_machine(), FakeLease(), FakePace())
    assert_equal(held.status, statuses[0])
    assert_true(("held to the end" in meanings[0]) and ("lifted" in meanings[0]), meanings[0])
    var down = FakeLease()
    down.on(KIND_CORDON, 0, Effect.fail(LeaseError.unreachable("down")))
    var failed = drive(_base("--for 1m"), linux_machine(), down, FakePace())
    assert_equal(failed.status, statuses[1])
    assert_true(("server or credential error" in meanings[1]), meanings[1])
    var wrong = drive(_base("--nope"), linux_machine(), FakeLease(), FakePace())
    assert_equal(wrong.status, statuses[2])
    assert_true(("wrong flag" in meanings[2]), meanings[2])
    var found = FakeLease()
    found.set_cordoned(True)
    var other = drive(_base("--for 1m"), linux_machine(), found, FakePace())
    assert_equal(other.status, statuses[3])
    assert_true(("another holder's cordon" in meanings[3]), meanings[3])
    assert_equal(EXIT_OK, 0)
    assert_equal(EXIT_FAILED, 1)
    assert_equal(EXIT_USAGE, 2)
    assert_equal(EXIT_OTHER_HOLDER, 3)


def test_the_flags_the_page_names_are_the_flags_of_the_verb() raises:
    """Every long flag the page names, but the one of the other verb it shows (`js host cordon --cordon-secs`), is a flag of
    the verb, and every flag of the verb that is not hidden is named on the page.

    Catches: a flag removed from the verb and left on the page, and a flag added to the verb and left off the page."""
    var named = _long_flags(_page())
    assert_true(len(named) >= 10)
    var verb = List[String]()
    for name in visible_flag_names():
        verb.append(name)
    for name in hidden_flag_names():
        verb.append(name)
    for name in named:
        if name == "--cordon-secs":
            continue
        assert_true(_contains(verb, name), "the page names " + name + ", which the verb does not have")
    for name in visible_flag_names():
        assert_true(_contains(named, name), "the verb has " + name + ", which the page does not name")
    assert_false(_contains(named, "--nope"))


def test_the_defaults_and_bounds_the_page_gives_are_the_verbs() raises:
    """The lease length (`--lease-secs`, default 300, at most 3600), the holder (1 to 63 characters of `[a-z0-9._-]`, by
    default `cordon-<pid>-<unix millis>`), the renewal every third of the lease and the read of the host every 5 seconds
    are what the page says: each number is read from the page and run against the verb.

    Catches: a default or a bound changed in one place."""
    var flat = _flat(_page())
    var default_secs = _number_after(flat, "`--lease-secs` (default ")
    var most_secs = _number_after(flat, "`--lease-secs` (default 300, at most ")
    assert_equal(default_secs, UInt64(300))
    assert_equal(most_secs, UInt64(3600))
    assert_equal(MAX_CORDON_SECS, most_secs)
    var lease = FakeLease()
    var pace = FakePace()
    var ran = drive(_base("--for 10m"), linux_machine(), lease, pace)
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(lease.calls()[0], "cordon " + String(default_secs))
    assert_true(("every third of `--lease-secs`" in flat))
    assert_equal(pace.waits()[0], default_secs * 1000 // 3)
    var top = FakeLease()
    ran = drive(_base("--for 10m --lease-secs " + String(most_secs)), linux_machine(), top, FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(top.calls()[0], "cordon " + String(most_secs))
    ran = drive(_base("--for 10m --lease-secs " + String(most_secs + 1)), linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_USAGE)
    ran = drive(_base("--for 10m --lease-secs 0"), linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_USAGE)

    var longest = _number_after(flat, "`--holder <name>`, 1 to ")
    assert_equal(longest, UInt64(63))
    assert_true(("`[a-z0-9._-]`" in flat))
    var name = String()
    for _ in range(Int(longest)):
        name += "x"
    ran = drive(_base("--for 1m --holder " + name), linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    ran = drive(_base("--for 1m --holder " + name + "x"), linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_USAGE)
    ran = drive(_base("--for 1m --holder a.b_c-9"), linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    ran = drive(_base("--for 1m --holder Upper"), linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_USAGE)

    assert_true(("`cordon-<pid>-<unix millis>`" in flat))
    var made = default_holder_name(77, 1_700_000_000_123)
    var parts = made.split("-")
    assert_equal(len(parts), 3)
    assert_equal(String(parts[0]), "cordon")
    assert_equal(String(parts[1]), "77")
    assert_equal(String(parts[2]), "1700000000123")


def test_the_read_of_the_host_every_few_seconds_is_the_idle_poll() raises:
    """The page says the verb reads the host every N seconds until `idle` is printed; N is the verb's poll, and the first
    wait of a busy host is that long.

    Catches: a poll interval changed without the page."""
    var flat = _flat(_page())
    var seconds = _number_after(flat, "the verb reads the host every ")
    assert_equal(seconds * 1000, IDLE_POLL_MS)
    var busy = FakeLease()
    busy.set_reading(Optional[String]("1-1"), 1, False, None)
    var pace = FakePace()
    var ran = drive(_base("--for 10m"), linux_machine(), busy, pace)
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(pace.waits()[0], seconds * 1000)
    assert_true(len(pace.waits()) > 1)


def _flags_file_machine() -> Machine:
    return _machine()


def test_the_flags_the_page_says_may_not_be_given_beside_the_flags_file_are_refused() raises:
    """The page lists the flags that may not be given with `--flags-file` at all and says `--state-root` may be given
    beside it: each listed flag, given with a flags file, is a usage error that says it cannot be used with another,
    and `--state-root` beside the file is accepted.

    Catches: a flag that stopped conflicting with `--flags-file`, and one the page lists that the verb accepts."""
    var flat = _flat(_page())
    var anchor = flat.find(" may not be given with `--flags-file` at all").or_else(-1)
    assert_true(anchor > 0, "the page has no list of flags that may not be given with `--flags-file`")
    var lead = String("may not be given again, and ")
    var from_at = flat.find(lead).or_else(-1)
    assert_true(from_at >= 0 and from_at < anchor)
    var listed = _code_spans(_slice(flat, from_at + lead.byte_length(), anchor))
    assert_equal(len(listed), 6)
    for flag in listed:
        var lease = FakeLease()
        lease.set_id("web-04")
        var ran = drive(
            _w("--flags-file " + String(FLAGS) + " --for 1m " + flag + " x"), _flags_file_machine(), lease, FakePace()
        )
        assert_equal(ran.status, EXIT_USAGE, flag + ": " + ran.err)
        assert_true(("cannot be used with" in ran.err), flag + ": " + ran.err)
        assert_equal(len(ran.seen), 0)
    assert_true(("`--state-root` is given beside it" in flat))
    var beside = FakeLease()
    beside.set_id("web-04")
    var ok = drive(
        _w("--flags-file " + String(FLAGS) + " --state-root /var/lib/js-agent/state --for 1m"),
        _flags_file_machine(),
        beside,
        FakePace(),
    )
    assert_equal(ok.status, EXIT_OK, ok.err)


def test_the_signals_the_page_names_are_named_by_the_help() raises:
    """Each signal the page names (SIGTERM, SIGINT, SIGHUP, SIGKILL) is one the verb's own help names too.

    Catches: a signal the page promises and the help is silent about."""
    var page = _page()
    var help = help_text()
    var any = False
    for signal in ["SIGTERM", "SIGINT", "SIGHUP", "SIGKILL"]:
        if (String(signal) in page):
            any = True
            assert_true((String(signal) in help), String(signal))
    assert_true(any)
    assert_true(("at most an hour" in page))
    assert_equal(MAX_CORDON_SECS, UInt64(3600))


def _example_lines(page: String) -> List[String]:
    """The command lines of the page's code blocks that start `js-agent cordon` or `sudo js-agent cordon`: a line that ends
    in a backslash is joined with the next, and a redirection or a `&` ends the command."""
    var lines = page.split("\n")
    var out = List[String]()
    var i = 0
    while i < len(lines):
        var text = _strip(String(lines[i]))
        if text.startswith("js-agent cordon ") or text.startswith("sudo js-agent cordon "):
            while text.endswith("\\") and i + 1 < len(lines):
                i += 1
                text = _strip(_slice(text, 0, text.byte_length() - 1)) + " " + _strip(String(lines[i]))
            var cut = text.find(" > ").or_else(-1)
            if cut > 0:
                text = _slice(text, 0, cut)
            out.append(text^)
        i += 1
    return out^


def test_the_example_commands_of_the_page_are_not_usage_errors() raises:
    """Every command line the page shows for the verb, with its placeholders given values, is accepted by the verb on a
    host whose agent flags file names the certificate: none ends with status 2.

    Catches: an example on the page that the verb refuses."""
    var examples = _example_lines(_page())
    assert_true(len(examples) >= 3, "the page shows at least three commands")
    for example in examples:
        var line = example.replace("<url>", "https://leases.example:7300").replace("<dir>", "/var/lib/js-agent/state")
        var words = List[String]()
        var all = line.split(" ")
        var at = 0
        while at < len(all) and (String(all[at]) == "sudo" or String(all[at]) == "js-agent" or String(all[at]) == "cordon"):
            at += 1
        while at < len(all):
            if String(all[at]).byte_length() > 0:
                words.append(String(all[at]))
            at += 1
        var lease = FakeLease()
        lease.set_id("web-04")
        var ran = drive(words, _machine(), lease, FakePace())
        assert_true(ran.status != EXIT_USAGE, example + " -> " + ran.err)


def main() raises:
    test_the_lines_the_page_shows_are_the_lines_the_verb_prints()
    test_the_exit_statuses_the_page_gives_are_the_ones_the_verb_ends_with()
    test_the_flags_the_page_names_are_the_flags_of_the_verb()
    test_the_defaults_and_bounds_the_page_gives_are_the_verbs()
    test_the_read_of_the_host_every_few_seconds_is_the_idle_poll()
    test_the_flags_the_page_says_may_not_be_given_beside_the_flags_file_are_refused()
    test_the_signals_the_page_names_are_named_by_the_help()
    test_the_example_commands_of_the_page_are_not_usage_errors()
    print("test_cordon_page: PASS")
