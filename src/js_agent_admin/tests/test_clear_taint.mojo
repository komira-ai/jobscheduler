# =============================================================================
# test_clear_taint.mojo: `js-agent clear-taint`, the flow of a clear
# (js_agent_admin.clear_taint.run).
#
# Ports the tests of crates/js-agent/src/clear_taint/tests.rs that run the
# clear itself (the refusals of the flags, the state root, the ledger, the lock
# and a host job's taint are in test_clear_refusals.mojo): the whole clear, an
# untainted host, a run that lives, a lease made during the stop, a unit that
# does not stop, a kept name that is taken, a record that cannot be written,
# a unit that does not start. The unit manager and the clock are fakes of
# hostkeeper_hook's `Units` and `Clock`; the state root and the ledger are in a
# directory of their own; no `systemctl` runs.
#
# Catches: a clear that removes the files, leaves a record the next start reads
# as owed, skips the pin file, forgets the record or the restart, or reports
# before it is done; a clear that restarts a healthy agent; a clear that stops
# an agent while it runs a job, or reads the ledger only before the stop; a
# unit moved under a running agent or left stopped after a refused stop; a move
# that writes over an earlier kept file or goes on after a failed move; a clear
# that is not recorded and says it succeeded; a success reported for a host
# left without its agent; a wait that is one poll too long or too short.
# =============================================================================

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

from libc.at_calls import at_cwd, fchmodat, symlinkat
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


def _symlink(target: String, link: String) raises:
    """Makes `link` a symbolic link to `target`."""
    try:
        symlinkat(target, at_cwd(), link)
    except e:
        raise Error("test: symlink failed for '" + link + "': " + String(e))


def _chmod(path: String, mode: Int) raises:
    """Gives `path` exactly `mode`."""
    try:
        fchmodat(at_cwd(), path, mode)
    except e:
        raise Error("test: chmod failed for '" + path + "': " + String(e))


def _mode_of(path: String) raises -> Int:
    """The permission bits of `path` (a link is not followed)."""
    var facts = lstat(path)
    if not facts:
        raise Error("test: no such file: " + path)
    return facts.value().mode & 0o777


def _links_of(path: String) raises -> Int:
    """The number of names of the file at `path`."""
    var facts = lstat(path)
    if not facts:
        raise Error("test: no such file: " + path)
    return facts.value().link_count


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


def _polls(secs: UInt64) -> Int:
    """The reads of a wait of at most `secs`: the waits in polls, and one."""
    return Int((secs + POLL_SECS - 1) // POLL_SECS) + 1


def _record_text(kept: String, reason: String, taint: String) -> String:
    """The record of a clear by `ops.lead` at 1700000000: keys in byte order,
    as serde_json writes them, and a line feed."""
    return (
        "{\"by\":\"ops.lead\",\"cleared_at_unix_secs\":1700000000,\"kept\":["
        + kept
        + "],\"reason\":\""
        + reason
        + "\",\"taint\":"
        + taint
        + "}\n"
    )


def _residue_record() -> String:
    """The taint of `_residue` as the record holds it: keys in byte order."""
    return "{\"check\":\"process-as-job-user\",\"reason\":\"residue\",\"run_id\":\"r1\"}"


def _kept_json(file: String, kept_as: String) -> String:
    return "{\"file\":\"" + file + "\",\"kept_as\":\"" + kept_as + "\"}"


def test_clear_a_clear_keeps_every_file_aside_records_it_and_restarts_the_agent() raises:
    var rig = Rig()
    rig.taint(_residue())
    rig.pin()
    rig.owe("r1")
    rig.owe("r2.x")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)

    assert_equal(ran.status, 0)
    assert_equal(_show(units.log), _show(_stopped_and_started()))
    assert_equal(clock.pauses, 1)  # one wait while the unit was deactivating
    assert_equal(clock.odd, 0)
    var names = _args(
        String(LOCK_FILE),
        "owed.r1." + TAIL,
        "owed.r2.x." + TAIL,
        RECORD,
        "taint.json." + TAIL,
        "taint.pinned." + TAIL,
    )
    sort_strings(names)
    assert_equal(_show(rig.names()), _show(names))
    assert_true(rig.root().read_taint() is None)
    assert_equal(len(rig.root().owed()), 0)
    # Nothing was removed: the kept marker is the marker, byte for byte.
    assert_equal(_read(rig.state() + "/taint.json." + TAIL), _residue_json())
    assert_equal(_read(rig.state() + "/owed.r1." + TAIL), "r1")

    var kept = (
        _kept_json("owed-r1", "owed.r1." + TAIL)
        + ","
        + _kept_json("owed-r2.x", "owed.r2.x." + TAIL)
        + ","
        + _kept_json("taint.pinned", "taint.pinned." + TAIL)
        + ","
        + _kept_json("taint.json", "taint.json." + TAIL)
    )
    assert_equal(
        _read(rig.state() + "/" + RECORD),
        _record_text(kept, "the leftover process was a host daemon", _residue_record()),
    )
    var told = String(
        "cleared the taint (reason residue, check process-as-job-user, run r1) at 1700000000 by ops.lead: kept owed-r1 as owed.r1."
    )
    told += TAIL + ", owed-r2.x as owed.r2.x." + TAIL + ", taint.pinned as taint.pinned." + TAIL
    told += ", taint.json as taint.json." + TAIL
    told += "; reason: the leftover process was a host daemon; the lease server ends its record of the taint at the restarted agent's first heartbeat, except a host-job or host-unsafe taint, which stays until the operator's ClearHostTaint"
    assert_equal(ran.err, "js-agent clear-taint: " + told + "\n")
    assert_equal(ran.out, _line(told + "; recorded in " + RECORD) + "\n")


def test_clear_the_record_is_private_and_leaves_no_temporary_file() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 0)
    for name in rig.names():
        assert_false(name.endswith(".tmp"), name)
    assert_equal(_mode_of(rig.state() + "/" + RECORD), 0o600)
    # A move makes one name of the file, not two.
    assert_equal(_links_of(rig.state() + "/taint.json." + TAIL), 1)


def test_clear_an_untainted_host_is_left_alone() raises:
    var rig = Rig()
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)

    assert_equal(ran.status, 0)
    assert_equal(len(units.log), 0)
    assert_equal(clock.pauses, 0)
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE))))
    assert_equal(ran.err, "")
    assert_equal(
        ran.out,
        _line("the host is not tainted: there is no marker, pin file or owed record") + "\n",
    )


def test_clear_a_second_clear_finds_nothing_to_clear() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    var again = FakeUnits()
    var ran = _go(rig.args(List[String]()), again, clock)
    assert_equal(ran.status, 0)
    assert_equal(len(again.log), 0)
    assert_true("the host is not tainted" in ran.out)


def test_clear_a_run_that_lives_defers_the_clear_and_changes_nothing() raises:
    var rig = Rig()
    rig.taint(_residue())
    rig.lease("js-h1-r9")
    rig.lease("js-h1-r8")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)

    assert_equal(ran.status, 75)
    assert_equal(len(units.log), 0)
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE), MARKER_FILE)))
    var detail = "the agent holds a run that lives (lease js-h1-r8, js-h1-r9); nothing was changed"
    assert_equal(ran.out, _line(detail, "run_held", True) + "\n")
    assert_equal(ran.err, "js-agent clear-taint: run_held: " + detail + "\n")


def test_clear_one_lease_is_named_without_a_separator() raises:
    var rig = Rig()
    rig.owe("r1")
    rig.lease("only")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 75)
    assert_true("(lease only);" in ran.out)
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE), "owed-r1")))


def test_clear_a_lease_made_during_the_stop_starts_the_agent_again_and_defers() raises:
    var rig = Rig()
    rig.owe("r1")
    var units = FakeUnits(on_stop=rig.ledger() + "/js-h1-r3.json")
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)

    assert_equal(ran.status, 75)
    assert_true("\"reason\":\"run_held\"" in ran.out)
    assert_true("(lease js-h1-r3);" in ran.out)
    assert_equal(_show(units.log), _show(_stopped_and_started()))
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE), "owed-r1")))


def test_clear_a_unit_that_does_not_stop_fails_the_clear_with_nothing_moved() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits(stop_polls=-1)
    var clock = FakeClock()
    var ran = _go(rig.args(_args("--unit", "agent.service")), units, clock)

    assert_equal(ran.status, 1)
    var detail = "agent.service did not stop within 300s; nothing was moved and the unit is started again"
    assert_equal(ran.out, _line(detail, "stop_failed") + "\n")
    assert_equal(ran.err, "js-agent clear-taint: stop_failed: " + detail + "\n")
    assert_equal(clock.pauses, _polls(STOP_WAIT_SECS))
    assert_equal(clock.odd, 0)
    assert_equal(units.log[0], "stop agent.service")
    assert_equal(units.log[len(units.log) - 1], "start agent.service")
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE), MARKER_FILE)))


def test_clear_a_stop_that_is_refused_fails_the_clear_and_starts_the_unit_again() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits(fail_stop=True)
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_equal(
        ran.out,
        _line(
            "the stop of "
            + UNIT
            + " failed: systemctl: stop refused; nothing was moved and the unit is started again",
            "stop_failed",
        )
        + "\n",
    )
    assert_equal(_show(units.log), _show(_args("stop " + UNIT, "start " + UNIT)))
    assert_equal(clock.pauses, 0)
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE), MARKER_FILE)))


def test_clear_the_stop_wait_ends_at_the_last_poll() raises:
    # The wait reads the unit `_polls(STOP_WAIT_SECS)` times: a unit that is
    # down at the last read is down in time, one read later is too late.
    var last = _polls(STOP_WAIT_SECS) - 1
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits(stop_polls=last)
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    assert_equal(clock.pauses, last)

    var late_rig = Rig()
    late_rig.taint(_residue())
    var late = FakeUnits(stop_polls=last + 1)
    var late_clock = FakeClock()
    var ran = _go(late_rig.args(List[String]()), late, late_clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"stop_failed\"" in ran.out)
    assert_equal(late_clock.pauses, last + 1)
    assert_true(late_rig.has(MARKER_FILE))


def test_clear_a_unit_in_the_failed_state_counts_as_down() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits(stop_polls=0, down_state="failed")
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    assert_equal(clock.pauses, 0)
    assert_false(rig.has(MARKER_FILE))

    var other = Rig()
    other.taint(_residue())
    var active = FakeUnits(stop_polls=0, down_state="active")
    var active_clock = FakeClock()
    var ran = _go(other.args(List[String]()), active, active_clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"stop_failed\"" in ran.out)


def test_clear_a_taken_name_stops_the_clear_and_keeps_the_marker() raises:
    var rig = Rig()
    rig.taint(_residue())
    rig.owe("r1")
    var taken = rig.state() + "/taint.json." + TAIL
    _write(taken, "earlier")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)

    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"clear_failed\"" in ran.out)
    var detail = ran.out
    assert_true(
        "\"detail\":\"taint.json could not be kept as taint.json." + TAIL + ": " in detail
    )
    assert_true(
        "; kept owed-r1 as owed.r1." + TAIL + "; " + UNIT + " is left stopped: run the clear again once the cause is fixed\"" in detail
    )
    assert_equal(_read(taken), "earlier")
    assert_true(rig.has(MARKER_FILE))
    assert_true(rig.has("owed.r1." + TAIL))
    assert_false(rig.has("owed-r1"))
    var first_three = List[String]()
    for i in range(3):
        first_three.append(_stopped_and_started()[i])
    assert_equal(_show(units.log), _show(first_three))


def test_clear_a_first_move_that_fails_says_nothing_was_kept() raises:
    var rig = Rig()
    rig.taint(_residue())
    _write(rig.state() + "/taint.json." + TAIL, "earlier")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("; nothing was kept aside; " + UNIT + " is left stopped" in ran.out)
    assert_true(rig.has(MARKER_FILE))


def test_clear_a_record_that_cannot_be_written_fails_the_clear_but_starts_the_agent() raises:
    var rig = Rig()
    rig.taint(_residue())
    _write(rig.state() + "/" + RECORD + ".tmp", "")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)

    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"record_failed\"" in ran.out)
    assert_true(
        "\"detail\":\"cleared the taint (reason residue, check process-as-job-user, run r1) at 1700000000 by ops.lead: kept taint.json as"
        in ran.out
    )
    assert_true("; the record: " + RECORD + ": " in ran.out)
    assert_true("js-agent clear-taint: record_failed: " in ran.err)
    assert_equal(_show(units.log), _show(_stopped_and_started()))
    assert_false(rig.has(MARKER_FILE))
    assert_false(rig.has(RECORD))
    assert_equal(_read(rig.state() + "/" + RECORD + ".tmp"), "")


def test_clear_a_start_that_is_refused_fails_a_clear_that_stands() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits(fail_start=True)
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"start_failed\"" in ran.out)
    assert_true(
        "; " + UNIT + " did not start: systemctl: start refused\"" in ran.out
    )
    assert_false(rig.has(MARKER_FILE))
    assert_true(rig.has(RECORD))
    # A refused start is not polled.
    assert_equal(units.log[len(units.log) - 1], "start " + UNIT)
    assert_equal(clock.pauses, 1)
    assert_equal(_count(ran.err, "js-agent clear-taint: "), 2)


def test_clear_a_unit_not_active_within_the_wait_fails_a_clear_that_stands() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits(start_polls=-1)
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"start_failed\"" in ran.out)
    assert_true(
        "; " + UNIT + " did not start: not active within " + String(START_WAIT_SECS) + "s\"" in ran.out
    )
    # One pause while the unit stopped, and one after each read that found it
    # not active.
    assert_equal(clock.pauses, 1 + _polls(START_WAIT_SECS))
    assert_equal(clock.odd, 0)
    assert_false(rig.has(MARKER_FILE))


def test_clear_the_start_wait_ends_at_the_last_poll() raises:
    var last = _polls(START_WAIT_SECS) - 1
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits(start_polls=last)
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    assert_equal(clock.pauses, 1 + last)

    var late_rig = Rig()
    late_rig.taint(_residue())
    var late = FakeUnits(start_polls=last + 1)
    var late_clock = FakeClock()
    var ran = _go(late_rig.args(List[String]()), late, late_clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"start_failed\"" in ran.out)


def test_clear_a_unit_that_does_not_start_after_a_deferral_does_not_hide_the_deferral() raises:
    # A deferred clear whose unit then does not start is still deferred: the
    # failure to start replaces only a success.
    var rig = Rig()
    rig.owe("r1")
    var units = FakeUnits(fail_start=True, on_stop=rig.ledger() + "/js-h1-r3.json")
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 75)
    assert_true("\"reason\":\"run_held\"" in ran.out)
    assert_true("\"retry_after_secs\":300" in ran.out)


def test_clear_the_given_unit_is_the_one_stopped_and_started() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(_args("--unit", "other.service")), units, clock)
    assert_equal(ran.status, 0)
    assert_equal(units.log[0], "stop other.service")
    for call in units.log:
        assert_true(call.endswith(" other.service"), call)


def test_clear_a_marker_that_cannot_be_read_is_cleared_and_recorded_as_read() raises:
    var rig = Rig()
    _write(rig.state() + "/" + MARKER_FILE, "not json")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 0)
    assert_true(
        "cleared the taint (reason marker-unreadable, check none, run none)" in ran.out
    )
    var record = _read(rig.state() + "/" + RECORD)
    assert_true(
        "\"taint\":{\"reason\":\"marker-unreadable\"}" in record
    )
    assert_equal(_read(rig.state() + "/taint.json." + TAIL), "not json")


def test_clear_a_pin_file_with_the_marker_is_kept_before_it() raises:
    var rig = Rig()
    rig.taint(_residue())
    rig.pin()
    var units = FakeUnits()
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    var record = _read(rig.state() + "/" + RECORD)
    var kept = (
        _kept_json("taint.pinned", "taint.pinned." + TAIL)
        + ","
        + _kept_json("taint.json", "taint.json." + TAIL)
    )
    assert_equal(
        record,
        _record_text(kept, "the leftover process was a host daemon", _residue_record()),
    )


def test_clear_owed_records_alone_are_cleared_with_the_unit_stopped_and_started() raises:
    var rig = Rig()
    rig.owe("r1")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 0)
    assert_equal(_show(units.log), _show(_stopped_and_started()))
    assert_true("cleared the taint (no marker) at 1700000000 by ops.lead: kept owed-r1 as owed.r1." + TAIL in ran.out)
    var record = _read(rig.state() + "/" + RECORD)
    assert_true("\"taint\":null}" in record)
    assert_equal(len(rig.root().owed()), 0)


def test_clear_a_marker_that_is_a_dangling_link_is_kept_aside_as_a_link() raises:
    # The state root is the caller's own, so a name it cannot look up is not
    # there; a link, dangling or not, is there and is kept.
    var rig = Rig()
    _symlink("nowhere", rig.state() + "/" + MARKER_FILE)
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 0)
    assert_equal(_show(units.log), _show(_stopped_and_started()))
    assert_false(rig.has_link(MARKER_FILE))
    assert_true(rig.has_link("taint.json." + TAIL))


def test_clear_the_stamp_is_the_second_the_clock_is_in() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock(1_999)
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    assert_true(rig.has("taint.json.cleared-1-by-ops.lead"))
    assert_true(rig.has("taint.cleared-1-by-ops.lead.json"))


def test_clear_a_reason_is_recorded_escaped_as_json() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    var args = rig.args(List[String]())
    args[3] = String("said \"hi\" \\ and left é")
    var ran = _go(args, units, clock)
    assert_equal(ran.status, 0)
    var record = _read(rig.state() + "/" + RECORD)
    assert_true("\"reason\":\"said \\\"hi\\\" \\\\ and left é\"" in record)
    assert_true(record.endswith("}\n"))
    assert_equal(_count(record, "\n"), 1)


def main() raises:
    test_clear_a_clear_keeps_every_file_aside_records_it_and_restarts_the_agent()
    test_clear_the_record_is_private_and_leaves_no_temporary_file()
    test_clear_an_untainted_host_is_left_alone()
    test_clear_a_second_clear_finds_nothing_to_clear()
    test_clear_a_run_that_lives_defers_the_clear_and_changes_nothing()
    test_clear_one_lease_is_named_without_a_separator()
    test_clear_a_lease_made_during_the_stop_starts_the_agent_again_and_defers()
    test_clear_a_unit_that_does_not_stop_fails_the_clear_with_nothing_moved()
    test_clear_a_stop_that_is_refused_fails_the_clear_and_starts_the_unit_again()
    test_clear_the_stop_wait_ends_at_the_last_poll()
    test_clear_a_unit_in_the_failed_state_counts_as_down()
    test_clear_a_taken_name_stops_the_clear_and_keeps_the_marker()
    test_clear_a_first_move_that_fails_says_nothing_was_kept()
    test_clear_a_record_that_cannot_be_written_fails_the_clear_but_starts_the_agent()
    test_clear_a_start_that_is_refused_fails_a_clear_that_stands()
    test_clear_a_unit_not_active_within_the_wait_fails_a_clear_that_stands()
    test_clear_the_start_wait_ends_at_the_last_poll()
    test_clear_a_unit_that_does_not_start_after_a_deferral_does_not_hide_the_deferral()
    test_clear_the_given_unit_is_the_one_stopped_and_started()
    test_clear_a_marker_that_cannot_be_read_is_cleared_and_recorded_as_read()
    test_clear_a_pin_file_with_the_marker_is_kept_before_it()
    test_clear_owed_records_alone_are_cleared_with_the_unit_stopped_and_started()
    test_clear_a_marker_that_is_a_dangling_link_is_kept_aside_as_a_link()
    test_clear_the_stamp_is_the_second_the_clock_is_in()
    test_clear_a_reason_is_recorded_escaped_as_json()
    print("test_clear_taint: PASS")
