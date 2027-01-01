# =============================================================================
# test_taint_skips.mojo: the log line of a live host the pass skips for its
# taint: when it is said and when it is said again. Every line is read back
# from the log the record says it to.
#
# The port of crates/js-lease-server/src/sched/taint_skips_tests.rs: the test
# a_taint_is_logged_once_and_again_when_it_changes_or_comes_back.
#
# Differences from the Rust test: the line is the text of a `PlaceLog` (the
# level, the message, then the fields) where Rust's is a `tracing` event
# captured from a subscriber; a set of tainted hosts is an `OrderedMap`.
#
# Catches: a line per pass, which drowns the journal, and a host that is never
# said again after its taint changed or was cleared and made again.
# =============================================================================

from std.testing import assert_equal

from js_jobs._ordered import OrderedMap
from js_placer.log import PlaceLog
from js_types import HostId
from js_wire import Taint

from js_server_passes.taint_skips import MESSAGE, TaintSkips


def _texts(*items: String) -> List[String]:
    """The texts `items`, in order."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _residue(check: String, run: String) -> Taint:
    """A residue of `check`, left by the run `run`."""
    return Taint(
        reason=String("residue"),
        run_id=Optional[String](run),
        check=Optional[String](check),
    )


def _said(name: String, fields: String) -> String:
    """The line of the host `name` for a taint of `fields`, as the warning says
    it."""
    return " WARN " + String(MESSAGE) + " host=" + name + " " + fields


def _note(
    mut skips: TaintSkips,
    log: PlaceLog,
    pairs: OrderedMap[HostId, Taint],
) -> List[String]:
    """Notes `pairs` and returns the lines it said."""
    skips.note(pairs)
    return log.taken()


def _hosts(
    a: Optional[Taint], b: Optional[Taint]
) raises -> OrderedMap[HostId, Taint]:
    """The tainted hosts `host-a` (with `a`) and `host-b` (with `b`), when
    given."""
    var out = OrderedMap[HostId, Taint]()
    if a:
        _ = out.insert(HostId.new("host-a"), a.value().copy())
    if b:
        _ = out.insert(HostId.new("host-b"), b.value().copy())
    return out^


def _assert_lines(got: List[String], expected: List[String]) raises:
    assert_equal(len(got), len(expected))
    for i in range(len(expected)):
        assert_equal(got[i], expected[i])


def test_a_taint_is_logged_once_and_again_when_it_changes_or_comes_back() raises:
    var log = PlaceLog.capturing()
    var skips = TaintSkips(log)
    var first = _residue("kernel-module-changed", "r1")
    var fields = String(
        'reason="residue" check="kernel-module-changed" run_id="r1"'
    )
    var nothing = List[String]()

    _assert_lines(_note(skips, log, _hosts(Optional[Taint](), Optional[Taint]())), nothing)
    _assert_lines(
        _note(skips, log, _hosts(Optional[Taint](first.copy()), Optional[Taint]())),
        _texts(_said("host-a", fields)),
    )
    _assert_lines(
        _note(skips, log, _hosts(Optional[Taint](first.copy()), Optional[Taint]())),
        nothing,
    )
    _assert_lines(
        _note(
            skips, log,
            _hosts(Optional[Taint](first.copy()), Optional[Taint](first.copy())),
        ),
        _texts(_said("host-b", fields)),
    )
    _assert_lines(
        _note(
            skips, log,
            _hosts(Optional[Taint](first.copy()), Optional[Taint](first.copy())),
        ),
        nothing,
    )

    # A host that leaves the set and comes back with the same taint is said
    # again.
    _assert_lines(
        _note(skips, log, _hosts(Optional[Taint](), Optional[Taint](first.copy()))),
        nothing,
    )
    _assert_lines(
        _note(
            skips, log,
            _hosts(Optional[Taint](first.copy()), Optional[Taint](first.copy())),
        ),
        _texts(_said("host-a", fields)),
    )

    # A changed taint of a host still in the set is said again, a field of the
    # taint at a time.
    var changes = List[Taint]()
    changes.append(_residue("kernel-module-changed", "r2"))
    changes.append(_residue("process-as-job-user", "r2"))
    changes.append(
        Taint(
            reason=String("host-job"),
            run_id=Optional[String](),
            check=Optional[String](),
        )
    )
    var expected = _texts(
        'reason="residue" check="kernel-module-changed" run_id="r2"',
        'reason="residue" check="process-as-job-user" run_id="r2"',
        'reason="host-job"',
    )
    for i in range(len(changes)):
        var logged = _note(
            skips, log,
            _hosts(Optional[Taint](changes[i].copy()), Optional[Taint](first.copy())),
        )
        _assert_lines(logged, _texts(_said("host-a", expected[i])))


def main() raises:
    test_a_taint_is_logged_once_and_again_when_it_changes_or_comes_back()
    print("test_taint_skips: PASS")
