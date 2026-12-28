# =============================================================================
# test_vocab.mojo: the small types several messages share (vocab.mojo): how
# each enum reads a text it knows, one it does not and a JSON kind that is not
# a string; how each writes; and the checks of `Limits` and `Mount`.
#
# Ports the Rust cases of crates/js-agent-wire/tests/decode.rs (an unknown
# outcome, ack, held state and phase), tests/stop_reason.rs (an unknown
# reason), tests/hostile_job.rs and tests/errors.rs (the mount and limit
# refusals).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.error import Rule, ValidationError
from js_wire.limits import MAX_CPU_MILLIS, MAX_DISK_BYTES, MAX_MEMORY_BYTES, MAX_PIDS, MAX_REL_LEN, MAX_WALL_MS
from js_wire.refusal import INVALID_JOB, INVALID_MOUNT, WALL_TIME_NOT_POSITIVE
from js_wire.check import At
from js_wire.vocab import Ack, HeldState, Isolation, Limits, LogTail, Mount, Outcome, Phase, StopReason


def _written_isolation(v: Isolation) -> String:
    var buf = List[UInt8]()
    v.write_json(buf)
    return text_of(buf)


def test_every_isolation_reads_and_an_unknown_one_is_refused() raises:
    """`contained` and `host` read and write as themselves, `is_contained`
    holds for the first alone, and a text this version does not know is a
    decode error, as are a number and the object form `{"host":null}`: an
    agent never runs a job it cannot classify. Catches an
    unknown isolation read as contained."""
    assert_true(Isolation.from_json(parse_document('"contained"')) == Isolation.Contained)
    assert_true(Isolation.from_json(parse_document('"host"')) == Isolation.Host)
    assert_true(Isolation.Contained.is_contained())
    assert_false(Isolation.Host.is_contained())
    assert_equal(_written_isolation(Isolation.Host), '"host"')
    assert_equal(_written_isolation(Isolation.Contained), '"contained"')
    assert_equal(String(Isolation.Host), "host")
    var refused = String()
    try:
        _ = Isolation.from_json(parse_document('"vm"'))
    except e:
        refused = String(e)
    assert_equal(refused, "unknown variant `vm` for `isolation`")
    for body in ["1", '{"host":null}']:
        var wrong_kind = False
        try:
            _ = Isolation.from_json(parse_document(body))
        except e:
            wrong_kind = True
        assert_true(wrong_kind, body)


def test_an_unknown_held_state_reads_as_unknown() raises:
    """Each held state reads and writes its snake-case text; an unknown text
    reads as `Unknown`, which writes `unknown`, and a number is refused.
    Catches an unknown state failing the message around it."""
    var names: List[String] = ["starting", "running", "exited_unacked"]
    var states: List[HeldState] = [HeldState.Starting, HeldState.Running, HeldState.ExitedUnacked]
    for i in range(len(names)):
        var got = HeldState.from_json(parse_document('"' + names[i] + '"'))
        assert_true(got == states[i])
        assert_equal(String(got), names[i])
        var buf = List[UInt8]()
        got.write_json(buf)
        assert_equal(text_of(buf), '"' + names[i] + '"')
    var unknown = HeldState.from_json(parse_document('"paused"'))
    assert_true(unknown == HeldState.Unknown)
    assert_false(unknown != HeldState.Unknown)
    assert_equal(String(unknown.name()), "unknown")
    var refused = False
    try:
        _ = HeldState.from_json(parse_document("2"))
    except e:
        refused = True
    assert_true(refused)


def test_an_unknown_outcome_reads_as_unknown() raises:
    """Each outcome reads and writes its snake-case text; an unknown text
    reads as `Unknown`, written `unknown`. Catches a new server outcome
    costing the result it rides in."""
    var names: List[String] = ["succeeded", "failed", "killed", "timed_out", "out_of_memory", "failed_to_start"]
    var outcomes: List[Outcome] = [
        Outcome.Succeeded, Outcome.Failed, Outcome.Killed, Outcome.TimedOut, Outcome.OutOfMemory, Outcome.FailedToStart
    ]
    for i in range(len(names)):
        var got = Outcome.from_json(parse_document('"' + names[i] + '"'))
        assert_true(got == outcomes[i])
        var buf = List[UInt8]()
        got.write_json(buf)
        assert_equal(text_of(buf), '"' + names[i] + '"')
        assert_equal(String(got), names[i])
    var unknown = Outcome.from_json(parse_document('"evicted"'))
    assert_true(unknown == Outcome.Unknown)
    assert_false(unknown != Outcome.Unknown)
    assert_equal(String(unknown), "unknown")


def test_an_unknown_ack_reads_as_unknown() raises:
    """Each verdict reads and writes its screaming-snake text; an unknown
    text, the retired `UNKNOWN_LEASE` among them, reads as `Unknown`, written
    `UNKNOWN`. Catches an unknown verdict read as accepted, which would drop
    a result."""
    var names: List[String] = ["ACCEPTED", "DUPLICATE", "STALE", "MISMATCH"]
    var acks: List[Ack] = [Ack.Accepted, Ack.Duplicate, Ack.Stale, Ack.Mismatch]
    for i in range(len(names)):
        var got = Ack.from_json(parse_document('"' + names[i] + '"'))
        assert_true(got == acks[i])
        var buf = List[UInt8]()
        got.write_json(buf)
        assert_equal(text_of(buf), '"' + names[i] + '"')
        assert_equal(String(got), names[i])
    var unknown = Ack.from_json(parse_document('"UNKNOWN_LEASE"'))
    assert_true(unknown == Ack.Unknown)
    assert_false(unknown != Ack.Unknown)
    assert_equal(String(unknown), "UNKNOWN")


def test_an_unknown_phase_reads_as_quarantined() raises:
    """Each phase reads and writes its text; an unknown phase reads as
    `Quarantined`, which takes no work, and `null` or a number is refused.
    Catches an unknown phase read as serving."""
    var names: List[String] = ["serving", "preparing", "restoring", "memory-pressure", "draining", "quarantined", "tainted"]
    var phases: List[Phase] = [
        Phase.Serving, Phase.Preparing, Phase.Restoring, Phase.MemoryPressure, Phase.Draining, Phase.Quarantined,
        Phase.Tainted,
    ]
    for i in range(len(names)):
        var got = Phase.from_json(parse_document('"' + names[i] + '"'))
        assert_true(got == phases[i])
        var buf = List[UInt8]()
        got.write_json(buf)
        assert_equal(text_of(buf), '"' + names[i] + '"')
        assert_equal(String(got), names[i])
    assert_true(Phase.parse("rebooting") == Phase.Quarantined)
    assert_false(Phase.parse("rebooting") != Phase.Quarantined)
    for body in ["null", "1"]:
        var refused = False
        try:
            _ = Phase.from_json(parse_document(body))
        except e:
            refused = True
        assert_true(refused, body)


def test_an_unknown_stop_reason_reads_as_unknown() raises:
    """Each stop reason reads and writes its snake-case text; an unknown one
    reads as `Unknown`, written `unknown`, so a stop from a newer server is
    still a stop. Catches an unknown reason failing the stop."""
    var names: List[String] = ["cancelled", "ended", "replaced", "orphan_expired", "operator"]
    var reasons: List[StopReason] = [
        StopReason.Cancelled, StopReason.Ended, StopReason.Replaced, StopReason.OrphanExpired, StopReason.Operator
    ]
    for i in range(len(names)):
        var got = StopReason.from_json(parse_document('"' + names[i] + '"'))
        assert_true(got == reasons[i])
        var buf = List[UInt8]()
        got.write_json(buf)
        assert_equal(text_of(buf), '"' + names[i] + '"')
        assert_equal(String(got), names[i])
    var unknown = StopReason.from_json(parse_document('"preempted"'))
    assert_true(unknown == StopReason.Unknown)
    assert_false(unknown != StopReason.Unknown)
    assert_equal(String(unknown), "unknown")


def test_a_log_tail_defaults_every_member_and_writes_all_three() raises:
    """A log tail with no members reads as empty streams, not truncated, and
    every tail writes all three members in order. Catches a tail member made
    required, or one left out of the written form."""
    var empty = LogTail.from_json(parse_document("{}"))
    assert_equal(empty.stdout, "")
    assert_false(empty.truncated)
    var tail = LogTail.from_json(parse_document('{"stderr": "e", "truncated": true, "stdout": "o", "x": 1}'))
    var buf = List[UInt8]()
    tail.write_json(buf)
    assert_equal(text_of(buf), '{"stdout":"o","stderr":"e","truncated":true}')


def _limits(cpu: UInt64, memory: UInt64, disk: Optional[UInt64], pids: Optional[UInt64], wall: UInt64) -> Limits:
    return Limits(cpu, memory, disk, pids, wall)


def _limit_error(l: Limits) -> Optional[ValidationError]:
    try:
        l.check(At("job", INVALID_JOB))
    except e:
        return e
    return None


def test_limits_read_write_and_their_ranges() raises:
    """Limits read their members (the bounds optional) and write them in
    order, leaving an absent bound out. Each limit is held to its range:
    at the cap it passes, one past it or zero is refused under its own field,
    and a zero wall time reports `wall-time-not-positive`. Catches a limit
    checked against the wrong cap, or a zero limit accepted."""
    var read = Limits.from_json(parse_document('{"cpu_millis": 1000, "memory_bytes": 2048, "wall_ms": 60000}'))
    var buf = List[UInt8]()
    read.write_json(buf)
    assert_equal(text_of(buf), '{"cpu_millis":1000,"memory_bytes":2048,"wall_ms":60000}')
    var full = Limits.from_json(
        parse_document('{"cpu_millis": 1, "memory_bytes": 2, "disk_bytes": 3, "pids": 4, "wall_ms": 5}')
    )
    var buf2 = List[UInt8]()
    full.write_json(buf2)
    assert_equal(text_of(buf2), '{"cpu_millis":1,"memory_bytes":2,"disk_bytes":3,"pids":4,"wall_ms":5}')
    assert_false(Bool(_limit_error(_limits(MAX_CPU_MILLIS, MAX_MEMORY_BYTES, MAX_DISK_BYTES, MAX_PIDS, MAX_WALL_MS))))
    var cpu = _limit_error(_limits(MAX_CPU_MILLIS + 1, 1, None, None, 1)).value()
    assert_equal(String(cpu.field), "limits.cpu_millis")
    assert_true(cpu.rule == Rule.OutOfRange)
    assert_equal(String(cpu.code), String(INVALID_JOB))
    assert_equal(String(_limit_error(_limits(0, 1, None, None, 1)).value().field), "limits.cpu_millis")
    assert_equal(String(_limit_error(_limits(1, 0, None, None, 1)).value().field), "limits.memory_bytes")
    assert_equal(String(_limit_error(_limits(1, MAX_MEMORY_BYTES + 1, None, None, 1)).value().field), "limits.memory_bytes")
    assert_equal(String(_limit_error(_limits(1, 1, UInt64(0), None, 1)).value().field), "limits.disk_bytes")
    assert_equal(String(_limit_error(_limits(1, 1, MAX_DISK_BYTES + 1, None, 1)).value().field), "limits.disk_bytes")
    assert_equal(String(_limit_error(_limits(1, 1, None, UInt64(0), 1)).value().field), "limits.pids")
    assert_equal(String(_limit_error(_limits(1, 1, None, MAX_PIDS + 1, 1)).value().field), "limits.pids")
    var zero = _limit_error(_limits(1, 1, None, None, 0)).value()
    assert_equal(String(zero.field), "limits.wall_ms")
    assert_equal(String(zero.code), String(WALL_TIME_NOT_POSITIVE))
    var long = _limit_error(_limits(1, 1, None, None, MAX_WALL_MS + 1)).value()
    assert_equal(String(long.field), "limits.wall_ms")
    assert_equal(String(long.code), String(INVALID_JOB))


def _mount_error(root: String, rel: String) -> Optional[ValidationError]:
    try:
        Mount(root, rel, True).validate()
    except e:
        return e
    return None


def _rel_rule(rel: String) raises -> Rule:
    var got = _mount_error("data", rel)
    assert_true(Bool(got), rel)
    assert_equal(String(got.value().field), "mounts.rel")
    assert_equal(String(got.value().code), String(INVALID_MOUNT))
    return got.value().rule


def test_a_mount_reads_writes_and_refuses_each_unsafe_path() raises:
    """A mount reads and writes its three members. Its root name is a token,
    and its path is refused when empty, too long, holding `:`, `,`, `\\` or a
    hidden character (`BadChars`), leading with `/` or holding a `..` part
    (`Escapes`), or holding an empty or `.` part (`Empty`); a path at the cap
    passes. Catches a mount that could leave its root or add a mount
    option."""
    var m = Mount.from_json(parse_document('{"root_name": "data", "rel": "a/b", "ro": false}'))
    var buf = List[UInt8]()
    m.write_json(buf)
    assert_equal(text_of(buf), '{"root_name":"data","rel":"a/b","ro":false}')
    assert_false(Bool(_mount_error("data", "a/b.c")))
    var root = _mount_error("-data", "a").value()
    assert_equal(String(root.field), "mounts.root_name")
    assert_true(root.rule == Rule.BadChars)
    assert_true(_rel_rule("") == Rule.Empty)
    var at_cap = String()
    for _ in range(MAX_REL_LEN):
        at_cap += "a"
    assert_false(Bool(_mount_error("data", at_cap)))
    assert_true(_rel_rule(at_cap + "a") == Rule.TooLong)
    assert_true(_rel_rule("a:b") == Rule.BadChars)
    assert_true(_rel_rule("a,b") == Rule.BadChars)
    assert_true(_rel_rule("a\\b") == Rule.BadChars)
    assert_true(_rel_rule("a\u202Eb") == Rule.BadChars)
    assert_true(_rel_rule("/a") == Rule.Escapes)
    assert_true(_rel_rule("a/../b") == Rule.Escapes)
    assert_true(_rel_rule("..") == Rule.Escapes)
    assert_true(_rel_rule("a//b") == Rule.Empty)
    assert_true(_rel_rule("./a") == Rule.Empty)
    assert_true(_rel_rule("a/") == Rule.Empty)


def main() raises:
    test_every_isolation_reads_and_an_unknown_one_is_refused()
    test_an_unknown_held_state_reads_as_unknown()
    test_an_unknown_outcome_reads_as_unknown()
    test_an_unknown_ack_reads_as_unknown()
    test_an_unknown_phase_reads_as_quarantined()
    test_an_unknown_stop_reason_reads_as_unknown()
    test_a_log_tail_defaults_every_member_and_writes_all_three()
    test_limits_read_write_and_their_ranges()
    test_a_mount_reads_writes_and_refuses_each_unsafe_path()
    print("test_vocab: PASS")
