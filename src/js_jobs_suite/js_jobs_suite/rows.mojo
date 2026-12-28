# =============================================================================
# rows.mojo: the rows as bytes (B8): a field a later build added is kept
# through a rewrite, a field an older build did not write reads as its default,
# a row this build cannot read is an error rather than an absence, and the job
# list pages in key order.
#
# The port of crates/js-jobs/src/suite/rows.rs
# (`a_row_with_unknown_tags_is_read_and_rewritten_intact`,
# `a_row_without_the_newest_tag_reads_with_defaults`,
# `a_row_with_a_higher_format_byte_is_unknown_not_missing`,
# `a_row_that_does_not_parse_is_corrupt` and
# `list_jobs_pages_in_key_order_and_filters_by_state`). `BEFORE_NETWORK` of the
# file is `fixtures.before_network`.
#
# Differences from the Rust code:
# - A `Result` that Rust compares is a `Tried` (retention_support.mojo); the
#   `.map(drop)` of a call whose answer the check ignores is the `Tried`'s
#   error alone.
# - The golden row `job-before-network.bin` is read from `golden/` of the
#   test's working directory (fixtures.golden).
# - A tag is a `UInt16`; the tags of the job and allocation rows are
#   `JOB_STATE` and `ALLOC_STEP` of js_jobs.codec.tags.
# - The jobs of `list_jobs_pages_in_key_order_and_filters_by_state` are queued
#   in the same scattered order as in Rust; the sorted ids are built from the
#   names, which sort as the ids do.
# - The largest page limit is `Int.MAX` (Rust: `NonZeroUsize::MAX`); the store
#   clamps it to `MAX_PAGE`.
# =============================================================================

from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, field_of, set_field
from js_jobs.codec.tags import ALLOC_STEP, JOB_STATE
from js_jobs.error import JobStoreError
from js_jobs.queue import QueueTrail
from js_jobs.record_rows import JobRecord
from js_jobs.record import Constraints, Needs
from js_jobs.states import JobState, NetworkPolicy
from js_jobs.store.jobs import JobPage, NewJob
from js_state import ResumeToken, StoreTime
from js_state_conformance import Backend
from js_types import ImageDigestRef, JobId, Labels, Resources

from .fixtures import (
    before_network,
    cancelled,
    digest,
    full_spec,
    host,
    job_id,
    secs,
    share,
)
from .harness import Rig, rig
from .retention_support import (
    ask_cancel,
    bytes_of,
    ended_job,
    ids_equal,
    opt_eq,
    padded,
    place_on,
    read_job,
    try_allocation,
    try_booked,
    try_get,
    try_insert,
    try_list,
)
from .say import check

# A tag no build has used, standing for a field a later build adds.
comptime LATER_TAG: UInt16 = 900


def _later_value() -> List[UInt8]:
    """The bytes of that field."""
    return bytes_of(String("a later build's field"))


def _bytes_at[
    B: Backend
](r: Rig[B], key: String, name: String) raises -> List[UInt8]:
    """The value of the raw row `key`; the row must be there."""
    var row = r.raw(key)
    check(row is not None, name, "written")
    return row.value().value.copy()


def _with_field(
    row: List[UInt8], tag: UInt16, value: List[UInt8], name: String
) raises -> List[UInt8]:
    """`row` with the field `tag` set to `value`; the row must parse."""
    var made = set_field(row, tag, value)
    if made is None:
        raise Error(name + ": the row parses")
    return made.take()


def _field_is(row: List[UInt8], tag: UInt16, want: List[UInt8]) -> Bool:
    """Whether the row holds the field `tag` with the value `want`."""
    var got = field_of(row, tag)
    return got is not None and got.value() == want


def _one(code: UInt8) -> List[UInt8]:
    """The one byte `code` as a field value."""
    var out = List[UInt8]()
    out.append(code)
    return out^


def a_row_with_unknown_tags_is_read_and_rewritten_intact[
    B: Backend
](backend: B) raises:
    """A row with a field this build does not know reads, and a transition that
    rewrites the row keeps the field's bytes; the same for an allocation
    row."""
    var name = String("a_row_with_unknown_tags_is_read_and_rewritten_intact")
    var r = rig(backend)
    var id = r.queue("n")
    var stored_row = _bytes_at(r, "job/n", name)
    var later = _later_value()
    r.put_raw("job/n", _with_field(stored_row, LATER_TAG, later, name))

    var read_ = read_job(r.jobs, id, name)
    check(read_ is not None, name, "present")
    check(
        read_.value().spec == full_spec() and read_.value().state == JobState.Queued,
        name,
        "a field this build does not know changed the ones it knows",
    )
    place_on(r.jobs, id, host("host-a"), share(), name)
    var rewritten = _bytes_at(r, "job/n", name)
    check(
        _field_is(rewritten, LATER_TAG, later),
        name,
        "the placement lost the later build's field of the job",
    )
    check(
        _field_is(rewritten, JOB_STATE, _one(1)),
        name,
        "the rewrite did not place the job",
    )

    var allocation = _bytes_at(r, "alloc/n", name)
    r.put_raw("alloc/n", _with_field(allocation, LATER_TAG, later, name))
    _ = ended_job(r.jobs, id, cancelled(), name)
    var released = _bytes_at(r, "alloc/n", name)
    check(
        _field_is(released, LATER_TAG, later),
        name,
        "the release lost the later build's field of the allocation",
    )
    check(
        _field_is(released, ALLOC_STEP, _one(1)),
        name,
        "the rewrite did not release the allocation",
    )


def a_row_without_the_newest_tag_reads_with_defaults[
    B: Backend
](backend: B) raises:
    """A row an older build wrote, without the fields added since, reads with
    their defaults and moves like any other."""
    var name = String("a_row_without_the_newest_tag_reads_with_defaults")
    var r = rig(backend)
    r.put_raw("job/golden-1", before_network())
    var id = job_id("golden-1")
    var read_ = read_job(r.jobs, id, name)
    check(read_ is not None, name, "present")
    var job = read_.take()
    check(
        job.spec.network == NetworkPolicy.Nothing
        and len(job.spec.ports) == 0
        and job.spec.files.is_contents()
        and len(job.spec.files.contents_map) == 0
        and job.retention_ends is None
        and job.client is None,
        name,
        "a field the row lacks did not read as its default",
    )
    check(
        job.failed_prepares == 0 and len(job.prepare_bars) == 0,
        name,
        "a row from before failed prepares did not read as having none",
    )
    check(
        job.queue == QueueTrail(),
        name,
        "a row from before the queue status did not read with no status, attempt or event",
    )
    check(
        len(job.spec.layers) == 0
        and len(job.spec.mounts) == 0
        and len(job.spec.host_ports) == 0
        and job.start_failure_detail is None,
        name,
        "a row from before layers, mounts and host ports did not read with none",
    )
    var image: ImageDigestRef
    try:
        image = ImageDigestRef.parse(String("team/app:1@") + digest("c"))
    except e:
        raise Error(name + ": an image: " + String(e))
    var resources: Resources
    try:
        resources = Resources.new(1000, 1 << 30, 0, Optional[String]())
    except e:
        raise Error(name + ": resources: " + String(e))
    var needs = Needs.shape(resources^)
    check(
        job.id == id
        and opt_eq(job.spec.image, Optional[ImageDigestRef](image^))
        and len(job.spec.command) == 1
        and job.spec.command[0] == "run"
        and len(job.spec.args) == 0
        and len(job.spec.env) == 0
        and job.spec.needs == needs
        and job.spec.constraints == Constraints.default()
        and job.spec.wall_limit_secs == 600
        and job.spec.labels == Labels(),
        name,
        "the fields the older row holds read otherwise",
    )
    check(
        job.priority == 3
        and job.state == JobState.Queued
        and job.submitted_at == StoreTime(secs(5))
        and not job.cancel_requested,
        name,
        "the older row's record reads otherwise",
    )
    var placed: Optional[JobRecord]
    try:
        placed = Optional[JobRecord](
            r.jobs.place(id, host("host-a"), share())[0].copy()
        )
    except e:
        raise Error(name + ": an older row is placed: " + String(e))
    check(
        opt_eq(read_job(r.jobs, id, name), placed),
        name,
        "the older row did not move",
    )


def a_row_with_a_higher_format_byte_is_unknown_not_missing[
    B: Backend
](backend: B) raises:
    """A row whose format byte, or one of whose enum values, is above this
    build's is an unknown row: reads name it, a list skips it and says so, and
    an insert of its id is refused rather than taken as absent."""
    var name = String("a_row_with_a_higher_format_byte_is_unknown_not_missing")
    var r = rig(backend)
    var first = r.queue("m-1")
    var last = r.queue("m-3")
    var newer = List[UInt8]()
    newer.append(LATER_FORMAT)
    newer.append(0)
    newer.append(1)
    newer.append(0)
    newer.append(0)
    newer.append(0)
    newer.append(0)
    r.put_raw("job/m-2", newer)

    var newer_id = job_id("m-2")
    var newer_read = try_get(r.jobs, newer_id)
    check(
        newer_read.failed_with(JobStoreError.unknown_row(String("job/m-2"))),
        name,
        "a newer row read as something else (got " + newer_read.show() + ")",
    )
    var listed = try_list(
        r.jobs, Optional[JobState](), Optional[ResumeToken](), 10
    )
    check(listed.has_value(), name, "the list answers: " + listed.show())
    var page = listed.value.value().copy()
    check(
        len(page.jobs) == 2
        and page.jobs[0].id == first
        and page.jobs[1].id == last
        and len(page.skipped) == 1
        and page.skipped[0] == "job/m-2",
        name,
        "the list did not skip the newer row and say so",
    )
    var inserted = try_insert(
        r.jobs,
        NewJob(
            id=Optional[JobId](newer_id.copy()),
            spec=full_spec(),
            priority=0,
            client=None,
        ),
    )
    check(
        inserted.failed_with(JobStoreError.unknown_row(String("job/m-2"))),
        name,
        "an insert over a newer row took it as absent (got "
        + inserted.show()
        + ")",
    )
    var kept = r.raw("job/m-2")
    check(
        kept is not None and kept.value().value == newer,
        name,
        "the newer row was written over",
    )

    var known = _bytes_at(r, "job/m-1", name)
    r.put_raw("job/m-state", _with_field(known, JOB_STATE, _one(200), name))
    var odd_state = try_get(r.jobs, job_id("m-state"))
    check(
        odd_state.failed_with(JobStoreError.unknown_row(String("job/m-state"))),
        name,
        "a state this build does not know read as something else (got "
        + odd_state.show()
        + ")",
    )
    var placed = r.placed("m-placed")
    var known_allocation = _bytes_at(r, "alloc/m-placed", name)
    r.put_raw(
        "alloc/m-placed",
        _with_field(known_allocation, ALLOC_STEP, _one(200), name),
    )
    var odd_step = try_allocation(r.jobs, placed)
    check(
        odd_step.failed_with(
            JobStoreError.unknown_row(String("alloc/m-placed"))
        ),
        name,
        "a step this build does not know read as something else (got "
        + odd_step.show()
        + ")",
    )


def a_row_that_does_not_parse_is_corrupt[B: Backend](backend: B) raises:
    """A row that does not parse is refused by name, by a read, a list, an
    insert of its id and a sum of bookings."""
    var name = String("a_row_that_does_not_parse_is_corrupt")
    var r = rig(backend)
    var bad = List[UInt8]()
    bad.append(FORMAT)
    bad.append(0)
    r.put_raw("job/c-bad", bad)
    var id = job_id("c-bad")
    var corrupt = JobStoreError.corrupt(
        String("job/c-bad"), DecodeError.truncated()
    )
    var read_ = try_get(r.jobs, id)
    check(
        read_.failed_with(corrupt),
        name,
        "a read of a row that does not parse (got " + read_.show() + ")",
    )
    var listed = try_list(
        r.jobs, Optional[JobState](), Optional[ResumeToken](), 1
    )
    check(
        listed.failed_with(corrupt),
        name,
        "a list over a row that does not parse (got " + listed.show() + ")",
    )
    var inserted = try_insert(
        r.jobs,
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=full_spec(),
            priority=0,
            client=None,
        ),
    )
    check(
        inserted.failed_with(corrupt),
        name,
        "an insert over a row that does not parse (got "
        + inserted.show()
        + ")",
    )

    r.put_raw("alloc/c-bad", List[UInt8]())
    var corrupt_allocation = JobStoreError.corrupt(
        String("alloc/c-bad"), DecodeError.empty()
    )
    var allocation = try_allocation(r.jobs, job_id("c-bad"))
    check(
        allocation.failed_with(corrupt_allocation),
        name,
        "a read of an allocation row that does not parse (got "
        + allocation.show()
        + ")",
    )
    var booked = try_booked(r.jobs, host("host-a"))
    check(
        booked.failed_with(corrupt_allocation),
        name,
        "a sum over an allocation row that does not parse (got "
        + booked.show()
        + ")",
    )


def _ids_of(page: JobPage) -> List[JobId]:
    """The ids of the jobs of `page`."""
    var ids = List[JobId]()
    for i in range(len(page.jobs)):
        ids.append(page.jobs[i].id.copy())
    return ids^


def _pages[
    B: Backend
](r: Rig[B], state: Optional[JobState], name: String) raises -> List[List[JobId]]:
    """Every page of a list, from the first, with `state` as the filter: the
    ids of each page."""
    var out = List[List[JobId]]()
    var first = try_list(r.jobs, state, Optional[ResumeToken](), 10)
    if not first.has_value():
        raise Error(name + ": the first page: " + first.show())
    var page = first.value.value().copy()
    out.append(_ids_of(page))
    while page.resume is not None:
        var token = page.resume.take()
        var next = try_list(r.jobs, state, Optional[ResumeToken](token^), 10)
        if not next.has_value():
            raise Error(name + ": the next page: " + next.show())
        page = next.value.value().copy()
        out.append(_ids_of(page))
    return out^


def _concat(pages: List[List[JobId]]) -> List[JobId]:
    """The ids of every page, in order."""
    var all = List[JobId]()
    for i in range(len(pages)):
        for j in range(len(pages[i])):
            all.append(pages[i][j].copy())
    return all^


def list_jobs_pages_in_key_order_and_filters_by_state[
    B: Backend
](backend: B) raises:
    """25 jobs in three states, ten to a page: the pages are ten, ten and five
    jobs, and they concatenate to every job once, in key order; filtered by a
    state, to every job in it."""
    var name = String("list_jobs_pages_in_key_order_and_filters_by_state")
    var r = rig(backend)
    # Recorded out of key order, so a list in commit order would differ.
    for n in range(25):
        _ = r.queue(String("j") + padded((n * 7) % 25, 2))
    var ids = List[JobId]()
    for n in range(25):
        ids.append(job_id(String("j") + padded(n, 2)))
    var cancelled_ids = List[JobId]()
    var placed_ids = List[JobId]()
    var queued_ids = List[JobId]()
    for n in range(len(ids)):
        if n % 3 == 0:
            ask_cancel(r.jobs, ids[n], name)
            cancelled_ids.append(ids[n].copy())
        elif n % 3 == 1:
            place_on(r.jobs, ids[n], host("host-a"), share(), name)
            placed_ids.append(ids[n].copy())
        else:
            queued_ids.append(ids[n].copy())

    var all = _pages(r, Optional[JobState](), name)
    check(
        ids_equal(_concat(all), ids),
        name,
        "the pages do not concatenate to every job once, in key order",
    )
    check(
        len(all) == 3
        and len(all[0]) == 10
        and len(all[1]) == 10
        and len(all[2]) == 5,
        name,
        "the pages are not of the limit",
    )
    check(
        ids_equal(
            _concat(_pages(r, Optional[JobState](JobState.Cancelled), name)),
            cancelled_ids,
        ),
        name,
        "the pages filtered by cancelled are not the cancelled jobs",
    )
    check(
        ids_equal(
            _concat(_pages(r, Optional[JobState](JobState.Placed), name)),
            placed_ids,
        ),
        name,
        "the pages filtered by placed are not the placed jobs",
    )
    check(
        ids_equal(
            _concat(_pages(r, Optional[JobState](JobState.Queued), name)),
            queued_ids,
        ),
        name,
        "the pages filtered by queued are not the queued jobs",
    )
    var everything = try_list(
        r.jobs, Optional[JobState](), Optional[ResumeToken](), Int.MAX
    )
    check(
        everything.has_value()
        and len(everything.value.value().jobs) == 25
        and everything.value.value().resume is None,
        name,
        "a page of the largest limit is not every job (got "
        + everything.show()
        + ")",
    )
