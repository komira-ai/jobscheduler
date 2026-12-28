# =============================================================================
# test_clear_keep.mojo: what a clear keeps and the record of it
# (js_agent_admin.clear_keep).
#
# Ports crates/js-agent/src/clear_taint/keep.rs and the parts of its tests
# that reach it: the operator's name rule, the stamp, the names files are kept
# under (a kept owed record does not begin `owed-`), the moves that never write
# over a file, the words that say what was kept, the line that tells the clear,
# and the record in the state root (its bytes, its mode, its temporary file).
#
# Catches: an operator name that escapes the state root or breaks the kept
# names; a stamp that rounds up or is in milliseconds; a kept owed record the
# agent would read as owed at its next start; a move that writes over an
# earlier kept file, copies instead of moves, or does not report what it kept
# before it failed; a record with keys out of order, a missing newline, a
# string not escaped as JSON, a mode others can read, a temporary file left
# behind, or written over one that was in the way.
# =============================================================================

from std.os import listdir, mkdir
from std.os.path import exists, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.path_calls import lstat

from js_agent_admin.clear_keep import (
    MAX_OPERATOR,
    ClearError,
    Kept,
    KeepFailed,
    Operator,
    Stamp,
    keep_all,
    kept_name,
    record,
    record_name,
    said,
    told,
)
from js_agent_core.codes import sort_strings
from js_agent_core.state_root import MARKER, StateRoot
from js_wire import Taint

comptime RULE = "--by: 1 to 64 of A-Z a-z 0-9 . _ @ -, not starting with . or -"


def _show(items: List[String]) -> String:
    """The words as `<a>|<b>`."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += "<" + items[i] + ">"
    return out^


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _root() raises -> StateRoot:
    """A state root in a new scratch directory."""
    var dir = realpath(mkdtemp())
    return StateRoot(dir^)


def _names(root: StateRoot) raises -> List[String]:
    var names = listdir(root.path)
    sort_strings(names)
    return names^


def _who(name: String) raises -> Operator:
    return Operator.parse(name)


def _refusal(name: String) -> String:
    """The text with which `Operator.parse` refuses `name`; `accepted` when it
    does not."""
    try:
        _ = Operator.parse(name)
    except e:
        return e.message.copy()
    return String("accepted")


def _kept(file: String, kept_as: String) -> Kept:
    return Kept(file.copy(), kept_as.copy())


def test_clear_keep_an_operator_is_one_to_sixty_four_safe_bytes() raises:
    for name in List[String](
        "ops", "ops.lead", "a@b_c-d", "A", "z9", "a.", "a-", "_x", "@x", "0", _rep("a", MAX_OPERATOR)
    ):
        assert_equal(_refusal(name), "accepted", name)
        assert_equal(Operator.parse(name).name, name)
    assert_equal(MAX_OPERATOR, 64)


def test_clear_keep_an_operator_that_breaks_the_rule_is_refused_by_the_flag() raises:
    for name in List[String](
        "",
        _rep("a", MAX_OPERATOR + 1),
        ".hidden",
        "-dash",
        "..",
        "a/b",
        "a b",
        "a\nb",
        "café",
        "a:b",
        "a\\b",
    ):
        assert_equal(_refusal(name), RULE, name)


def test_clear_keep_the_stamp_is_whole_seconds_rounded_down() raises:
    assert_equal(Stamp.at(0).secs, 0)
    assert_equal(Stamp.at(999).secs, 0)
    assert_equal(Stamp.at(1000).secs, 1)
    assert_equal(Stamp.at(1999).secs, 1)
    assert_equal(Stamp.at(1_700_000_000_500).secs, 1_700_000_000)


def test_clear_keep_the_names_files_are_kept_under() raises:
    var stamp = Stamp.at(1_700_000_000_500)
    var who = _who("ops.lead")
    assert_equal(kept_name("taint.json", stamp, who), "taint.json.cleared-1700000000-by-ops.lead")
    assert_equal(kept_name("taint.pinned", stamp, who), "taint.pinned.cleared-1700000000-by-ops.lead")
    assert_equal(kept_name("owed-r1", stamp, who), "owed.r1.cleared-1700000000-by-ops.lead")
    assert_equal(kept_name("owed-r2.x", stamp, who), "owed.r2.x.cleared-1700000000-by-ops.lead")
    # Only the first `owed-` is the record's prefix.
    assert_equal(kept_name("owed-owed-r", stamp, who), "owed.owed-r.cleared-1700000000-by-ops.lead")
    assert_equal(record_name(stamp, who), "taint.cleared-1700000000-by-ops.lead.json")
    # A kept owed record is not read as one: it does not begin `owed-`.
    assert_false(kept_name("owed-r1", stamp, who).startswith("owed-"))
    assert_equal(String(MARKER), "taint.json")


def test_clear_keep_files_are_moved_in_order_and_never_copied() raises:
    var root = _root()
    _write(root.path + "/owed-r1", "r1")
    _write(root.path + "/taint.pinned", "pin")
    _write(root.path + "/taint.json", "marker")
    var stamp = Stamp.at(5_000)
    var who = _who("op")
    var kept = keep_all(root, List[String]("owed-r1", "taint.pinned", "taint.json"), stamp, who)
    assert_equal(len(kept), 3)
    assert_equal(kept[0].file, "owed-r1")
    assert_equal(kept[0].kept_as, "owed.r1.cleared-5-by-op")
    assert_equal(kept[1].file, "taint.pinned")
    assert_equal(kept[1].kept_as, "taint.pinned.cleared-5-by-op")
    assert_equal(kept[2].file, "taint.json")
    assert_equal(kept[2].kept_as, "taint.json.cleared-5-by-op")
    assert_equal(
        _show(_names(root)),
        _show(List[String]("owed.r1.cleared-5-by-op", "taint.json.cleared-5-by-op", "taint.pinned.cleared-5-by-op")),
    )
    assert_equal(_read(root.path + "/taint.json.cleared-5-by-op"), "marker")
    assert_equal(_read(root.path + "/owed.r1.cleared-5-by-op"), "r1")
    assert_equal(lstat(root.path + "/taint.pinned.cleared-5-by-op").value().link_count, 1)


def test_clear_keep_no_names_keeps_nothing() raises:
    var root = _root()
    var kept = keep_all(root, List[String](), Stamp.at(0), _who("op"))
    assert_equal(len(kept), 0)
    assert_equal(len(_names(root)), 0)


def test_clear_keep_a_taken_name_stops_the_move_and_reports_what_was_kept() raises:
    var root = _root()
    _write(root.path + "/owed-r1", "r1")
    _write(root.path + "/taint.json", "marker")
    _write(root.path + "/taint.json.cleared-5-by-op", "earlier")
    var failed = False
    try:
        _ = keep_all(root, List[String]("owed-r1", "taint.json"), Stamp.at(5_000), _who("op"))
    except e:
        failed = True
        assert_equal(len(e.kept), 1)
        assert_equal(e.kept[0].file, "owed-r1")
        assert_equal(e.kept[0].kept_as, "owed.r1.cleared-5-by-op")
        assert_true(
            e.message.startswith("taint.json could not be kept as taint.json.cleared-5-by-op: "),
            e.message,
        )
        assert_true(len(e.message) > len("taint.json could not be kept as taint.json.cleared-5-by-op: "))
    assert_true(failed)
    assert_equal(_read(root.path + "/taint.json.cleared-5-by-op"), "earlier")
    assert_equal(_read(root.path + "/taint.json"), "marker")
    assert_false(exists(root.path + "/owed-r1"))


def test_clear_keep_a_file_that_is_not_there_cannot_be_kept() raises:
    var root = _root()
    var failed = False
    try:
        _ = keep_all(root, List[String]("owed-gone"), Stamp.at(5_000), _who("op"))
    except e:
        failed = True
        assert_equal(len(e.kept), 0)
        assert_true(e.message.startswith("owed-gone could not be kept as owed.gone.cleared-5-by-op: "), e.message)
    assert_true(failed)
    assert_equal(len(_names(root)), 0)


def test_clear_keep_what_was_kept_is_said_in_words() raises:
    assert_equal(said(List[Kept]()), "nothing was kept aside")
    assert_equal(said(List[Kept](_kept("a", "b"))), "kept a as b")
    assert_equal(said(List[Kept](_kept("a", "b"), _kept("c", "d"))), "kept a as b, c as d")


def test_clear_keep_the_line_that_tells_the_clear() raises:
    var stamp = Stamp.at(1_700_000_000_500)
    var who = _who("ops")
    var tail = "; the lease server ends its record of the taint at the restarted agent's first heartbeat, except a host-job or host-unsafe taint, which stays until the operator's ClearHostTaint"
    var whole = Taint(String("residue"), Optional[String]("r1"), Optional[String]("c1"))
    assert_equal(
        told(stamp, who, "why", Optional[Taint](whole.copy()), List[Kept](_kept("a", "b"))),
        "cleared the taint (reason residue, check c1, run r1) at 1700000000 by ops: kept a as b; reason: why" + tail,
    )
    var bare = Taint(String("marker-unreadable"), None, None)
    assert_equal(
        told(stamp, who, "why", Optional[Taint](bare.copy()), List[Kept]()),
        "cleared the taint (reason marker-unreadable, check none, run none) at 1700000000 by ops: nothing was kept aside; reason: why" + tail,
    )
    assert_equal(
        told(stamp, who, "why", None, List[Kept](_kept("a", "b"))),
        "cleared the taint (no marker) at 1700000000 by ops: kept a as b; reason: why" + tail,
    )


def test_clear_keep_the_record_is_one_sorted_json_line_in_a_private_file() raises:
    var root = _root()
    var stamp = Stamp.at(1_700_000_000_500)
    var who = _who("ops.lead")
    var taint = Taint(String("residue"), Optional[String]("r1"), Optional[String]("process-as-job-user"))
    var name = record(root, stamp, who, "found it", Optional[Taint](taint.copy()), List[Kept](_kept("owed-r1", "owed.r1.x"), _kept("taint.json", "taint.json.x")))
    assert_equal(name, "taint.cleared-1700000000-by-ops.lead.json")
    assert_equal(
        _read(root.path + "/" + name),
        "{\"by\":\"ops.lead\",\"cleared_at_unix_secs\":1700000000,\"kept\":[{\"file\":\"owed-r1\",\"kept_as\":\"owed.r1.x\"},{\"file\":\"taint.json\",\"kept_as\":\"taint.json.x\"}],\"reason\":\"found it\",\"taint\":{\"check\":\"process-as-job-user\",\"reason\":\"residue\",\"run_id\":\"r1\"}}\n",
    )
    assert_equal(lstat(root.path + "/" + name).value().mode & 0o777, 0o600)
    assert_equal(_show(_names(root)), _show(List[String](name)))


def test_clear_keep_a_record_without_a_marker_or_files_holds_null_and_an_empty_list() raises:
    var root = _root()
    var name = record(root, Stamp.at(2_000), _who("op"), "r", None, List[Kept]())
    assert_equal(
        _read(root.path + "/" + name),
        "{\"by\":\"op\",\"cleared_at_unix_secs\":2,\"kept\":[],\"reason\":\"r\",\"taint\":null}\n",
    )
    var bare = record(root, Stamp.at(3_000), _who("op"), "r", Taint(String("x"), None, None), List[Kept]())
    assert_true("\"taint\":{\"reason\":\"x\"}}\n" in _read(root.path + "/" + bare))


def test_clear_keep_a_reason_is_escaped_as_serde_json_escapes_it() raises:
    var root = _root()
    var reason = String("q\" b\\ n\n t\t c") + chr(1) + " é"
    var name = record(root, Stamp.at(0), _who("op"), reason, None, List[Kept]())
    var text = _read(root.path + "/" + name)
    assert_true("\"reason\":\"q\\\" b\\\\ n\\n t\\t c\\u0001 é\"" in text, text)


def test_clear_keep_a_temporary_file_in_the_way_fails_the_record_and_is_left() raises:
    var root = _root()
    var tmp = root.path + "/taint.cleared-1-by-op.json.tmp"
    _write(tmp, "in the way")
    var failed = False
    try:
        _ = record(root, Stamp.at(1_000), _who("op"), "r", None, List[Kept]())
    except e:
        failed = True
        assert_true(e.message.startswith("taint.cleared-1-by-op.json: "), e.message)
    assert_true(failed)
    assert_equal(_read(tmp), "in the way")
    assert_false(exists(root.path + "/taint.cleared-1-by-op.json"))


def test_clear_keep_a_record_in_a_directory_that_is_gone_fails_with_its_name() raises:
    var root = StateRoot(realpath(mkdtemp()) + "/absent")
    var failed = False
    try:
        _ = record(root, Stamp.at(1_000), _who("op"), "r", None, List[Kept]())
    except e:
        failed = True
        assert_true(e.message.startswith("taint.cleared-1-by-op.json: "), e.message)
    assert_true(failed)


def main() raises:
    test_clear_keep_an_operator_is_one_to_sixty_four_safe_bytes()
    test_clear_keep_an_operator_that_breaks_the_rule_is_refused_by_the_flag()
    test_clear_keep_the_stamp_is_whole_seconds_rounded_down()
    test_clear_keep_the_names_files_are_kept_under()
    test_clear_keep_files_are_moved_in_order_and_never_copied()
    test_clear_keep_no_names_keeps_nothing()
    test_clear_keep_a_taken_name_stops_the_move_and_reports_what_was_kept()
    test_clear_keep_a_file_that_is_not_there_cannot_be_kept()
    test_clear_keep_what_was_kept_is_said_in_words()
    test_clear_keep_the_line_that_tells_the_clear()
    test_clear_keep_the_record_is_one_sorted_json_line_in_a_private_file()
    test_clear_keep_a_record_without_a_marker_or_files_holds_null_and_an_empty_list()
    test_clear_keep_a_reason_is_escaped_as_serde_json_escapes_it()
    test_clear_keep_a_temporary_file_in_the_way_fails_the_record_and_is_left()
    test_clear_keep_a_record_in_a_directory_that_is_gone_fails_with_its_name()
    print("test_clear_keep: PASS")
