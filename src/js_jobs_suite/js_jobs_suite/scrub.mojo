# =============================================================================
# scrub.mojo: the files of a job: their contents are kept while it is live,
# and replaced by their SHA-256 digests in the write that ends it, by every way
# a job ends; a resubmit of an ended job is matched by those digests; and a boot
# replaces the contents an ended job's row still holds from a build that kept
# them.
#
# The port of crates/js-jobs/src/suite/scrub.rs: the checks
# `ended_job_record_holds_no_file_bytes`, `live_job_keeps_file_bytes`,
# `an_ended_job_is_matched_by_the_digests_of_its_files` and
# `a_boot_digests_the_files_an_ended_row_still_holds`, with the helpers
# `unhex`, `secret_files`, `secret_digests`, `secret_spec`, `holds`,
# `secret_in` and `holds_digests_only`.
#
# Differences from the Rust code:
# - Every check is `def <name>[B: Backend](backend: B) raises`; a failed
#   assertion raises an `Error` whose text is `"<name>: <message of Rust>"`.
#   A refused call that Rust unwraps with `expect` raises an `Error` of the
#   `expect` text and the refusal.
# - A `Duration` is a `UInt64` of nanoseconds. The retention end that lies past
#   any boot (`Duration::from_secs(u64::MAX / 4)` in Rust, a time `StoreTime`
#   of Rust holds in 128 bits) is `UInt64.MAX // 4` nanoseconds here, which is
#   still more than a century past the boot of the check.
# - The restart of `a_boot_digests_the_files_an_ended_row_still_holds` is made
#   by hand on the shared slot of the rig (the store is taken out, restarted by
#   the back end and put back), with the layout row deleted before the job
#   store over the restarted store is opened, as Rust does.
# - `assert_ne!` of two rows is a `check` that they differ.
# =============================================================================

from js_jobs._ordered import OrderedMap
from js_jobs.codec.job_row import encode_job
from js_jobs.error import JobStoreError
from js_jobs.files import FileDigest, JobFiles
from js_jobs.ids import RandomIds
from js_jobs.keys import INDEXED
from js_jobs.keys import job as job_key
from js_jobs.record import Booked, JobSpec, Needs
from js_jobs.record_rows import JobRecord
from js_jobs.result import BOOT_GRACE_NS, JobEnd
from js_jobs.states import EndReason, JobState, StartFailure
from js_jobs.store.core import MAX_PAGE
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import Inserted, NewJob
from js_state import Cond, Outcome, ResumeToken, StoreTime, Txn, Versioned
from js_state_conformance import Backend
from js_types import JobId

from .common_attempts import job_of
from .fixtures import cancelled, exited, full_spec, host, output, secs, share
from .harness import Rig, rig
from .interfere import Interfere
from .say import check, expect_eq, expect_opt_eq
from .shared import Shared

# The SHA-256 of a read token, as `sha256sum` gives it.
comptime TOKEN_SHA256: StaticString = "d6605b8b4ab3ba209c17ae2d4a51e8b2382230ea884976d0fd042196cba73491"

# The SHA-256 of a presigned upload URL, as `sha256sum` gives it.
comptime PUT_URL_SHA256: StaticString = "a9a420d9bd0041091cb2dbb6bcd5308bf5b20b7f3cbc21b81ca8aa363e5bae4e"


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _token() -> List[UInt8]:
    """A read token, as a job's client hands it to the job."""
    return _bytes("read-token-QX7vR2")


def _put_url() -> List[UInt8]:
    """A presigned upload URL, as a job's client hands it to the job."""
    return _bytes("presigned-put-Zq81")


def _nibble(c: UInt8) -> UInt8:
    """The value of the hex digit `c`."""
    if c >= UInt8(ord("a")):
        return c - UInt8(ord("a")) + 10
    return c - UInt8(ord("0"))


def _unhex(text: String) -> List[UInt8]:
    """The 32 bytes 64 hex digits spell."""
    var digits = text.as_bytes()
    var out = List[UInt8]()
    for at in range(32):
        out.append(_nibble(digits[2 * at]) * 16 + _nibble(digits[2 * at + 1]))
    return out^


def _secret_files() -> OrderedMap[String, List[UInt8]]:
    """The files every job here is handed: the token and the upload URL."""
    var files = OrderedMap[String, List[UInt8]]()
    _ = files.insert(String("inputs/token"), _token())
    _ = files.insert(String("outputs/upload"), _put_url())
    return files^


def _secret_digests() -> JobFiles:
    """What an ended job keeps of `_secret_files`: each name with the SHA-256
    `sha256sum` gives."""
    var digests = OrderedMap[String, FileDigest]()
    _ = digests.insert(
        String("inputs/token"), FileDigest.from_bytes(_unhex(String(TOKEN_SHA256)))
    )
    _ = digests.insert(
        String("outputs/upload"),
        FileDigest.from_bytes(_unhex(String(PUT_URL_SHA256))),
    )
    return JobFiles.of_digests(digests^)


def _secret_spec() -> JobSpec:
    """The full spec, handed `_secret_files`."""
    var spec = full_spec()
    spec.files = JobFiles.of_contents(_secret_files())
    return spec^


def _holds(row: List[UInt8], needle: List[UInt8]) -> Bool:
    """Whether `row` holds `needle` anywhere."""
    var n = len(needle)
    if n == 0:
        return True
    var at = 0
    while at + n <= len(row):
        var same = True
        for i in range(n):
            if row[at + i] != needle[i]:
                same = False
                break
        if same:
            return True
        at += 1
    return False


def _two(n: Int) -> String:
    """`n` as two digits at least (Rust's `{n:02}`)."""
    if n < 10:
        return String("0") + String(n)
    return String(n)


def _secret_in[
    B: Backend
](rig: Rig[B], text: String, state: JobState) raises -> JobId:
    """Records the job `text` with `_secret_spec` and brings it to `state`
    (queued, placed, starting or running)."""
    var id = rig.queue_spec(text, _secret_spec())
    if state == JobState.Queued:
        return id^
    try:
        _ = rig.jobs.place(id, host("host-a"), share())
    except e:
        raise Error("a queued job is placed: " + String(e))
    var froms = List[JobState]()
    var tos = List[JobState]()
    froms.append(JobState.Placed)
    tos.append(JobState.Starting)
    froms.append(JobState.Starting)
    tos.append(JobState.Running)
    for i in range(2):
        if job_of(rig, id).state == state:
            break
        try:
            _ = rig.jobs.transition(id, froms[i], tos[i])
        except e:
            raise Error("moves: " + String(e))
    return id^


def _end[B: Backend](rig: Rig[B], id: JobId, var end: JobEnd) raises -> JobRecord:
    """The record `end_job` answers when the job `id` ends as `end`."""
    try:
        return rig.jobs.end_job(id, end)
    except e:
        raise Error("the job ends: " + String(e))


def _row_value[B: Backend](rig: Rig[B], key: String, why: String) raises -> List[UInt8]:
    """The bytes of the row `key`; raises `why` when there is none."""
    var row = rig.raw(key)
    if row is None:
        raise Error(why)
    return row.take().value.copy()


def _holds_digests_only[
    B: Backend
](
    rig: Rig[B],
    name: String,
    id: JobId,
    returned: JobRecord,
    how: String,
) raises:
    """Asserts, for the check `name`, that the ended job `id` holds the names of
    its files and their digests and no byte of their contents: in the record
    `returned` by the call that ended it, in its read, in a listing, and in its
    stored row."""
    check(returned.state.is_ended(), name, how + " did not end " + String(id))
    check(
        returned.spec.files == _secret_digests(),
        name,
        how
        + " returned "
        + String(id)
        + " with its files' contents, or not their SHA-256",
    )
    var stored = job_of(rig, id)
    check(
        stored == returned,
        name,
        how + " returned a record that differs from the one it stored",
    )
    var page: Optional[ResumeToken] = None
    var listed_jobs = List[JobRecord]()
    try:
        listed_jobs = rig.jobs.list_jobs(
            Optional[JobState](returned.state), page.copy(), MAX_PAGE
        ).jobs.copy()
    except e:
        raise Error("lists: " + String(e))
    var shown = False
    for i in range(len(listed_jobs)):
        if listed_jobs[i] == returned:
            shown = True
    check(
        shown,
        name,
        "the listing does not show " + String(id) + " as stored after " + how,
    )
    var row = _row_value(rig, job_key(id), "the row is kept")
    check(
        not _holds(row, _token()),
        name,
        "the row of " + String(id) + " still holds a file's contents after " + how,
    )
    check(
        not _holds(row, _put_url()),
        name,
        "the row of " + String(id) + " still holds a file's contents after " + how,
    )
    var names = returned.spec.files.names()
    for i in range(len(names)):
        check(
            _holds(row, _bytes(names[i])),
            name,
            "the row of "
            + String(id)
            + " lost the file name "
            + names[i]
            + " after "
            + how,
        )


def ended_job_record_holds_no_file_bytes[B: Backend](backend: B) raises:
    """Every way a job ends replaces its files' contents with their SHA-256 in
    the write that ends it: each end of `JobStore.end_job` from each state it
    may end from, the cancel of a queued job (`JobStore.request_cancel`) and
    `JobStore.end_and_free`. The names are kept, and no record, listing or row
    holds a byte of the contents.

    Catches an end that keeps the contents (a read token, an upload URL) in the
    history the store holds for the retention window, by any of the paths that
    end a job."""
    var name = String("ended_job_record_holds_no_file_bytes")
    var r = rig(backend)
    var froms = List[JobState]()
    var ends = List[JobEnd]()
    froms.append(JobState.Queued)
    ends.append(JobEnd.failed_to_start(StartFailure.NoCapacity))
    froms.append(JobState.Queued)
    ends.append(cancelled())
    froms.append(JobState.Queued)
    ends.append(JobEnd.lost())
    froms.append(JobState.Placed)
    ends.append(JobEnd.failed_to_start(StartFailure.StartTimeout))
    froms.append(JobState.Placed)
    ends.append(JobEnd.failed_to_start(StartFailure.AgentRefused))
    froms.append(JobState.Placed)
    ends.append(JobEnd.failed_to_start(StartFailure.ExclusiveNotReady))
    froms.append(JobState.Placed)
    ends.append(cancelled())
    froms.append(JobState.Placed)
    ends.append(JobEnd.lost())
    froms.append(JobState.Starting)
    ends.append(JobEnd.failed_to_start(StartFailure.StartTimeout))
    froms.append(JobState.Starting)
    ends.append(cancelled())
    froms.append(JobState.Starting)
    ends.append(JobEnd.lost())
    froms.append(JobState.Running)
    ends.append(exited(0))
    froms.append(JobState.Running)
    ends.append(exited(1))
    froms.append(JobState.Running)
    ends.append(JobEnd.wall_limit(Optional[Int32](137), output()))
    froms.append(JobState.Running)
    ends.append(JobEnd.memory(Optional[Int32](), output()))
    froms.append(JobState.Running)
    ends.append(cancelled())
    froms.append(JobState.Running)
    ends.append(JobEnd.lost())
    for n in range(len(ends)):
        var id = _secret_in(r, String("end-") + _two(n), froms[n])
        var how = (
            String("end_job from ")
            + froms[n].name()
            + " to "
            + ends[n].state().name()
        )
        var ended = _end(r, id, ends[n].copy())
        _holds_digests_only(r, name, id, ended, how)

    var queued = _secret_in(r, "cancel-queued", JobState.Queued)
    var cancelled_record: JobRecord
    try:
        cancelled_record = r.jobs.request_cancel(queued)
    except e:
        raise Error("cancels: " + String(e))
    _holds_digests_only(
        r, name, queued, cancelled_record, "the cancel of a queued job"
    )

    var frees = List[JobState]()
    frees.append(JobState.Placed)
    frees.append(JobState.Running)
    for n in range(len(frees)):
        var id = _secret_in(r, String("free-") + String(n), frees[n])
        var freed: JobRecord
        try:
            freed = r.jobs.end_and_free(id, JobEnd.lost(), EndReason.HostAbsent)[0].copy()
        except e:
            raise Error("ends and frees: " + String(e))
        _holds_digests_only(
            r, name, id, freed, String("end_and_free from ") + frees[n].name()
        )


def live_job_keeps_file_bytes[B: Backend](backend: B) raises:
    """A job that has not ended keeps its files' contents byte for byte, so its
    host can still be sent them: queued, placed, starting, running, running with
    a cancel asked for, and queued again after a whole-host prepare failed.

    Catches a scrub done too early (at placement, at a cancel intent, at a
    requeue), which would leave the host nothing to mount for a job that still
    runs."""
    var name = String("live_job_keeps_file_bytes")
    var r = rig(backend)
    var ids = List[JobId]()
    var states = List[JobState]()
    var walk = List[JobState]()
    walk.append(JobState.Queued)
    walk.append(JobState.Placed)
    walk.append(JobState.Starting)
    walk.append(JobState.Running)
    for i in range(len(walk)):
        ids.append(_secret_in(r, String("live-") + walk[i].name(), walk[i]))
        states.append(walk[i])
    var asked = _secret_in(r, "live-cancel-asked", JobState.Running)
    try:
        _ = r.jobs.request_cancel(asked)
    except e:
        raise Error("an intent: " + String(e))
    ids.append(asked^)
    states.append(JobState.Running)
    var whole_spec = _secret_spec()
    whole_spec.needs = Needs.whole_host()
    var whole = r.queue_spec("live-requeued", whole_spec)
    try:
        _ = r.jobs.place(whole, host("host-a"), Booked.whole_host())
    except e:
        raise Error("placed: " + String(e))
    try:
        _ = r.jobs.requeue_failed_prepare(whole)
    except e:
        raise Error("requeued: " + String(e))
    ids.append(whole^)
    states.append(JobState.Queued)
    var contents = JobFiles.of_contents(_secret_files())
    for i in range(len(ids)):
        var job = job_of(r, ids[i])
        check(
            job.state == states[i],
            name,
            String(ids[i]) + " is not " + states[i].name(),
        )
        check(
            job.spec.files == contents,
            name,
            String(ids[i]) + ", " + states[i].name() + ", lost its files' contents",
        )
        var row = _row_value(r, job_key(ids[i]), "present")
        check(
            _holds(row, _token()) and _holds(row, _put_url()),
            name,
            "the row of "
            + String(ids[i])
            + ", "
            + states[i].name()
            + ", lost its files' contents",
        )


def _resubmit[
    B: Backend
](rig: Rig[B], id: JobId, spec: JobSpec) raises JobStoreError -> Inserted:
    """A submit of the job `id` with `spec` and priority 5."""
    return rig.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=spec.copy(),
            priority=5,
            client=None,
        )
    )


def _resubmit_error[
    B: Backend
](rig: Rig[B], id: JobId, spec: JobSpec) -> Optional[JobStoreError]:
    """The error a submit of the job `id` with `spec` answers; none when it was
    taken."""
    try:
        _ = _resubmit(rig, id, spec)
    except e:
        return Optional[JobStoreError](e.copy())
    return None


def _file_change(change: Int) -> JobSpec:
    """The secret spec with one change to its files: 0 one file's contents,
    1 a file added, 2 a file left out, 3 a file renamed."""
    var files = _secret_files()
    if change == 0:
        _ = files.insert(String("inputs/token"), _bytes("read-token-other"))
    elif change == 1:
        _ = files.insert(String("inputs/more"), List[UInt8]())
    elif change == 2:
        _ = files.remove(String("outputs/upload"))
    else:
        var moved = files.remove(String("outputs/upload"))
        _ = files.insert(String("outputs/put"), moved.take())
    var spec = _secret_spec()
    spec.files = JobFiles.of_contents(files^)
    return spec^


def an_ended_job_is_matched_by_the_digests_of_its_files[B: Backend](backend: B) raises:
    """A resubmit of an ended job, whose files are digests, is matched by the
    SHA-256 of each submitted file: the same files answer the stored job and
    write nothing; one file's contents changed, a file added, a file left out or
    a file renamed is a conflict, as a resubmit with another field changed is,
    and writes nothing.

    Catches a resubmit compared byte for byte against the digests, which
    refuses every retry of an ended job with files, and one compared by names
    alone, which answers a different job."""
    var name = String("an_ended_job_is_matched_by_the_digests_of_its_files")
    var r = rig(backend)
    var id = _secret_in(r, "ended", JobState.Queued)
    var ended: JobRecord
    try:
        ended = r.jobs.request_cancel(id)
    except e:
        raise Error("cancels: " + String(e))
    check(ended.spec.files == _secret_digests(), name, "not digested")
    var key = String("job/ended")
    var row = r.raw(key)

    var again: Inserted
    try:
        again = _resubmit(r, id, _secret_spec())
    except e:
        raise Error("the same job is no conflict: " + String(e))
    check(
        not again.created and again.record == ended,
        name,
        "the same files did not answer the stored job",
    )
    expect_opt_eq[Versioned](
        r.raw(key), row.copy(), name, "the same job wrote the row"
    )

    var whats = List[String]()
    var specs = List[JobSpec]()
    whats.append(String("one file's contents"))
    specs.append(_file_change(0))
    whats.append(String("a file added"))
    specs.append(_file_change(1))
    whats.append(String("a file left out"))
    specs.append(_file_change(2))
    whats.append(String("a file renamed"))
    specs.append(_file_change(3))
    whats.append(String("the wall limit"))
    var limited = _secret_spec()
    limited.wall_limit_secs = 601
    specs.append(limited^)
    for i in range(len(specs)):
        expect_opt_eq[JobStoreError](
            _resubmit_error(r, id, specs[i]),
            Optional[JobStoreError](JobStoreError.job_id_conflict(id)),
            name,
            "a resubmit with " + whats[i] + " changed was not a conflict",
        )
        expect_opt_eq[Versioned](
            r.raw(key),
            row.copy(),
            name,
            "the conflict over " + whats[i] + " wrote the row",
        )
    expect_eq(r.job_rows(), 1, name, "a resubmit made a second job")


def _encoded(record: JobRecord) raises -> List[UInt8]:
    """The row of `record`."""
    try:
        return encode_job(record)
    except e:
        raise Error("encodes: " + String(e))


def _stored[
    B: Backend
](rig: Rig[B], key: String) raises -> Optional[Versioned]:
    """The row `key` of the store, read through the interference."""
    try:
        return rig.store[].get(key)
    except e:
        raise Error("reads: " + String(e))


def _stored_value[B: Backend](rig: Rig[B], key: String) raises -> List[UInt8]:
    """The bytes of the row `key` of the store; raises when it is gone."""
    var row = _stored(rig, key)
    if row is None:
        raise Error("kept")
    return row.take().value.copy()


def _raise_at_boot[
    B: Backend
](rig: Rig[B], boot: StoreTime, name: String, what: String) raises -> Int:
    """How many rows `raise_at_boot` wrote; raises the check's `what` with the
    refusal when it was refused."""
    try:
        return rig.jobs.raise_at_boot(boot)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def a_boot_digests_the_files_an_ended_row_still_holds[B: Backend](backend: B) raises:
    """Over a store an old build left (no layout row of this build), a row of an
    ended job that still holds its files' contents (one ended by a build that
    kept them) has them replaced by their digests: at the first boot after a
    restart, in the same put as its raised retention end and in the boot's one
    commit, when the boot raises its end or reads it (a row with no retention
    end); by the tick's pass over the tables when its end is later than the
    raise, with that end left as it is. A later boot writes nothing, and a live
    job's contents and an ended job without files are left as they are.

    Catches a store upgraded in place that keeps, for the rest of their
    retention, the contents of every job that ended before the upgrade, and a
    boot that reads every ended job to find them."""
    var name = String("a_boot_digests_the_files_an_ended_row_still_holds")
    var r = rig(backend)
    var old = _secret_in(r, "old-ended", JobState.Running)
    var ended = _end(r, old, exited(0))
    # The row as a build that kept the contents after the end wrote it.
    var kept = ended.copy()
    kept.spec = _secret_spec()
    r.put_raw("job/old-ended", _encoded(kept))
    var bare_spec = full_spec()
    bare_spec.files = JobFiles()
    var bare_id = r.queue_spec("old-bare", bare_spec)
    var bare: JobRecord
    try:
        bare = r.jobs.request_cancel(bare_id)
    except e:
        raise Error("cancels: " + String(e))
    var bare_kept = bare.copy()
    bare_kept.spec.files = JobFiles()
    r.put_raw("job/old-bare", _encoded(bare_kept))
    var live = _secret_in(r, "old-running", JobState.Running)
    # Ended rows holding contents whose retention end the boot does not raise:
    # one far past the boot, one with none (as a build before retention ends
    # wrote it).
    var untouched_ends = List[JobRecord]()
    var texts = List[String]()
    texts.append(String("old-late"))
    texts.append(String("old-no-retention"))
    for i in range(len(texts)):
        var id = _secret_in(r, texts[i], JobState.Running)
        var done = _end(r, id, exited(0))
        var again = done.copy()
        again.spec = _secret_spec()
        if i == 0:
            again.retention_ends = Optional[StoreTime](StoreTime(UInt64.MAX // 4))
        else:
            again.retention_ends = None
        r.put_raw(job_key(id), _encoded(again))
        untouched_ends.append(again^)

    # Crash and reopen the store, as a store an old build kept: no build of this
    # index layout has passed over it.
    var inner = r.store[].inner()
    var taken = inner[].take()
    var reopened = backend.restart(taken^)
    inner[].put(reopened^)
    var outcome = Optional[Outcome]()
    try:
        outcome = Optional[Outcome](
            inner[].txn(Txn().delete(String(INDEXED), Cond.any()))
        )
    except e:
        raise Error("reachable: " + String(e))
    if not outcome.value().is_ok():
        raise Error("an unconditional delete commits")
    try:
        r.jobs = JobStore[Interfere[Shared[B.S]], RandomIds].new(
            r.store.copy(), RandomIds()
        )
    except e:
        raise Error("reopens: " + String(e))
    check(
        job_of(r, old).spec.files == JobFiles.of_contents(_secret_files()),
        name,
        "the row did not hold the contents before the boot",
    )
    r.clock.advance_ns(secs(8 * 24 * 3600))
    var boot: StoreTime
    try:
        boot = r.store[].now()
    except e:
        raise Error("the store's clock: " + String(e))
    var bare_row = _stored(r, "job/old-bare")
    var live_row = _stored(r, "job/old-running")
    var commits = r.store[].commit_stats()

    expect_eq(
        _raise_at_boot(
            r,
            boot,
            name,
            "the boot did not write the two ended rows with contents it reads"
            " and the bare row's retention end alone",
        ),
        3,
        name,
        "the boot did not write the two ended rows with contents it reads and"
        " the bare row's retention end alone",
    )
    var after = r.store[].commit_stats()
    check(
        after.txns == commits.txns + 3 and after.syncs == commits.syncs + 1,
        name,
        "the boot was not a transaction a row in one store batch",
    )
    var late = _stored_value(r, "job/old-late")
    check(
        _holds(late, _token()),
        name,
        "the boot read a row whose end is past the raise",
    )
    try:
        _ = r.jobs.tick()
    except e:
        raise Error("the tick runs: " + String(e))
    var now = job_of(r, old)
    var want = kept.copy()
    want.spec = _secret_spec()
    want.spec.files = _secret_digests()
    want.retention_ends = Optional[StoreTime](boot.saturating_add(BOOT_GRACE_NS))
    check(
        now == want,
        name,
        "the ended row's contents were not replaced by their digests beside its"
        " raised retention end, or something else changed",
    )
    for i in range(len(untouched_ends)):
        var want_kept = untouched_ends[i].copy()
        want_kept.spec = _secret_spec()
        want_kept.spec.files = _secret_digests()
        check(
            job_of(r, untouched_ends[i].id) == want_kept,
            name,
            String(untouched_ends[i].id)
            + " was not digested with its retention end left as it was",
        )
    var keys = List[String]()
    keys.append(String("job/old-ended"))
    keys.append(String("job/old-late"))
    keys.append(String("job/old-no-retention"))
    for i in range(len(keys)):
        var row = _stored_value(r, keys[i])
        check(
            not _holds(row, _token()) and not _holds(row, _put_url()),
            name,
            keys[i] + " still holds a file's contents after the boot",
        )
    var bare_now = _stored(r, "job/old-bare")
    var changed = True
    if bare_now is None and bare_row is None:
        changed = False
    elif bare_now is not None and bare_row is not None:
        changed = not (bare_now.value() == bare_row.value())
    check(changed, name, "the bare row's retention end was not raised")
    check(
        job_of(r, bare.id).spec.files == JobFiles(),
        name,
        "an ended job without files had its files changed",
    )
    expect_opt_eq[Versioned](
        _stored(r, "job/old-running"),
        live_row.copy(),
        name,
        "the running job's row was written",
    )
    check(
        job_of(r, live).spec.files == JobFiles.of_contents(_secret_files()),
        name,
        "the running job lost its files' contents",
    )
    expect_eq(
        _raise_at_boot(r, boot, name, "a second boot wrote a row again"),
        0,
        name,
        "a second boot wrote a row again",
    )
