# =============================================================================
# test_clear_refusals.mojo: what `js-agent clear-taint` refuses besides its
# flags (js_agent_admin.clear_taint).
#
# Ports the tests of crates/js-agent/src/clear_taint/tests.rs and
# crates/js-agent/tests/agent/clear_taint.rs that refuse: the lock, a state
# root that others may enter or that is not a directory, more owed records
# than the agent reads, a ledger that is not there or not a directory, a host
# job's taint, a stale pin file alone, the spelling of the reason tokens, and
# the verb on the machine's own wiring over a host with nothing to clear. It
# adds the boundary of 1024 owed records, the ledger's place beside the scratch
# root, and the order of the checks.
#
# Catches: two clears that move the same files at once, a state root a job's
# user could write, a limit off by one, a mistyped scratch root read as an
# agent with no run (which would stop an agent that runs jobs), a clear that
# puts a host a job could change at will back in service, a clear that
# restarts a healthy agent for a stale pin file, and a reason token the updater
# would read as none.
# =============================================================================

from hostkeeper_hook import is_reason_token

from js_agent_admin.clear_keep import ClearError
from js_agent_admin.clear_taint import (
    LEDGER_DIR,
    MAX_REASON,
    RETRY_AFTER_SECS,
    VERB,
    ClearLock,
    ClearToken,
    all_tokens,
    ledger_of,
    leases,
    open_state_root,
    run_system,
)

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


def _kept_pair(file: String, kept_as: String) -> String:
    return "{\"file\":\"" + file + "\",\"kept_as\":\"" + kept_as + "\"}"


def test_clear_a_held_lock_refuses_a_second_clear() raises:
    var rig = Rig()
    rig.taint(_residue())
    var held = ClearLock.try_take(rig.state())
    assert_true(Bool(held))
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_equal(ran.out, _line("another clear holds " + String(LOCK_FILE), "locked") + "\n")
    assert_equal(ran.err, "js-agent clear-taint: locked: another clear holds " + String(LOCK_FILE) + "\n")
    assert_equal(len(units.log), 0)
    assert_true(rig.has(MARKER_FILE))
    # The second clear is not told it holds nothing: the lock is released
    # when its holder lets go, and the clear then runs.
    held.value().release()
    var again = _go(rig.args(List[String]()), units, clock)
    assert_equal(again.status, 0)
    assert_false(rig.has(MARKER_FILE))


def test_clear_the_lock_is_taken_once_and_released() raises:
    var rig = Rig()
    var first = ClearLock.try_take(rig.state())
    assert_true(Bool(first))
    assert_true(rig.has(String(LOCK_FILE)))
    assert_true(ClearLock.try_take(rig.state()) is None)
    first.value().release()
    var second = ClearLock.try_take(rig.state())
    assert_true(Bool(second))
    second.value().release()


def test_clear_a_lock_that_cannot_be_opened_is_a_state_root_that_cannot_be_used() raises:
    var rig = Rig()
    mkdir(rig.state() + "/" + String(LOCK_FILE), 0o700)
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"state_invalid\"" in ran.out)
    assert_true("\"detail\":\"" + String(LOCK_FILE) + ": " in ran.out)
    assert_equal(len(units.log), 0)
    var raised = False
    try:
        _ = ClearLock.try_take(rig.state())
    except e:
        raised = True
        assert_true(e.message.byte_length() > 0)
    assert_true(raised)


def test_clear_a_state_root_others_may_enter_fails_the_clear() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    for mode in [0o750, 0o710, 0o705, 0o770, 0o777, 0o701]:
        _chmod(rig.state(), mode)
        var ran = _go(rig.args(List[String]()), units, clock)
        assert_equal(ran.status, 1, String(mode))
        assert_equal(
            ran.out,
            _line("--state-root: group and others must have no permission", "state_invalid") + "\n",
        )
    assert_equal(len(units.log), 0)
    # Owner-only modes, whatever their bits, are private.
    _chmod(rig.state(), 0o500)
    var held = open_state_root(rig.state())
    assert_equal(held.path, rig.state())
    _chmod(rig.state(), 0o700)


def test_clear_a_state_root_that_is_missing_or_not_a_directory_is_refused_by_the_flag() raises:
    var rig = Rig()
    var units = FakeUnits()
    var clock = FakeClock()
    var missing = rig.dir + "/absent"
    var args = rig.args(List[String]())
    args[7] = missing
    var ran = _go(args, units, clock)
    assert_equal(ran.status, 1)
    assert_equal(ran.out, _line("--state-root: cannot read the directory", "state_invalid") + "\n")

    var plain = rig.dir + "/plain"
    _write(plain, "")
    args[7] = plain
    ran = _go(args, units, clock)
    assert_equal(ran.out, _line("--state-root: not a directory (a link is not accepted)", "state_invalid") + "\n")

    var link = rig.dir + "/link"
    _symlink(rig.state(), link)
    args[7] = link
    ran = _go(args, units, clock)
    assert_equal(ran.status, 1)
    assert_equal(ran.out, _line("--state-root: not a directory (a link is not accepted)", "state_invalid") + "\n")
    assert_equal(len(units.log), 0)
    assert_false(rig.has(String(LOCK_FILE)))
    assert_equal(
        ran.err,
        "js-agent clear-taint: state_invalid: --state-root: not a directory (a link is not accepted)\n",
    )


def test_clear_more_owed_records_than_the_agent_reads_fail_the_clear() raises:
    var rig = Rig()
    for n in range(1025):
        _write(rig.state() + "/owed-r" + String(n), "")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_equal(
        ran.out,
        _line("the owed records: more than 1024 records of owed checks", "state_invalid") + "\n",
    )
    assert_equal(len(units.log), 0)
    assert_true(rig.has("owed-r0"))


def test_clear_exactly_as_many_owed_records_as_the_agent_reads_are_cleared() raises:
    var rig = Rig()
    for n in range(1024):
        _write(rig.state() + "/owed-r" + String(n), "")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 0)
    assert_equal(len(rig.root().owed()), 0)
    assert_true(rig.has("owed.r1023." + TAIL))


def test_clear_a_ledger_that_is_not_there_fails_the_clear() raises:
    var rig = Rig()
    rig.taint(_residue())
    rmdir(rig.ledger())
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"state_invalid\"" in ran.out)
    assert_true("\"detail\":\"the ledger " + rig.ledger() + ": " in ran.out)
    assert_equal(len(units.log), 0)
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE), MARKER_FILE)))


def test_clear_a_ledger_that_is_not_a_directory_fails_the_clear() raises:
    var rig = Rig()
    rig.taint(_residue())
    rmdir(rig.ledger())
    _write(rig.ledger(), "not a directory")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"state_invalid\"" in ran.out)
    assert_true("\"detail\":\"the ledger " + rig.ledger() + ": " in ran.out)
    assert_equal(len(units.log), 0)
    assert_true(rig.has(MARKER_FILE))


def test_clear_the_ledger_is_in_the_store_beside_the_scratch_root() raises:
    assert_equal(ledger_of("/var/lib/js-agent/scratch/runs"), "/var/lib/js-agent/scratch/oci/" + String(LEDGER_DIR))
    assert_equal(ledger_of("/a/b/runs/"), "/a/b/oci/oci-labels")
    assert_equal(ledger_of("/runs"), "/oci/oci-labels")
    assert_equal(ledger_of("/"), "/oci/oci-labels")
    assert_equal(ledger_of("runs"), "oci/oci-labels")
    assert_equal(String(LEDGER_DIR), "oci-labels")


def test_clear_the_leases_are_the_sidecars_sorted() raises:
    var rig = Rig()
    assert_equal(len(leases(rig.ledger())), 0)
    rig.lease("js-h1-r9")
    rig.lease("js-h1-r10")
    rig.lease("a")
    _write(rig.ledger() + "/notes.txt", "")
    _write(rig.ledger() + "/js-h1-r2.json.tmp", "")
    assert_equal(_show(leases(rig.ledger())), _show(_args("a", "js-h1-r10", "js-h1-r9")))
    var raised = False
    try:
        _ = leases(rig.dir + "/absent")
    except e:
        raised = True
        assert_true(e.message.byte_length() > 0)
    assert_true(raised)


def test_clear_a_host_jobs_taint_is_refused() raises:
    var rig = Rig()
    rig.taint(Taint(String("host-job"), Optional[String]("r1"), None))
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    var detail = "the taint is a host job's: the machine is reimaged, not cleared (docs/runbooks/host-jobs.md); nothing was done"
    assert_equal(ran.out, _line(detail, "host_job") + "\n")
    assert_equal(ran.err, "js-agent clear-taint: host_job: " + detail + "\n")
    assert_equal(len(units.log), 0)
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE), MARKER_FILE)))


def test_clear_a_host_jobs_taint_is_refused_before_a_lease_or_a_pin_file_is_looked_at() raises:
    var rig = Rig()
    rig.taint(Taint(String("host-job"), None, None))
    rig.pin()
    rig.owe("r1")
    rig.lease("js-h1-r9")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"host_job\"" in ran.out)
    assert_equal(len(units.log), 0)
    assert_true(rig.has(MARKER_FILE))
    assert_true(rig.has(String(PIN_FILE)))
    assert_true(rig.has("owed-r1"))


def test_clear_a_taint_that_only_names_host_job_in_its_run_is_not_a_host_jobs() raises:
    var rig = Rig()
    rig.taint(Taint(String("residue"), Optional[String]("host-job"), Optional[String]("host-job")))
    var units = FakeUnits()
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)


def test_clear_a_stale_pin_file_is_kept_aside_without_touching_the_agent() raises:
    var rig = Rig()
    rig.pin()
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 0)
    assert_equal(len(units.log), 0)
    assert_equal(clock.pauses, 0)
    var names = _args(String(LOCK_FILE), RECORD, "taint.pinned." + TAIL)
    sort_strings(names)
    assert_equal(_show(rig.names()), _show(names))
    assert_true(
        ran.out.find(
            "\"detail\":\"cleared the taint (no marker) at 1700000000 by ops.lead: kept taint.pinned as taint.pinned."
            + TAIL
        ).or_else(-1)
        >= 0
    )
    assert_true(ran.err.startswith("js-agent clear-taint: cleared the taint (no marker)"))
    assert_equal(_count(ran.err, "\n"), 1)
    assert_equal(
        _read(rig.state() + "/" + RECORD),
        "{\"by\":\"ops.lead\",\"cleared_at_unix_secs\":1700000000,\"kept\":["
        + _kept_pair("taint.pinned", "taint.pinned." + TAIL)
        + "],\"reason\":\"the leftover process was a host daemon\",\"taint\":null}\n",
    )
    assert_equal(_read(rig.state() + "/taint.pinned." + TAIL), _residue_json())


def test_clear_a_stale_pin_file_is_cleared_whatever_the_ledger_holds() raises:
    # The agent is not stopped for it, so a lease or a missing ledger does not
    # matter.
    var rig = Rig()
    rig.pin()
    rig.lease("js-h1-r9")
    var units = FakeUnits()
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    assert_equal(len(units.log), 0)

    var other = Rig()
    other.pin()
    rmdir(other.ledger())
    assert_equal(_go(other.args(List[String]()), units, clock).status, 0)
    assert_false(other.has(String(PIN_FILE)))


def test_clear_a_pin_file_with_a_taken_name_fails_and_stays() raises:
    var rig = Rig()
    rig.pin()
    _write(rig.state() + "/taint.pinned." + TAIL, "earlier")
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(rig.args(List[String]()), units, clock)
    assert_equal(ran.status, 1)
    assert_true("\"reason\":\"clear_failed\"" in ran.out)
    assert_true(
        "\"detail\":\"taint.pinned could not be kept as taint.pinned." + TAIL + ": " in ran.out
    )
    assert_true(rig.has(String(PIN_FILE)))
    assert_equal(len(units.log), 0)
    assert_equal(_read(rig.state() + "/taint.pinned." + TAIL), "earlier")


def test_clear_a_pin_file_with_an_owed_record_is_a_clear_of_the_agent() raises:
    var rig = Rig()
    rig.pin()
    rig.owe("r1")
    var units = FakeUnits()
    var clock = FakeClock()
    assert_equal(_go(rig.args(List[String]()), units, clock).status, 0)
    assert_equal(_show(units.log), _show(_stopped_and_started()))


def test_clear_every_token_is_a_reason_the_updater_takes_and_is_spelled_so() raises:
    var spelled = _args(
        "bad_args",
        "state_invalid",
        "locked",
        "host_job",
        "run_held",
        "stop_failed",
        "clear_failed",
        "record_failed",
        "start_failed",
    )
    var tokens = all_tokens()
    assert_equal(len(tokens), len(spelled))
    for i in range(len(tokens)):
        assert_equal(String(tokens[i].as_str()), spelled[i])
        assert_true(is_reason_token(String(tokens[i].as_str())))
    assert_true(ClearToken.BAD_ARGS == tokens[0])
    assert_true(ClearToken.START_FAILED == tokens[8])
    assert_false(ClearToken.LOCKED == ClearToken.HOST_JOB)


def test_clear_the_constants_are_the_rust_ones() raises:
    assert_equal(String(VERB), "clear-taint")
    assert_equal(String(LOCK_FILE), "clear-taint.lock")
    assert_equal(String(PIN_FILE), "taint.pinned")
    assert_equal(STOP_WAIT_SECS, 300)
    assert_equal(RETRY_AFTER_SECS, 300)
    assert_equal(MAX_REASON, 512)


def test_clear_the_machines_verb_leaves_an_untainted_host_alone() raises:
    var rig = Rig()
    var out = String()
    var err = String()
    var status = run_system(rig.args(List[String]()), out, err)
    assert_equal(status, 0)
    assert_true("the host is not tainted" in out)
    assert_equal(err, "")
    assert_equal(_show(rig.names()), _show(_args(String(LOCK_FILE))))


def test_clear_the_machines_verb_refuses_a_bad_command_line_without_a_unit_manager() raises:
    var out = String()
    var err = String()
    var status = run_system(_args("js-agent", "clear-taint", "--by", "ops"), out, err)
    assert_equal(status, 1)
    assert_true("\"reason\":\"bad_args\"" in out)


def main() raises:
    test_clear_a_held_lock_refuses_a_second_clear()
    test_clear_the_lock_is_taken_once_and_released()
    test_clear_a_lock_that_cannot_be_opened_is_a_state_root_that_cannot_be_used()
    test_clear_a_state_root_others_may_enter_fails_the_clear()
    test_clear_a_state_root_that_is_missing_or_not_a_directory_is_refused_by_the_flag()
    test_clear_more_owed_records_than_the_agent_reads_fail_the_clear()
    test_clear_exactly_as_many_owed_records_as_the_agent_reads_are_cleared()
    test_clear_a_ledger_that_is_not_there_fails_the_clear()
    test_clear_a_ledger_that_is_not_a_directory_fails_the_clear()
    test_clear_the_ledger_is_in_the_store_beside_the_scratch_root()
    test_clear_the_leases_are_the_sidecars_sorted()
    test_clear_a_host_jobs_taint_is_refused()
    test_clear_a_host_jobs_taint_is_refused_before_a_lease_or_a_pin_file_is_looked_at()
    test_clear_a_taint_that_only_names_host_job_in_its_run_is_not_a_host_jobs()
    test_clear_a_stale_pin_file_is_kept_aside_without_touching_the_agent()
    test_clear_a_stale_pin_file_is_cleared_whatever_the_ledger_holds()
    test_clear_a_pin_file_with_a_taken_name_fails_and_stays()
    test_clear_a_pin_file_with_an_owed_record_is_a_clear_of_the_agent()
    test_clear_every_token_is_a_reason_the_updater_takes_and_is_spelled_so()
    test_clear_the_constants_are_the_rust_ones()
    test_clear_the_machines_verb_leaves_an_untainted_host_alone()
    test_clear_the_machines_verb_refuses_a_bad_command_line_without_a_unit_manager()
    print("test_clear_refusals: PASS")
