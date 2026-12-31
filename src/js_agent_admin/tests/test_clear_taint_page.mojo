# =============================================================================
# test_clear_taint_page.mojo: the reference page of `js-agent clear-taint`
# (docs/runbooks/clear-a-taint.md) holds against the verb.
#
# The page is read from `pages/docs/runbooks/clear-a-taint.md` (staged from the
# repository's `//:docs_pages` filegroup), and every claim it makes that the
# verb decides is taken from the page's own words and run against the verb on
# fakes: the exit statuses (0, 1, 75) and which outcome has which, the reason
# table (the tokens, in the verb's order, and what each row says happened),
# the refusal of a host job's taint and the page it points to, the forms the
# kept files and the record are named by and the order they are kept in, the
# files the verb looks for, what it does when it finds nothing or a stale pin
# file alone, the calls it makes to the unit, the keys of the record, the one
# journal line, and the flags the command line names with the defaults the
# page gives.
#
# Catches: a page that names an exit status, a token, a name form, a flag or a
# default the verb does not have, and a verb that changes one of them while the
# page still says the old one; a table row whose description no longer matches
# what the verb did (a marker removed when the page says it stays, a unit left
# stopped when the page says it is started again).
# =============================================================================

from hostkeeper_hook import is_reason_token

from js_agent_admin.clear_taint import VERB, ClearLock, ClearToken, all_tokens
from js_agent_core.state_root import OWED_PREFIX

from std.os import listdir, mkdir, remove, rmdir
from std.os.path import exists, isdir, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import (
    POLL_SECS,
    START_WAIT_SECS,
    Clock,
    PortError,
    UnitState,
    Units,
)

from libc.path_calls import lstat

from js_agent_admin.clear_taint import (
    LOCK_FILE,
    PIN_FILE,
    STOP_WAIT_SECS,
    run,
)
from js_agent_core.codes import sort_strings
from js_agent_core.state_root import StateRoot
from js_wire import Taint

comptime NOW_MS: UInt64 = 1_700_000_000_500
"""The time of every clear in these tests: 1700000000 s and a half."""
comptime TAIL = "cleared-1700000000-by-ops.lead"
"""What the kept files and the record are named after."""
comptime MARKER_FILE = "taint.json"
"""The marker's name."""
comptime UNIT = "js-agent-crun.service"
"""The default unit."""
comptime RECORD = "taint.cleared-1700000000-by-ops.lead.json"
"""The record of the clear of these tests."""


def _show(items: List[String]) -> String:
    """The words as `<a>|<b>`, so one equality shows every word and its place."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += "<" + items[i] + ">"
    return out^


def _args(*items: String) -> List[String]:
    """The words `items` as a list."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _write(path: String, text: String) raises:
    """Writes `text` whole to `path`."""
    with open(path, "w") as f:
        f.write(text)


def _read(path: String) raises -> String:
    """The text of the file at `path`."""
    with open(path, "r") as f:
        return f.read()


def _count(text: String, part: String) -> Int:
    """How many times `part` occurs in `text`, without overlap."""
    var n = 0
    var at = 0
    while True:
        var found = text.find(part, at).or_else(-1)
        if found < 0:
            return n
        n += 1
        at = found + part.byte_length()


def _residue() -> Taint:
    """The taint most tests clear."""
    return Taint(String("residue"), Optional[String]("r1"), Optional[String]("process-as-job-user"))


def _residue_json() -> String:
    """The marker and the pin file as the agent writes them."""
    return "{\"reason\":\"residue\",\"run_id\":\"r1\",\"check\":\"process-as-job-user\"}"


struct Rig(Movable):
    """A state root (`state`, 0700), a scratch root (`scratch/runs`) and the
    ledger beside it (`scratch/oci/oci-labels`), in a scratch directory."""

    var dir: String

    def __init__(out self) raises:
        self.dir = realpath(mkdtemp())
        mkdir(self.dir + "/state", 0o700)
        mkdir(self.dir + "/scratch", 0o700)
        mkdir(self.dir + "/scratch/runs", 0o700)
        mkdir(self.dir + "/scratch/oci", 0o700)
        mkdir(self.dir + "/scratch/oci/oci-labels", 0o700)

    def state(self) -> String:
        return self.dir + "/state"

    def scratch(self) -> String:
        return self.dir + "/scratch/runs"

    def ledger(self) -> String:
        return self.dir + "/scratch/oci/oci-labels"

    def root(self) -> StateRoot:
        return StateRoot(self.state())

    def taint(self, taint: Taint) raises:
        """The marker holds `taint`."""
        self.root().write_taint(taint)

    def pin(self) raises:
        """The pin file holds the residue taint."""
        _write(self.state() + "/" + String(PIN_FILE), _residue_json())

    def owe(self, run_id: String) raises:
        """The checks of `run_id` are owed."""
        self.root().owe(run_id)

    def lease(self, name: String) raises:
        """The ledger holds a sidecar for the lease `name`."""
        _write(self.ledger() + "/" + name + ".json", "{}")

    def names(self) raises -> List[String]:
        """The names in the state root, sorted."""
        var names = listdir(self.state())
        sort_strings(names)
        return names^

    def has(self, name: String) -> Bool:
        return exists(self.state() + "/" + name)

    def has_link(self, name: String) raises -> Bool:
        """Whether the name is there, a link not followed."""
        return Bool(lstat(self.state() + "/" + name))

    def args(self, extra: List[String]) -> List[String]:
        """The command line of the verb on this rig, then `extra`."""
        var out = _args(
            "js-agent",
            "clear-taint",
            "--reason",
            "the leftover process was a host daemon",
            "--by",
            "ops.lead",
            "--state-root",
            self.state(),
            "--scratch-root",
            self.scratch(),
        )
        for word in extra:
            out.append(word.copy())
        return out^


struct FakeUnits(Movable, Units):
    """A unit manager that writes what it is asked: each call is in `log`.
    The unit reads `deactivating` for `stop_polls` reads and then the state
    `down_state` (never down when `stop_polls` is negative); after a start it
    reads not active for `start_polls` reads (never active when negative).
    When the stop is asked for, the file `on_stop` (when set) is written: what
    happens on the host while the unit stops."""

    var log: List[String]
    var stop_polls: Int
    var start_polls: Int
    var fail_stop: Bool
    var fail_start: Bool
    var down_state: String
    var on_stop: String

    def __init__(
        out self,
        stop_polls: Int = 1,
        start_polls: Int = 0,
        fail_stop: Bool = False,
        fail_start: Bool = False,
        down_state: String = "inactive",
        on_stop: String = "",
    ):
        self.log = List[String]()
        self.stop_polls = stop_polls
        self.start_polls = start_polls
        self.fail_stop = fail_stop
        self.fail_start = fail_start
        self.down_state = down_state
        self.on_stop = on_stop

    def show(mut self, unit: String) raises PortError -> UnitState:
        self.log.append("show " + unit)
        if self.stop_polls < 0:
            return UnitState(String("deactivating"), String("dead"))
        if self.stop_polls == 0:
            return UnitState(self.down_state.copy(), String("dead"))
        self.stop_polls -= 1
        return UnitState(String("deactivating"), String("dead"))

    def stop_no_block(mut self, unit: String) raises PortError:
        self.log.append("stop " + unit)
        if self.on_stop != "":
            try:
                _write(self.on_stop, "{}")
            except e:
                raise PortError.io(String(e))
        if self.fail_stop:
            raise PortError.command(String("systemctl: stop refused"))

    def start(mut self, unit: String) raises PortError:
        self.log.append("start " + unit)
        if self.fail_start:
            raise PortError.command(String("systemctl: start refused"))

    def is_active(mut self, unit: String) raises PortError -> Bool:
        self.log.append("is-active " + unit)
        if self.start_polls < 0:
            return False
        if self.start_polls == 0:
            return True
        self.start_polls -= 1
        return False


struct FakeClock(Clock, Movable):
    """A clock that only counts its pauses: `pauses` of them, `odd` of which
    were not `POLL_SECS` long."""

    var now: UInt64
    var pauses: Int
    var odd: Int

    def __init__(out self, now: UInt64 = NOW_MS):
        self.now = now
        self.pauses = 0
        self.odd = 0

    def now_ms(mut self) -> UInt64:
        return self.now

    def pause_ms(mut self, ms: UInt64):
        self.pauses += 1
        if ms != POLL_SECS * 1000:
            self.odd += 1


@fieldwise_init
struct Ran(Movable):
    """How a run of the verb ended: the status, standard output and standard
    error."""

    var status: Int
    var out: String
    var err: String

    def last(self) -> String:
        """The last line of standard output."""
        var lines = self.out.split("\n")
        var i = len(lines) - 1
        while i >= 0:
            if String(lines[i]) != "":
                return String(lines[i])
            i -= 1
        return String()


def _go(args: List[String], mut units: FakeUnits, mut clock: FakeClock) -> Ran:
    """Runs the verb on `args` over the fakes."""
    var out = String()
    var err = String()
    var status = run(args, out, err, units, clock)
    return Ran(status, out^, err^)


def _line(detail: String, reason: String = "", retry: Bool = False) -> String:
    """The last line of a verb that ended with `detail`, as the updater reads
    it: keys in byte order."""
    var out = String("{\"class\":\"release\",\"detail\":\"") + detail + "\",\"promotion_pending\":false"
    if reason != "":
        out += ",\"reason\":\"" + reason + "\""
    if retry:
        out += ",\"retry_after_secs\":300"
    out += ",\"reversible\":true}"
    return out^


def _stopped_and_started() -> List[String]:
    """The calls of a clear that stops the unit after one wait and starts it."""
    return _args(
        "stop " + UNIT,
        "show " + UNIT,
        "show " + UNIT,
        "start " + UNIT,
        "is-active " + UNIT,
    )


# ---- reading the page --------------------------------------------------------


comptime PAGE = "pages/docs/runbooks/clear-a-taint.md"
"""Where the test's data stages the page."""


def _page() raises -> String:
    """The page, as the test's data stages it."""
    return _read(PAGE)


def _flat(text: String) -> String:
    """`text` with every run of white space one space: a sentence that the
    page breaks over lines reads as one."""
    var out = List[UInt8]()
    var space = False
    for b in text.as_bytes():
        if b == 32 or b == 10 or b == 9 or b == 13:
            space = True
        else:
            if space and len(out) > 0:
                out.append(UInt8(32))
            space = False
            out.append(b)
    return String(from_utf8_lossy=Span(out))


def _after(text: String, marker: String) raises -> String:
    """What follows the first `marker` in `text`; raises (the page drifted)
    when it is not there."""
    var at = text.find(marker).or_else(-1)
    if at < 0:
        raise Error("the page no longer says: " + marker)
    return String(text[byte = at + marker.byte_length() :])


def _until(text: String, marker: String) raises -> String:
    """What precedes the first `marker` in `text`."""
    var at = text.find(marker).or_else(-1)
    if at < 0:
        raise Error("the page no longer says: " + marker)
    return String(text[byte=0:at])


def _between(text: String, start: String, end: String) raises -> String:
    """What the page says between `start` and the next `end`."""
    return _until(_after(text, start), end)


def _digits(text: String) -> String:
    """The digits `text` starts with."""
    var out = String()
    for b in text.as_bytes():
        if b >= 48 and b <= 57:
            out += chr(Int(b))
        else:
            break
    return out^


def _number_after(text: String, marker: String) raises -> Int:
    """The number the page writes right after `marker`."""
    var digits = _digits(_after(text, marker))
    if digits == "":
        raise Error("the page gives no number after: " + marker)
    return Int(digits)


def _number_before(text: String, marker: String) raises -> Int:
    """The number the page writes right before `marker`."""
    var head = _until(text, marker)
    var n = head.byte_length()
    var bytes = head.as_bytes()
    var start = n
    while start > 0 and bytes[start - 1] >= 48 and bytes[start - 1] <= 57:
        start -= 1
    if start == n:
        raise Error("the page gives no number before: " + marker)
    return Int(String(head[byte=start:n]))


def _code_after(text: String, marker: String) raises -> String:
    """The word the page puts in backticks right after `marker`."""
    return _between(_after(text, marker), "`", "`")


def _spans(text: String) -> List[String]:
    """The backticked spans of `text`, in order (text with no code fence)."""
    var out = List[String]()
    var at = 0
    while True:
        var open = text.find("`", at).or_else(-1)
        if open < 0:
            return out^
        var close = text.find("`", open + 1).or_else(-1)
        if close < 0:
            return out^
        out.append(String(text[byte = open + 1 : close]))
        at = close + 1


def _cells(row: String) -> List[String]:
    """The cells of a table row, without their padding."""
    var out = List[String]()
    for cell in row.split("|"):
        out.append(String(String(cell).strip()))
    # A row starts and ends with `|`: the first and last pieces are empty.
    var inner = List[String]()
    for i in range(1, len(out) - 1):
        inner.append(out[i].copy())
    return inner^


def _rows(page: String) raises -> List[List[String]]:
    """The rows of the reason table: lines that begin with a backticked
    token."""
    var rows = List[List[String]]()
    for line in page.split("\n"):
        if String(line).startswith("| `"):
            rows.append(_cells(String(line)))
    return rows^


def _unquoted(cell: String) -> String:
    """`cell` without a leading and a trailing backtick."""
    return String(cell.removeprefix("`").removesuffix("`"))


# ---- driving the verb --------------------------------------------------------


struct Seen(Movable):
    """What a scenario of the verb left: how it ended and what is on disk."""

    var status: Int
    var reason: String
    var detail: String
    var out: String
    var err: String
    var log: List[String]
    var names: List[String]

    def __init__(out self, ran: Ran, units: FakeUnits, rig: Rig) raises:
        self.status = ran.status
        var line = ran.last()
        self.reason = String()
        if "\"reason\":\"" in line:
            self.reason = _between(line, "\"reason\":\"", "\"")
        self.detail = String()
        if "\"detail\":\"" in line:
            self.detail = _between(line, "\"detail\":\"", "\",\"promotion_pending\"")
        self.out = ran.out.copy()
        self.err = ran.err.copy()
        self.log = units.log.copy()
        self.names = rig.names()

    def has(self, name: String) -> Bool:
        for n in self.names:
            if n == name:
                return True
        return False

    def kept_any(self) -> Bool:
        """Whether a file was kept aside under a `.cleared-` name."""
        for n in self.names:
            if ".cleared-" in n and not n.startswith("taint.cleared-"):
                return True
        return False

    def called(self, prefix: String) -> Bool:
        """Whether the unit manager was asked for `prefix`."""
        for call in self.log:
            if call.startswith(prefix):
                return True
        return False


def _drive(token: String) raises -> Seen:
    """The scenario of the page's reason table that ends with `token`."""
    var rig = Rig()
    var clock = FakeClock()
    var units = FakeUnits()
    var args = rig.args(List[String]())
    if token == "bad_args":
        rig.taint(_residue())
        args = _args("js-agent", "clear-taint", "--by", "ops")
    elif token == "state_invalid":
        # A ledger that is not there: the `--scratch-root` is not the agent's.
        rig.taint(_residue())
        rmdir(rig.ledger())
    elif token == "locked":
        rig.taint(_residue())
        var held = ClearLock.try_take(rig.state())
        var ran = _go(args, units, clock)
        held.value().release()
        return Seen(ran, units, rig)
    elif token == "host_job":
        rig.taint(Taint(String("host-job"), None, None))
    elif token == "run_held":
        rig.taint(_residue())
        rig.lease("js-h1-r9")
    elif token == "stop_failed":
        rig.taint(_residue())
        units = FakeUnits(stop_polls=-1)
    elif token == "clear_failed":
        rig.taint(_residue())
        _write(rig.state() + "/taint.json." + TAIL, "earlier")
    elif token == "record_failed":
        rig.taint(_residue())
        _write(rig.state() + "/" + RECORD + ".tmp", "")
    elif token == "start_failed":
        rig.taint(_residue())
        units = FakeUnits(fail_start=True)
    else:
        raise Error("the page names a reason the test does not know: " + token)
    var ran = _go(args, units, clock)
    return Seen(ran, units, rig)


def _clear() raises -> Seen:
    """A clear that succeeds: an owed record, the pin file and the marker."""
    var rig = Rig()
    rig.owe("r1")
    rig.pin()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    return Seen(ran, units, rig)


# ---- the claims ----------------------------------------------------------------


def test_clear_page_the_exit_statuses_are_the_verbs() raises:
    var flat = _flat(_page())
    var says_success = _number_before(flat, " when it cleared")
    var says_deferred = _number_before(flat, " when it changed nothing and should be tried later")
    var says_failure = _number_before(flat, " when it failed")
    assert_equal(says_success, 0)
    assert_equal(says_deferred, 75)
    assert_equal(says_failure, 1)

    assert_equal(_clear().status, says_success)
    var nothing = Rig()
    var units = FakeUnits()
    var clock = FakeClock()
    assert_equal(_go(nothing.args(List[String]()), units, clock).status, says_success)
    var held = _drive("run_held")
    assert_equal(held.status, says_deferred)
    assert_true("\"retry_after_secs\":300" in held.out)
    assert_equal(_drive("stop_failed").status, says_failure)
    assert_equal(_drive("bad_args").status, says_failure)

    # `exit 75 (run_held)` is the same outcome as the table's.
    assert_equal(_number_after(flat, "refuses with exit "), says_deferred)
    assert_equal(_code_after(flat, "refuses with exit 75 ("), "run_held")
    assert_equal(held.reason, "run_held")


def test_clear_page_the_last_line_is_one_json_line() raises:
    var flat = _flat(_page())
    assert_true("It prints one JSON line last, as an update hook does" in flat)
    var seen = _clear()
    var line = Ran(seen.status, seen.out.copy(), seen.err.copy()).last()
    assert_true(line.startswith("{\"class\":\""))
    assert_true(line.endswith("}"))
    assert_true("\"detail\":\"" in line)
    # It is the last line: nothing follows it.
    assert_true(seen.out.endswith(line + "\n"))
    # `reason` and `detail` say why, and so does standard error.
    var failed = _drive("stop_failed")
    assert_true("the line's `reason` and `detail` say why, and so does standard error" in flat)
    assert_true(failed.reason != "")
    assert_true(failed.detail != "")
    assert_equal(failed.err, "js-agent clear-taint: " + failed.reason + ": " + failed.detail + "\n")


def test_clear_page_the_reason_table_names_the_verbs_tokens_in_its_order() raises:
    var rows = _rows(_page())
    var tokens = all_tokens()
    assert_equal(len(rows), len(tokens))
    for i in range(len(rows)):
        assert_equal(len(rows[i]), 3)
        var token = _unquoted(rows[i][0])
        assert_equal(token, String(tokens[i].as_str()))
        assert_true(is_reason_token(token))


def test_clear_page_every_row_of_the_table_is_what_the_verb_does() raises:
    var rows = _rows(_page())
    for row in rows:
        var token = _unquoted(row[0])
        var what = row[1].copy()
        var seen = _drive(token)
        assert_equal(seen.reason, token)
        assert_equal(seen.status, 75 if token == "run_held" else 1, token)
        if token == "bad_args":
            assert_equal(what, "a flag is wrong")
            assert_equal(len(seen.log), 0)
        elif token == "state_invalid":
            # A ledger that is not there means `--scratch-root` is not the agent's.
            assert_true("a ledger that is not there means `--scratch-root` is not the agent's" in what)
            assert_true("the state root, its lock or the ledger cannot be used" in what)
            assert_true(seen.detail.startswith("the ledger "))
            assert_equal(len(seen.log), 0)
        elif token == "locked":
            assert_equal(what, "another clear is running")
            assert_equal(len(seen.log), 0)
        elif token == "host_job":
            assert_equal(what, "the taint is a host job's; nothing was done")
            assert_equal(len(seen.log), 0)
            assert_true(seen.has(String(MARKER_FILE)))
            assert_false(seen.kept_any())
        elif token == "run_held":
            assert_equal(what, "a job runs")
            assert_equal(len(seen.log), 0)
            assert_true(seen.has(String(MARKER_FILE)))
        elif token == "stop_failed":
            var secs = _number_after(what, "did not stop within ")
            assert_equal(UInt64(secs), STOP_WAIT_SECS)
            assert_true(seen.detail.startswith(UNIT + " did not stop within " + String(secs) + "s;"))
            assert_true("nothing moved, the unit was started again" in what)
            assert_true(seen.has(String(MARKER_FILE)))
            assert_false(seen.kept_any())
            assert_true(seen.log[len(seen.log) - 1].startswith("start "))
        elif token == "clear_failed":
            assert_true("a file could not be kept aside" in what)
            assert_true("the detail says which were" in what)
            assert_true("the marker is still there and the unit is left stopped" in what)
            assert_true("could not be kept as" in seen.detail)
            assert_true("; nothing was kept aside; " in seen.detail)
            assert_true(seen.has(String(MARKER_FILE)))
            assert_true(seen.called("stop "))
            assert_false(seen.called("start "))
        elif token == "record_failed":
            assert_equal(what, "the files were kept aside but the record was not written")
            assert_true(seen.kept_any())
            assert_false(seen.has(String(MARKER_FILE)))
            assert_false(seen.has(RECORD))
        elif token == "start_failed":
            assert_equal(what, "the clear stands but the unit did not start")
            assert_false(seen.has(String(MARKER_FILE)))
            assert_true(seen.has(RECORD))
            assert_true(seen.called("start "))
        # What to do: the page's advice names a command or an action.
        assert_true(row[2].byte_length() > 0)
    assert_true("`systemctl status js-agent-crun`" in rows[8][2])
    assert_true(UNIT.startswith("js-agent-crun"))


def test_clear_page_a_host_jobs_taint_is_refused_and_the_page_it_points_to_exists() raises:
    var flat = _flat(_page())
    var named = _code_after(flat, "A host job's taint (")
    assert_equal(named, "host-job")
    var token = _code_after(flat, "and the verb refuses it (")
    var seen = _drive("host_job")
    assert_equal(seen.reason, token)
    assert_equal(seen.status, 1)
    var pointed = _between(flat, "the machine is reimaged (", ")")
    assert_equal(pointed, "docs/runbooks/host-jobs.md")
    assert_true("(" + pointed + "); nothing was done" in seen.detail)
    assert_true(exists("pages/" + pointed))
    # The taint the page names is the one the agent writes for a host job.
    var rig = Rig()
    rig.taint(Taint(named.copy(), None, None))
    var units = FakeUnits()
    var clock = FakeClock()
    assert_true("\"reason\":\"host_job\"" in _go(rig.args(List[String]()), units, clock).out)


def test_clear_page_the_kept_names_and_their_order_are_the_verbs() raises:
    var flat = _flat(_page())
    var section = _between(flat, "The verb: ", "It prints one JSON line last")
    var forms = List[String]()
    for span in _spans(section):
        if ".cleared-" in span or span.startswith("taint.cleared-"):
            forms.append(span.copy())
    assert_equal(len(forms), 4)

    var seen = _clear()
    var expected = List[String]()
    for form in forms:
        var name = form.replace("<run>", "r1").replace("<time>", "1700000000").replace("<you>", "ops.lead")
        expected.append(name^)
    var actual = List[String]()
    for n in seen.names:
        if n != String(LOCK_FILE):
            actual.append(n.copy())
    sort_strings(expected)
    sort_strings(actual)
    assert_equal(_show(actual), _show(expected))

    # The page's order is the verb's: each `owed-<run>`, `taint.pinned`, then
    # `taint.json`.
    var at_owed = section.find(forms[0]).or_else(-1)
    var at_pin = section.find("`taint.pinned.cleared-").or_else(-1)
    var at_marker = section.find("`taint.json.cleared-").or_else(-1)
    assert_true(at_owed >= 0 and at_owed < at_pin and at_pin < at_marker)
    assert_true("in that order" in section)
    var rig = Rig()
    rig.owe("r1")
    rig.pin()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    _ = _go(rig.args(List[String]()), units, clock)
    var record = _read(rig.state() + "/" + RECORD)
    var in_record_owed = record.find("\"file\":\"owed-r1\"").or_else(-1)
    var in_record_pin = record.find("\"file\":\"taint.pinned\"").or_else(-1)
    var in_record_marker = record.find("\"file\":\"taint.json\"").or_else(-1)
    assert_true(in_record_owed >= 0 and in_record_owed < in_record_pin and in_record_pin < in_record_marker)
    # Nothing is removed: the kept files hold what the files held.
    assert_equal(_read(rig.state() + "/taint.json." + TAIL), _residue_json())
    assert_true("nothing is removed" in section)


def test_clear_page_the_files_the_verb_looks_for_are_the_pages() raises:
    var flat = _flat(_page())
    var section = _between(flat, "The verb: - does nothing, and says so, when the state root holds no ", "; a `taint.pinned` alone")
    assert_true("`taint.json`" in section)
    assert_true("`taint.pinned`" in section)
    assert_true("`" + String(OWED_PREFIX) + "*` record" in section)
    assert_equal(String(MARKER_FILE), "taint.json")
    assert_equal(String(PIN_FILE), "taint.pinned")

    # Holding none of them, the verb does nothing and says so.
    var rig = Rig()
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 0)
    assert_equal(len(units.log), 0)
    assert_true("the host is not tainted" in ran.out)
    # A `taint.pinned` alone is kept aside and recorded without touching the unit.
    var stale = _after(flat, "a `taint.pinned` alone (")
    assert_true(stale.startswith("stale, of a taint already cleared)"))
    var pinned = Rig()
    pinned.pin()
    var pinned_units = FakeUnits()
    var pinned_ran = _go(pinned.args(List[String]()), pinned_units, clock)
    assert_equal(pinned_ran.status, 0)
    assert_equal(len(pinned_units.log), 0)
    assert_true(pinned.has("taint.pinned." + TAIL))
    assert_true(pinned.has(RECORD))
    # A record of owed checks alone is a taint to clear.
    var owed = Rig()
    owed.owe("r1")
    var owed_units = FakeUnits()
    assert_equal(_go(owed.args(List[String]()), owed_units, clock).status, 0)
    assert_true(len(owed_units.log) > 0)


def test_clear_page_the_unit_is_stopped_waited_for_and_started_again() raises:
    var flat = _flat(_page())
    assert_true("stops the unit and waits for it" in flat)
    assert_true("starts the unit again" in flat)
    assert_true("a tainted agent with no job running exits at once" in flat)
    var seen = _clear()
    assert_equal(seen.log[0], "stop " + UNIT)
    assert_equal(seen.log[1], "show " + UNIT)
    assert_equal(seen.log[len(seen.log) - 2], "start " + UNIT)
    assert_equal(seen.log[len(seen.log) - 1], "is-active " + UNIT)
    # A lease in the crun ledger is a job that runs.
    assert_true("(a lease in its crun ledger)" in flat)
    var held = _drive("run_held")
    assert_true(held.detail.startswith("the agent holds a run that lives (lease js-h1-r9)"))
    # `It changes nothing then.`
    assert_true("It changes nothing then" in flat)
    assert_false(held.kept_any())


def test_clear_page_the_record_and_the_journal_line_say_when_who_why_the_taint_and_the_files() raises:
    var flat = _flat(_page())
    var claim = "in `taint.cleared-<time>-by-<you>.json` in the state root and in one line of the journal: when, who, why, the taint and each file kept"
    assert_true(claim in flat)
    var rig = Rig()
    rig.owe("r1")
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    var record = _read(rig.state() + "/" + RECORD)
    # when, who, why, the taint, each file kept
    assert_true("\"cleared_at_unix_secs\":1700000000" in record)
    assert_true("\"by\":\"ops.lead\"" in record)
    assert_true("\"reason\":\"the leftover process was a host daemon\"" in record)
    assert_true("\"taint\":{" in record)
    assert_true("\"kept\":[" in record)
    # One line on standard error says the same.
    assert_equal(_count(ran.err, "\n"), 1)
    assert_true("at 1700000000 by ops.lead" in ran.err)
    assert_true("reason: the leftover process was a host daemon" in ran.err)
    assert_true("kept owed-r1 as" in ran.err)
    assert_true("reason residue" in ran.err)


def test_clear_page_the_command_line_names_flags_and_defaults_the_verb_has() raises:
    var page = _page()
    var flat = _flat(page)
    var command = _between(page, "```text\njs-agent ", "\n```")
    assert_true(command.startswith("clear-taint --by <you> --reason '"))
    assert_equal(_until(command, " "), String(VERB))
    var units = FakeUnits()
    var clock = FakeClock()
    var help = _go(_args("js-agent", "clear-taint", "--help"), units, clock).out
    for flag in _args("--by", "--reason"):
        assert_true(flag in command)
        assert_true(flag + " <" in help)

    var defaults = _between(flat, "The defaults are the packaged unit's: ", ". Give the unit's own values when they differ")
    var pairs = _spans(defaults)
    assert_equal(len(pairs), 3)
    for pair in pairs:
        var parts = pair.split(" ")
        assert_equal(len(parts), 2)
        var flag = String(parts[0])
        var value = String(parts[1])
        assert_true(flag + " <" in help, flag)
        assert_true("[default: " + value + "]" in help, pair)
    assert_equal(pairs[0], "--state-root /var/lib/js-agent/state")
    assert_equal(pairs[1], "--scratch-root /var/lib/js-agent/scratch/runs")
    assert_equal(pairs[2], "--unit js-agent-crun.service")

    # Without `--unit` the verb acts on the page's default unit.
    var rig = Rig()
    rig.taint(_residue())
    var fakes = FakeUnits()
    var args = rig.args(List[String]())
    _ = _go(args, fakes, clock)
    assert_equal(fakes.log[0], "stop " + String(pairs[2].split(" ")[1]))


def main() raises:
    test_clear_page_the_exit_statuses_are_the_verbs()
    test_clear_page_the_last_line_is_one_json_line()
    test_clear_page_the_reason_table_names_the_verbs_tokens_in_its_order()
    test_clear_page_every_row_of_the_table_is_what_the_verb_does()
    test_clear_page_a_host_jobs_taint_is_refused_and_the_page_it_points_to_exists()
    test_clear_page_the_kept_names_and_their_order_are_the_verbs()
    test_clear_page_the_files_the_verb_looks_for_are_the_pages()
    test_clear_page_the_unit_is_stopped_waited_for_and_started_again()
    test_clear_page_the_record_and_the_journal_line_say_when_who_why_the_taint_and_the_files()
    test_clear_page_the_command_line_names_flags_and_defaults_the_verb_has()
    print("test_clear_taint_page: PASS")
