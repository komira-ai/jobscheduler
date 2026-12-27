# =============================================================================
# test_error.mojo: the texts and the identity of `JobStoreError`.
#
# The ported test of crates/js-jobs/src/error.rs
# (`every_error_says_what_failed_and_where`), with the texts of the variants
# its table does not list, the conversions Rust's `From` makes, `row`, equality
# and the kind of each variant.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreError
from js_types import HostId

from js_jobs.codec.error import DecodeError
from js_jobs.error import JobStoreError
from js_jobs.ids import JobId, MintError
from js_jobs.states import AllocationStep, JobState, StartFailure


def _id() raises -> JobId:
    return JobId.parse("a")


def _host() raises -> HostId:
    return HostId.new("h")


def _cases() raises -> List[JobStoreError]:
    var id = _id()
    var host = _host()
    return [
        JobStoreError.store(StoreError.failed("down")),
        JobStoreError.not_found(id),
        JobStoreError.no_allocation(id),
        JobStoreError.job_id_conflict(id),
        JobStoreError.id_space_exhausted(8),
        JobStoreError.mint(MintError(code=1)),
        JobStoreError.callback_key_missing(id),
        JobStoreError.node_moved(host),
        JobStoreError.stale(id),
        JobStoreError.host_full(id, host),
        JobStoreError.host_moved(id, host),
        JobStoreError.host_cordoned(id, host),
        JobStoreError.host_tainted(id, host),
        JobStoreError.host_marked(id, host),
        JobStoreError.port_taken(id, host, 8080),
        JobStoreError.pool_full(host, "burst"),
        JobStoreError.host_live(host),
        JobStoreError.cordon_conflict(host),
        JobStoreError.unexpected_state(id, JobState.Queued, JobState.Placed),
        JobStoreError.illegal_transition(
            id, JobState.Succeeded, JobState.Running
        ),
        JobStoreError.allocation_held(id, AllocationStep.Booked),
        JobStoreError.allocation_not_booked(id, AllocationStep.Freed),
        JobStoreError.not_whole_host(id),
        JobStoreError.not_releasable(id),
        JobStoreError.unknown_row("job/a"),
        JobStoreError.corrupt("job/a", DecodeError.empty()),
        JobStoreError.too_large(19),
        JobStoreError.booking_overflow(HostId.new("host-a")),
    ]


def _said() -> List[String]:
    return [
        "state store failure: down",
        "no job a",
        "job a has no allocation",
        "job a exists and is a different job",
        "8 minted job ids in a row were taken",
        "the system random source failed (code 1)",
        "job a names its callback's key by its digest, so no delivery can be armed",
        "the node row of host h moved past the version the beat wrote",
        "job a changed while the operation ran",
        "host h has no room for job a",
        "host h holds an allocation the placement of job a was not decided on",
        "host h is cordoned, so job a is not placed on it",
        "host h is tainted, so job a is not placed on it",
        "host h is marked to scale down, so job a is not placed on it",
        "host port 8080 of host h is held, so job a is not placed on it",
        "pool burst is full, so host h is not admitted",
        "host h is live, so another agent process is not admitted on it",
        "the cordon of host h changed while the operation ran",
        "job a is Placed, not Queued",
        "job a may not move from Succeeded to Running",
        "job a still has an allocation that is Booked",
        "job a has an allocation that is Freed, not booked",
        "job a does not need the whole host",
        "job a has not ended and no cancel was asked for",
        "the row job/a was written by a later build",
        "the row job/a cannot be read: the row is empty",
        "field 19 of a row is over 4 GiB",
        "the bookings on host host-a overflow",
    ]


def test_every_error_says_what_failed_and_where() raises:
    """Each of the 28 variants writes its Rust message, naming the job, host,
    row or field it is about; a wrapped store or mint failure writes the text of
    what it wraps.
    Catches an error text that does not say what failed and for which job, row
    or host, and a wrapped error whose text is not the wrapped one's."""
    var cases = _cases()
    var said = _said()
    assert_equal(len(cases), 28)
    assert_equal(len(said), 28)
    for i in range(len(cases)):
        assert_equal(String(cases[i]), said[i])


def test_each_variant_has_its_own_kind_and_name() raises:
    """The 28 errors have kinds 0 to 27 in declaration order, answer to their
    own predicate and no other, and name their variant as Rust does.
    Catches two variants sharing a kind, and a predicate that answers for the
    wrong variant."""
    var cases = _cases()
    var names: List[String] = [
        "Store", "NotFound", "NoAllocation", "JobIdConflict", "IdSpaceExhausted",
        "Mint", "CallbackKeyMissing", "NodeMoved", "Stale", "HostFull",
        "HostMoved", "HostCordoned", "HostTainted", "HostMarked", "PortTaken",
        "PoolFull", "HostLive", "CordonConflict", "UnexpectedState",
        "IllegalTransition", "AllocationHeld", "AllocationNotBooked",
        "NotWholeHost", "NotReleasable", "UnknownRow", "Corrupt", "TooLarge",
        "BookingOverflow",
    ]
    for i in range(len(cases)):
        assert_equal(Int(cases[i].kind()), i)
        assert_equal(cases[i].kind_name(), names[i])
    assert_true(cases[0].is_store())
    assert_true(cases[1].is_not_found())
    assert_true(cases[2].is_no_allocation())
    assert_true(cases[3].is_job_id_conflict())
    assert_true(cases[4].is_id_space_exhausted())
    assert_true(cases[5].is_mint())
    assert_true(cases[6].is_callback_key_missing())
    assert_true(cases[7].is_node_moved())
    assert_true(cases[8].is_stale())
    assert_true(cases[9].is_host_full())
    assert_true(cases[10].is_host_moved())
    assert_true(cases[11].is_host_cordoned())
    assert_true(cases[12].is_host_tainted())
    assert_true(cases[13].is_host_marked())
    assert_true(cases[14].is_port_taken())
    assert_true(cases[15].is_pool_full())
    assert_true(cases[16].is_host_live())
    assert_true(cases[17].is_cordon_conflict())
    assert_true(cases[18].is_unexpected_state())
    assert_true(cases[19].is_illegal_transition())
    assert_true(cases[20].is_allocation_held())
    assert_true(cases[21].is_allocation_not_booked())
    assert_true(cases[22].is_not_whole_host())
    assert_true(cases[23].is_not_releasable())
    assert_true(cases[24].is_unknown_row())
    assert_true(cases[25].is_corrupt())
    assert_true(cases[26].is_too_large())
    assert_true(cases[27].is_booking_overflow())
    assert_false(cases[1].is_stale())
    assert_false(cases[8].is_not_found())


def test_a_store_failure_converts_to_a_store_error_that_keeps_it() raises:
    """`JobStoreError.store` of a failure equals the one built from the same
    failure and differs from one built from another, and keeps the store's own
    error; `mint` does the same for a mint failure.
    Catches a conversion that drops the cause or compares only the kind."""
    var down = JobStoreError.store(StoreError.failed("down"))
    assert_true(down == JobStoreError.store(StoreError.failed("down")))
    assert_false(down == JobStoreError.store(StoreError.failed("up")))
    assert_true(down.store_error == StoreError.failed("down"))
    var busy = JobStoreError.store(StoreError.unavailable("busy"))
    assert_equal(String(busy), "state store busy: busy")
    var mint = JobStoreError.mint(MintError(code=1))
    assert_true(mint == JobStoreError.mint(MintError(code=1)))
    assert_false(mint == JobStoreError.mint(MintError(code=2)))
    assert_equal(Int(mint.mint_error.code), 1)
    assert_false(down == mint)


def test_errors_are_equal_only_with_the_same_kind_and_payload() raises:
    """Two errors of one kind are equal when every field they name is, and
    differ when the job, the host, the port, the pool, the states, the step or
    the cause differs; errors of two kinds are never equal.
    Catches an equality that ignores a field or the kind."""
    var id = _id()
    var other_id = JobId.parse("b")
    var host = _host()
    var other_host = HostId.new("g")
    assert_true(JobStoreError.not_found(id) == JobStoreError.not_found(id))
    assert_false(JobStoreError.not_found(id) == JobStoreError.not_found(other_id))
    assert_false(JobStoreError.not_found(id) == JobStoreError.stale(id))
    assert_false(
        JobStoreError.host_full(id, host)
        == JobStoreError.host_full(id, other_host)
    )
    assert_false(
        JobStoreError.host_full(id, host)
        == JobStoreError.host_full(other_id, host)
    )
    assert_false(
        JobStoreError.port_taken(id, host, 1)
        == JobStoreError.port_taken(id, host, 2)
    )
    assert_false(
        JobStoreError.pool_full(host, "a") == JobStoreError.pool_full(host, "b")
    )
    assert_false(
        JobStoreError.unexpected_state(id, JobState.Queued, JobState.Placed)
        == JobStoreError.unexpected_state(id, JobState.Placed, JobState.Queued)
    )
    assert_false(
        JobStoreError.illegal_transition(id, JobState.Queued, JobState.Placed)
        == JobStoreError.illegal_transition(id, JobState.Queued, JobState.Lost)
    )
    assert_false(
        JobStoreError.allocation_held(id, AllocationStep.Booked)
        == JobStoreError.allocation_held(id, AllocationStep.Freed)
    )
    assert_false(
        JobStoreError.id_space_exhausted(1) == JobStoreError.id_space_exhausted(2)
    )
    assert_false(JobStoreError.too_large(1) == JobStoreError.too_large(2))
    assert_false(
        JobStoreError.corrupt("k", DecodeError.empty())
        == JobStoreError.corrupt("k", DecodeError.truncated())
    )
    assert_false(
        JobStoreError.corrupt("k", DecodeError.empty())
        == JobStoreError.corrupt("j", DecodeError.empty())
    )
    assert_false(
        JobStoreError.unknown_row("a") == JobStoreError.unknown_row("b")
    )


def test_a_failed_to_start_state_is_named_with_its_failure() raises:
    """An error about a job that failed to start writes the state as Rust's
    `Debug` text, with its failure.
    Catches a state written without its failure."""
    var id = _id()
    var error = JobStoreError.unexpected_state(
        id,
        JobState.Running,
        JobState.failed_to_start(StartFailure.AgentRefused),
    )
    assert_equal(
        String(error), "job a is FailedToStart(AgentRefused), not Running"
    )


def test_a_row_that_does_not_decode_is_unknown_or_corrupt() raises:
    """A row a later build wrote is `UnknownRow`; a row that is empty,
    truncated, missing a field or otherwise unreadable is `Corrupt` and keeps
    why, and its text names the row and the cause.
    Catches a newer row reported as corrupt, which would stop an old build that
    should leave it alone, and a corrupt row that loses its cause."""
    var newer = JobStoreError.row("job/a", DecodeError.newer())
    assert_true(newer.is_unknown_row())
    assert_equal(String(newer), "the row job/a was written by a later build")
    var truncated = JobStoreError.row("job/a", DecodeError.truncated())
    assert_true(truncated.is_corrupt())
    assert_true(truncated.why == DecodeError.truncated())
    assert_equal(
        String(truncated), "the row job/a cannot be read: the row ends inside a field"
    )
    var missing = JobStoreError.row("alloc/a", DecodeError.missing(3))
    assert_true(missing.is_corrupt())
    assert_equal(
        String(missing), "the row alloc/a cannot be read: field 3 is missing"
    )
    assert_true(
        missing == JobStoreError.corrupt("alloc/a", DecodeError.missing(3))
    )


def main() raises:
    test_every_error_says_what_failed_and_where()
    test_each_variant_has_its_own_kind_and_name()
    test_a_store_failure_converts_to_a_store_error_that_keeps_it()
    test_errors_are_equal_only_with_the_same_kind_and_payload()
    test_a_failed_to_start_state_is_named_with_its_failure()
    test_a_row_that_does_not_decode_is_unknown_or_corrupt()
    print("test_error: PASS")
