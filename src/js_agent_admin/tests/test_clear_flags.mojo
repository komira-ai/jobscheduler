# =============================================================================
# test_clear_flags.mojo: the flags of `js-agent clear-taint`
# (js_agent_admin.clear_taint.run and check_reason).
#
# Ports the flag cases of crates/js-agent/src/clear_taint/tests.rs: every rule
# of `--by` and `--reason` with the exact text of its refusal, a missing and an
# unknown flag, the longest operator and reason taken, and `--help`. It adds
# the byte and control-character boundaries of the reason, the order of the two
# checks and the repeated flag.
#
# Catches: a name that escapes the state root or breaks the kept names, a
# record that carries a line break, a limit off by one (64 and 512 bytes), a
# reason measured in characters instead of bytes, a check done after a change
# (the lock file, a unit call), and a help that no longer says what the page
# and the packaged unit rely on.
# =============================================================================

from js_agent_admin.clear_taint import MAX_REASON, check_reason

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


def _rep(text: String, n: Int) -> String:
    """`text` written `n` times."""
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _flag_line(by: String, reason: String, state: String) -> List[String]:
    """A command line whose `--by` and `--reason` are given in the attached
    form, so a value that starts with `-` is a value."""
    return _args("js-agent", "clear-taint", "--by=" + by, "--reason=" + reason, "--state-root", state)


def _refused_with(var args: List[String], rule: String, mut units: FakeUnits) raises:
    var clock = FakeClock()
    var ran = _go(args, units, clock)
    assert_equal(ran.status, 1)
    assert_equal(ran.out, _line(rule, "bad_args") + "\n")
    assert_equal(ran.err, "js-agent clear-taint: bad_args: " + rule + "\n")
    assert_equal(len(units.log), 0)


def test_clear_the_flags_are_checked_before_anything_is_done() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var by_rule = String("--by: 1 to 64 of A-Z a-z 0-9 . _ @ -, not starting with . or -")
    var reason_rule = String("--reason: 1 to 512 bytes with no control character")
    var bys = _args("", _rep("a", 65), ".hidden", "-dash", "a/b", "a b", "café", "ops", "ops", "ops")
    var reasons = _args("fine", "fine", "fine", "fine", "fine", "fine", "fine", "", _rep("r", MAX_REASON + 1), "two\nlines")
    var rules = _args(by_rule, by_rule, by_rule, by_rule, by_rule, by_rule, by_rule, reason_rule, reason_rule, reason_rule)
    for i in range(len(bys)):
        _refused_with(_flag_line(bys[i], reasons[i], rig.state()), rules[i], units)
    # Nothing was done: not even the lock, which comes after the flags.
    assert_equal(_show(rig.names()), _show(_args(MARKER_FILE)))


def test_clear_the_operator_is_judged_before_the_reason() raises:
    var rig = Rig()
    var units = FakeUnits()
    _refused_with(
        _flag_line("", "", rig.state()),
        "--by: 1 to 64 of A-Z a-z 0-9 . _ @ -, not starting with . or -",
        units,
    )


def test_clear_a_reason_is_judged_by_bytes_and_by_control_characters() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var reason_rule = String("--reason: 1 to 512 bytes with no control character")
    # 257 two-byte characters are 514 bytes.
    _refused_with(_flag_line("ops", _rep("é", 257), rig.state()), reason_rule, units)
    _refused_with(_flag_line("ops", "tab\there", rig.state()), reason_rule, units)
    _refused_with(_flag_line("ops", "del" + chr(0x7F), rig.state()), reason_rule, units)
    _refused_with(_flag_line("ops", "next" + chr(0x85) + "line", rig.state()), reason_rule, units)
    check_reason(_rep("é", 256))
    check_reason("a" + chr(0xA0) + "b")
    check_reason("r")
    check_reason(_rep("r", MAX_REASON))


def test_clear_the_longest_operator_and_reason_are_taken() raises:
    var rig = Rig()
    rig.owe("r1")
    var by = _rep("b", 64)
    var reason = _rep("r", MAX_REASON)
    var args = _args("js-agent", "clear-taint", "--by", by, "--reason", reason)
    args.append("--state-root")
    args.append(rig.state())
    args.append("--scratch-root")
    args.append(rig.scratch())
    var units = FakeUnits()
    var clock = FakeClock()
    var ran = _go(args, units, clock)
    assert_equal(ran.status, 0)
    assert_true(rig.has("taint.cleared-1700000000-by-" + by + ".json"))
    assert_true(rig.has("owed.r1.cleared-1700000000-by-" + by))


def test_clear_every_byte_an_operator_may_hold_is_taken() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    var args = rig.args(List[String]())
    args[5] = String("A-z_0.9@x-")
    var ran = _go(args, units, clock)
    assert_equal(ran.status, 0)
    assert_true(rig.has("taint.json.cleared-1700000000-by-A-z_0.9@x-"))


def test_clear_a_missing_unknown_or_repeated_flag_is_bad_args() raises:
    var rig = Rig()
    rig.taint(_residue())
    var units = FakeUnits()
    var clock = FakeClock()
    var missing = _go(_args("js-agent", "clear-taint", "--by", "ops"), units, clock)
    assert_equal(missing.status, 1)
    assert_true("\"reason\":\"bad_args\"" in missing.out)
    assert_true("--reason" in missing.out)
    var no_by = _go(_args("js-agent", "clear-taint", "--reason", "x"), units, clock)
    assert_equal(no_by.status, 1)
    assert_true("--by" in no_by.out)
    var unknown = _go(rig.args(_args("--force")), units, clock)
    assert_equal(unknown.status, 1)
    assert_true("--force" in unknown.out)
    assert_true("\"reason\":\"bad_args\"" in unknown.out)
    var version = _go(_args("js-agent", "clear-taint", "--version"), units, clock)
    assert_equal(version.status, 1)
    assert_true("--version" in version.out)
    var twice = _go(rig.args(_args("--unit", "a.service", "--unit", "b.service")), units, clock)
    assert_equal(twice.status, 1)
    assert_true("--unit" in twice.out)
    var stray = _go(rig.args(_args("extra")), units, clock)
    assert_equal(stray.status, 1)
    assert_true("extra" in stray.out)
    var dangling = _go(_args("js-agent", "clear-taint", "--by", "ops", "--reason"), units, clock)
    assert_equal(dangling.status, 1)
    assert_true("--reason" in dangling.out)
    # The detail is on standard error too, as the failure line names it.
    assert_true(missing.err.startswith("js-agent clear-taint: bad_args: "))
    assert_true(missing.err.endswith("\n"))
    assert_equal(len(units.log), 0)
    assert_true(rig.has(MARKER_FILE))
    assert_false(rig.has(String(LOCK_FILE)))


def test_clear_help_prints_the_help_and_succeeds() raises:
    var units = FakeUnits()
    var clock = FakeClock()
    for flag in _args("--help", "-h"):
        var ran = _go(_args("js-agent", "clear-taint", flag), units, clock)
        assert_equal(ran.status, 0)
        assert_equal(ran.err, "")
        assert_false("\"class\"" in ran.out)
        assert_true(
            ran.out.startswith(
                "Clears the agent's taint: keeps the marker, the pin file and the owed records aside, records the clear and restarts the agent\n"
            )
        )
        assert_true(
            "Usage: js-agent clear-taint [OPTIONS] --reason <TEXT> --by <OPERATOR>" in ran.out
        )
        assert_true("--reason <TEXT>" in ran.out)
        assert_true("--by <OPERATOR>" in ran.out)
        assert_true("--state-root <DIR>" in ran.out)
        assert_true("--scratch-root <DIR>" in ran.out)
        assert_true("--unit <NAME>" in ran.out)
        assert_true("[default: /var/lib/js-agent/state]" in ran.out)
        assert_true("[default: /var/lib/js-agent/scratch/runs]" in ran.out)
        assert_true("[default: js-agent-crun.service]" in ran.out)
        assert_false("--version" in ran.out)
        assert_true(
            "Why the taint is cleared, for the record: what was found and why the host is clean (at most 512 bytes, no control characters)"
            in ran.out
        )
        assert_true(
            "Who clears it, for the record and the names the files are kept under: 1 to 64 of `A-Z a-z 0-9 . _ @ -`, not starting with `.` or `-`"
            in ran.out
        )
        assert_true("The agent's state root (its `--state-root`)" in ran.out)
        assert_true(
            "The agent's scratch root (its `--scratch-root`): the crun ledger is in the store beside it"
            in ran.out
        )
        assert_true("The agent's unit, stopped and started again" in ran.out)
    assert_equal(len(units.log), 0)


def main() raises:
    test_clear_the_flags_are_checked_before_anything_is_done()
    test_clear_the_operator_is_judged_before_the_reason()
    test_clear_a_reason_is_judged_by_bytes_and_by_control_characters()
    test_clear_the_longest_operator_and_reason_are_taken()
    test_clear_every_byte_an_operator_may_hold_is_taken()
    test_clear_a_missing_unknown_or_repeated_flag_is_bad_args()
    test_clear_help_prints_the_help_and_succeeds()
    print("test_clear_flags: PASS")
