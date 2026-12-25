# =============================================================================
# test_heartbeat_check.mojo: the rules `Heartbeat.validate` holds a heartbeat
# to, and `check_providers_down` (heartbeat.mojo).
#
# Ports the check parts of crates/js-agent-wire/tests/hostile_heartbeat.rs,
# providers_down.rs, beat_seq_and_process.rs, held_memory.rs and
# log_fields.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.check import At
from js_wire.error import Rule, ValidationError
from js_wire.heartbeat import Heartbeat, check_providers_down
from js_wire.held import HeldRun
from js_wire.limits import (
    MAX_CAPABILITIES,
    MAX_DETAIL_LEN,
    MAX_DISK_GIB,
    MAX_HELD,
    MAX_PROVIDER_NAME_LEN,
    MAX_RESULTS,
    MAX_SESSION_LEN,
    MAX_TAINT_TEXT_LEN,
)
from js_wire.log_sink import LogGrantState
from js_wire.per_job import HeldJob
from js_wire.refusal import INVALID_HEARTBEAT
from js_wire.run_result import ExclusiveRefusal, RefusalReason, RunResult, Taint
from js_wire.vocab import HeldState, Outcome, Phase


def _long(n: Int) -> String:
    return String("x") * n


def _result() -> RunResult:
    return RunResult(
        "run-1", "1-1", Outcome.TimedOut, Optional[Int32](Int32(137)), Optional[String](String("wall limit")), None
    )


def _beat() -> Heartbeat:
    var b = Heartbeat("mac-01", 3, "s3cret-0", Phase.Draining)
    b.held.append(HeldRun("run-1", HeldState.ExitedUnacked))
    b.results.append(_result())
    b.taint = Taint("cleanup-failed", Optional[String](String("run-1")), Optional[String](String("new_mount")))
    return b^


def _error(b: Heartbeat) -> Optional[ValidationError]:
    try:
        b.validate()
    except e:
        return e
    return None


def _expect(b: Heartbeat, field: String, rule: Rule) raises:
    var got = _error(b)
    assert_true(Bool(got), field + ": accepted")
    var e = got.value()
    assert_equal(e.field, field)
    assert_true(e.rule == rule, field + ": rule " + String(e.rule))
    assert_equal(e.code, INVALID_HEARTBEAT)


def _down_error(at: At, down: List[String]) -> Optional[ValidationError]:
    try:
        check_providers_down(at, down)
    except e:
        return e
    return None


def _one(name: String) -> List[String]:
    var out = List[String]()
    out.append(name)
    return out^


def _held(id: String) -> HeldRun:
    return HeldRun(id, HeldState.Starting)


def _job(id: String) -> HeldJob:
    return HeldJob(id, HeldState.Running, None, None)


def test_a_good_heartbeat_validates() raises:
    """The heartbeat of the shared builder, and one with only the required
    members, pass."""
    _beat().validate()
    Heartbeat("a", 0, "", Phase.Serving).validate()


def test_heartbeat_session_is_bounded() raises:
    """A session with a character outside `[A-Za-z0-9._-]`, a leading dot or
    more than the cap is refused as an invalid heartbeat; one at the cap and
    an empty one pass."""
    var _bads: List[String] = ["a b", "a\n", ".lead", "caf\u00e9"]
    for bad in _bads:
        var b = _beat()
        b.session = bad
        var e = _error(b).value()
        assert_equal(e.field, "session")
        assert_equal(e.code, INVALID_HEARTBEAT)
    var b = _beat()
    b.session = _long(MAX_SESSION_LEN + 1)
    _expect(b, "session", Rule.TooLong)
    b.session = _long(MAX_SESSION_LEN)
    b.validate()
    b.session = ""
    b.validate()


def test_heartbeat_host_id_is_bounded() raises:
    """A host id that is a path, upper case, empty or a megabyte is refused on
    `host_id`."""
    var _bads: List[String] = ["", "A\0", "../x", "Upper", _long(1 << 20)]
    for bad in _bads:
        var b = _beat()
        b.host_id = bad
        var e = _error(b).value()
        assert_equal(e.field, "host_id")
        assert_equal(e.code, INVALID_HEARTBEAT)


def test_heartbeat_held_is_bounded_and_distinct() raises:
    """Held runs over the cap, a bad run id and a repeated one are refused; the
    cap passes."""
    var b = _beat()
    b.held = List[HeldRun]()
    for i in range(MAX_HELD + 1):
        b.held.append(_held("r" + String(i)))
    _expect(b, "held", Rule.TooMany)
    _ = b.held.pop()
    b.validate()
    b.held = [_held("../x")]
    _expect(b, "held.run_id", Rule.BadChars)
    b.held = [_held("a"), _held("a")]
    _expect(b, "held", Rule.Duplicate)


def test_heartbeat_results_are_bounded() raises:
    """Results over the cap, a bad run or lease id, a detail that is long or
    holds a control character, and a run reported twice are refused; the caps
    pass."""
    var many = _beat()
    many.results = List[RunResult]()
    for i in range(MAX_RESULTS + 1):
        many.results.append(RunResult("r" + String(i), "1-1", Outcome.Unknown, None, None, None))
    _expect(many, "results", Rule.TooMany)
    _ = many.results.pop()
    many.validate()
    var b = _beat()
    b.results[0].run_id = "../x"
    _expect(b, "results.run_id", Rule.BadChars)
    b = _beat()
    b.results[0].lease_id = ""
    _expect(b, "results.lease_id", Rule.Empty)
    b = _beat()
    b.results[0].detail = _long(MAX_DETAIL_LEN + 1)
    _expect(b, "results.detail", Rule.TooLong)
    b.results[0].detail = "a\0b"
    _expect(b, "results.detail", Rule.BadChars)
    b.results[0].detail = _long(MAX_DETAIL_LEN)
    b.validate()
    b = _beat()
    b.results.append(_result())
    _expect(b, "results", Rule.Duplicate)


def test_outcome_must_agree_with_exit_code() raises:
    """A result that contradicts itself inside a heartbeat is refused on
    `results.exit_code`; the consistent pairs pass."""
    var b = _beat()
    b.results[0] = RunResult("r", "1-1", Outcome.Succeeded, Optional[Int32](Int32(1)), None, None)
    _expect(b, "results.exit_code", Rule.Inconsistent)
    b.results[0] = RunResult("r", "1-1", Outcome.Failed, Optional[Int32](Int32(0)), None, None)
    _expect(b, "results.exit_code", Rule.Inconsistent)
    b.results[0] = RunResult("r", "1-1", Outcome.Succeeded, Optional[Int32](Int32(0)), None, None)
    b.validate()


def test_taint_is_bounded() raises:
    """The taint: an empty, long or control-character reason, a bad run id and
    a long check are refused; a heartbeat with none passes."""
    var b = _beat()
    b.taint.value().reason = ""
    _expect(b, "taint.reason", Rule.Empty)
    b.taint.value().reason = _long(MAX_TAINT_TEXT_LEN + 1)
    _expect(b, "taint.reason", Rule.TooLong)
    b = _beat()
    b.taint.value().run_id = String("../x")
    _expect(b, "taint.run_id", Rule.BadChars)
    b = _beat()
    b.taint.value().check = String("a\nb")
    _expect(b, "taint.check", Rule.BadChars)
    b = _beat()
    b.taint = None
    b.validate()


def test_taint_cleared_is_bounded() raises:
    """The cleared taint is held to the bounds of the taint."""
    var b = _beat()
    b.taint_cleared = b.taint.take()
    b.validate()
    b.taint_cleared.value().reason = ""
    _expect(b, "taint.reason", Rule.Empty)
    b.taint_cleared.value().reason = "x"
    b.taint_cleared.value().run_id = String("../x")
    _expect(b, "taint.run_id", Rule.BadChars)


def test_disk_gib_is_bounded() raises:
    """`disk_gib` at `MAX_DISK_GIB` and zero pass; one past it is refused."""
    var b = _beat()
    b.disk_gib = MAX_DISK_GIB
    b.validate()
    b.disk_gib = UInt64(0)
    b.validate()
    b.disk_gib = MAX_DISK_GIB + 1
    _expect(b, "disk_gib", Rule.OutOfRange)


def test_providers_down_is_checked() raises:
    """`providers_down` passes when empty or a good list; a name that is not a
    provider's, a repeat and a list past the cap are refused on the field."""
    var b = _beat()
    b.providers_down = List[String]()
    b.validate()
    var listed: List[String] = ["cache", "tierstore"]
    b.providers_down = listed^
    b.validate()
    var _bads: List[String] = ["", "Bad", "has space", "1x", "a/b", _long(MAX_PROVIDER_NAME_LEN + 1)]
    for bad in _bads:
        var listed: List[String] = ["cache", bad]
        b.providers_down = listed^
        _expect(b, "providers_down", Rule.BadChars)
    var same: List[String] = ["cache", "cache"]
    b.providers_down = same^
    _expect(b, "providers_down", Rule.Duplicate)
    var names = List[String]()
    for i in range(MAX_CAPABILITIES):
        names.append("p" + String(i))
    b.providers_down = names.copy()
    b.validate()
    names.append("extra")
    b.providers_down = names^
    _expect(b, "providers_down", Rule.TooMany)


def test_check_providers_down_alone() raises:
    """`check_providers_down` raises under the field and code it is given."""
    var at = At("down", INVALID_HEARTBEAT)
    check_providers_down(at, _one("a"))
    var got = _down_error(at, _one("A"))
    assert_true(Bool(got), "accepted")
    assert_equal(got.value().field, "down")
    assert_true(got.value().rule == Rule.BadChars)


def test_heartbeat_jobs_are_bounded_and_distinct() raises:
    """Jobs over the cap, a repeated job id and a bad job id are refused on
    `jobs`; retired job ids are checked on `retired_jobs`; the caps pass."""
    var b = _beat()
    for i in range(MAX_HELD):
        b.jobs.append(_job("j" + String(i)))
        b.retired_jobs.append("j" + String(i))
    b.validate()
    b.jobs.append(_job("more"))
    _expect(b, "jobs", Rule.TooMany)
    _ = b.jobs.pop()
    b.retired_jobs.append("more")
    _expect(b, "retired_jobs", Rule.TooMany)
    b = _beat()
    b.jobs = [_job("a"), _job("a")]
    _expect(b, "jobs", Rule.Duplicate)
    b.jobs = [_job("../x")]
    _expect(b, "jobs.job_id", Rule.BadChars)
    b = _beat()
    b.retired_jobs = ["a", "a"]
    _expect(b, "retired_jobs", Rule.Duplicate)
    b.retired_jobs = ["../x"]
    _expect(b, "retired_jobs", Rule.BadChars)


def _refusal(lease: String, detail: String) -> ExclusiveRefusal:
    return ExclusiveRefusal(lease, RefusalReason.NotQuiet, detail)


def test_the_exclusive_reports_are_checked() raises:
    """A ready lease id and a refusal pass; a bad ready id, a bad refusal and
    the two sent together are refused, the last as `exclusive_refused`
    inconsistent."""
    var b = _beat()
    b.exclusive_ready = String("lease-1")
    b.validate()
    b.exclusive_ready = String("../x")
    _expect(b, "exclusive_ready", Rule.BadChars)
    b.exclusive_ready = None
    b.exclusive_refused = _refusal("7-1", "why")
    b.validate()
    b.exclusive_refused = _refusal("7-1", "")
    b.validate()
    b.exclusive_refused = _refusal("", "x")
    _expect(b, "exclusive_refused.lease_id", Rule.Empty)
    b.exclusive_refused = _refusal("7-1", "a\nb")
    _expect(b, "exclusive_refused.detail", Rule.BadChars)
    b.exclusive_refused = _refusal("7-1", "x")
    b.exclusive_ready = String("7-1")
    _expect(b, "exclusive_refused", Rule.Inconsistent)


def test_the_load_and_the_log_grant_state_never_refuse_the_heartbeat() raises:
    """A heartbeat carrying a log grant state, stale or not, validates; the log
    grant state is not checked."""
    var b = _beat()
    b.log_grant_state = LogGrantState(True, Optional[UInt64](UInt64(0)))
    b.validate()
    b.log_grant_state = LogGrantState(False, None)
    b.validate()


def test_seq_is_never_checked() raises:
    """`seq` of 0, 1 and the largest `u64` validates."""
    var _ss: List[UInt64] = [0, 1, UInt64.MAX]
    for s in _ss:
        var b = _beat()
        b.seq = s
        b.validate()


def main() raises:
    test_a_good_heartbeat_validates()
    test_heartbeat_session_is_bounded()
    test_heartbeat_host_id_is_bounded()
    test_heartbeat_held_is_bounded_and_distinct()
    test_heartbeat_results_are_bounded()
    test_outcome_must_agree_with_exit_code()
    test_taint_is_bounded()
    test_taint_cleared_is_bounded()
    test_disk_gib_is_bounded()
    test_providers_down_is_checked()
    test_check_providers_down_alone()
    test_heartbeat_jobs_are_bounded_and_distinct()
    test_the_exclusive_reports_are_checked()
    test_the_load_and_the_log_grant_state_never_refuse_the_heartbeat()
    test_seq_is_never_checked()
    print("test_heartbeat_check: PASS")
