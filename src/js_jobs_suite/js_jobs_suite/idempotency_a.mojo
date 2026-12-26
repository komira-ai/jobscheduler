# =============================================================================
# idempotency_a.mojo: recording jobs, the first part: the same id with the same
# job is answered from the stored one, a different job is a conflict.
#
# The port of crates/js-jobs/src/suite/idempotency.rs up to
# `a_read_handed_to_the_insert_is_not_made_again`: seven checks and the helpers
# `needs`, `new_job` and the table of spec changes (`Change`). The minting
# checks and their id source are in idempotency_b.mojo, which uses this file's
# `new_job`, `insert_ok` and `insert_refusal`.
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; a failed assertion
#   raises an `Error` whose text starts with the check's name, and the call that
#   Rust ends with `.expect("<name>: <what>")` raises `"<name>: <what>: <error>"`.
# - The table of 38 changes (`type Change = (&str, fn(&mut JobSpec))`) is
#   `CHANGE_LABELS`, the labels in Rust's order, and `change(which, spec)`, which
#   applies the change `which` to a spec.
# - A call a check expects to be refused is made in a `try` that keeps the
#   `JobStoreError` (`insert_refusal`), compared with `expect_refused`.
# - `JobSpec`, `JobRecord` and `Versioned` have no common text form; where a
#   check compares them it reports its message without the two sides.
# - `rig.store.inner()`'s second writer of the concurrent insert check is the
#   hook `Hook.insert_queued`, which opens it when it runs.
# =============================================================================

from js_jobs.codec.fixtures import rearranged
from js_jobs.codec.tags import JOB_ARGS
from js_jobs.error import JobStoreError
from js_jobs.files import JobFiles
from js_jobs.ids import ClientName
from js_jobs._ordered import OrderedMap
from js_jobs.record import DeclaredPort, JobSpec, Needs, VmJob
from js_jobs.record_rows import JobRecord
from js_jobs.states import Isolation, JobState, NetworkPolicy
from js_jobs.store.jobs import Inserted, NewJob
from js_jobs.ids import IdSource
from js_jobs.store.job_store import JobStore
from js_state import Store
from js_state_conformance import Backend
from js_types import (
    ExecMode,
    HistoryKey,
    ImageDigestRef,
    JobId,
    Labels,
    Resources,
    VmImage,
)
from js_wire import MountMode, MountSource

from .fixtures import digest, exited, full_spec, host, job_id, share, whole_host_spec
from .harness import Rig, rig
from .hooks import Hook
from .host_support import expect_refused
from .say import check, expect_eq, expect_opt_eq


def new_job(id: JobId, spec: JobSpec, priority: Int32) -> NewJob:
    """A job to record under the id `id`, from no client."""
    return NewJob(
        id=Optional[JobId](id.copy()),
        spec=spec.copy(),
        priority=priority,
        client=None,
    )


def insert_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], job: NewJob, name: String, what: String
) raises -> Inserted:
    """The answer of `insert_queued`, which must be one: raises
    `"<name>: <what>: <error>"` when the insert is refused."""
    try:
        return jobs.insert_queued(job)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def insert_refusal[
    S: Store, I: IdSource
](jobs: JobStore[S, I], job: NewJob) -> Optional[JobStoreError]:
    """The refusal of `insert_queued`, or none when it answered."""
    try:
        _ = jobs.insert_queued(job)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _job_of[B: Backend](r: Rig[B], id: JobId, name: String) raises -> JobRecord:
    var job: Optional[JobRecord]
    try:
        job = r.jobs.get_job(id)
    except e:
        raise Error(name + ": reads: " + String(e))
    if job is None:
        raise Error(name + ": present")
    return job.take()


def same_id_same_job_returns_the_existing_row[B: Backend](backend: B) raises:
    """The same id with the same job, at a different priority, after the job
    moved on: the stored record as it is now, not created, and still one row.
    Catches a resubmit that queues the job again, takes the new priority or
    state, rewrites the row, or makes a second row, and the same for an ended
    job whose id is not free again until its retention ends."""
    var name = String("same_id_same_job_returns_the_existing_row")
    var r = rig(backend)
    var id = job_id("a")
    var first = insert_ok(
        r.jobs, new_job(id, full_spec(), 1), name, "the first insert"
    )
    check(first.created, name, "the first insert creates")
    try:
        _ = r.jobs.place(id, host("host-a"), share())
    except e:
        raise Error(name + ": placed: " + String(e))
    try:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        raise Error(name + ": starting: " + String(e))
    try:
        _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
    except e:
        raise Error(name + ": running: " + String(e))
    var before = r.raw("job/a")
    r.tick()

    var again = insert_ok(
        r.jobs,
        new_job(id, full_spec(), 7),
        name,
        "the same job again answers",
    )
    check(
        not again.created,
        name,
        "a second insert of the same job created it",
    )
    check(
        again.record.state == JobState.Running,
        name,
        "the answer is not the job as it is now",
    )
    expect_eq(
        again.record.priority,
        Int32(1),
        name,
        "the second insert's priority was taken",
    )
    check(
        again.record == _job_of(r, id, name),
        name,
        "the answer is not the stored record",
    )
    expect_opt_eq(
        r.raw("job/a"), before, name, "the second insert wrote the row"
    )
    expect_eq(r.job_rows(), 1, name, "a second row was made")

    # An ended job is answered too, ended: the id is not free again until its
    # retention ends.
    try:
        _ = r.jobs.end_job(id, exited(0))
    except e:
        raise Error(name + ": ends: " + String(e))
    var ended = r.raw("job/a")
    var after_end = insert_ok(
        r.jobs,
        new_job(id, full_spec(), 0),
        name,
        "an ended job answers",
    )
    check(
        not after_end.created and after_end.record.state == JobState.Succeeded,
        name,
        "a resubmit of an ended job queued it again",
    )
    expect_opt_eq(
        r.raw("job/a"), ended, name, "a resubmit of an ended job wrote the row"
    )


def the_same_job_is_found_by_value_not_by_bytes[B: Backend](backend: B) raises:
    """The comparison is of the decoded job, not of bytes: a row holding the
    same job in other bytes (fields in another order, an empty list left out)
    is the same job, and is left as it is. Catches an insert that compares the
    stored bytes with the ones it would write, and so calls the same job a
    conflict or writes it over."""
    var name = String("the_same_job_is_found_by_value_not_by_bytes")
    var r = rig(backend)
    var spec = full_spec()
    spec.args = List[String]()
    var id = r.queue_spec("bytes", spec)
    var written = r.raw("job/bytes")
    check(written is not None, name, "written")
    var without = List[UInt16]()
    without.append(JOB_ARGS)
    var rows = rearranged(written.value().value, without)
    check(rows is not None, name, "the row parses")
    var other_bytes = rows.take()
    check(
        not (other_bytes == written.value().value),
        name,
        "the rearranged bytes are the same",
    )
    r.put_raw("job/bytes", other_bytes.copy())
    var again = insert_ok(
        r.jobs,
        new_job(id, spec, 0),
        name,
        "the same job answers",
    )
    check(
        not again.created,
        name,
        "the same job in other bytes was a new job",
    )
    var row = r.raw("job/bytes")
    check(
        row is not None and row.value().value == other_bytes,
        name,
        "the row was written",
    )


# The labels of the changes `change` makes, in the order of Rust's table.
comptime _CHANGES = 38


def change_labels() -> List[String]:
    """What each change of `change` is a change of, in Rust's order."""
    var out = List[String]()
    out.append("image name")
    out.append("image digest")
    out.append("no image")
    out.append("command")
    out.append("args")
    out.append("an environment value")
    out.append("needs")
    out.append("cpu")
    out.append("memory")
    out.append("accelerators")
    out.append("accelerator class")
    out.append("disk")
    out.append("os")
    out.append("arch")
    out.append("exec")
    out.append("isolation")
    out.append("a capability")
    out.append("wall limit")
    out.append("network")
    out.append("ports")
    out.append("files")
    out.append("labels")
    out.append("history key")
    out.append("history key text")
    out.append("a layer")
    out.append("the layers' order")
    out.append("a mount")
    out.append("the mounts' order")
    out.append("a mount's source")
    out.append("a mount's target")
    out.append("a mount's mode")
    out.append("a mount's sub_path")
    out.append("a mount's no_exec")
    out.append("a host port")
    out.append("the host ports' order")
    out.append("a host port's host port")
    out.append("a host port's job port")
    out.append("a VM")
    return out^


def _needs(
    cpu: UInt64, memory: UInt64, accelerators: UInt64, class_: String, disk: UInt64
) raises -> Needs:
    """What the full spec needs, with the given counts."""
    return Needs.shape(
        Resources.new(
            cpu, memory, accelerators, Optional[String](class_)
        ).with_disk_bytes(disk)
    )


def _repeat(text: String, times: Int) -> String:
    var out = String("")
    for _ in range(times):
        out += text
    return out^


def _reversed[T: Copyable & Movable & Deinitable](items: List[T]) -> List[T]:
    var out = List[T]()
    var i = len(items) - 1
    while i >= 0:
        out.append(items[i].copy())
        i -= 1
    return out^


def change(which: Int, mut spec: JobSpec) raises:
    """Applies the change number `which` of Rust's table to `spec` (see
    `change_labels`)."""
    if which == 0:
        spec.image = Optional[ImageDigestRef](
            ImageDigestRef.parse("team/app:2@" + digest("a"))
        )
    elif which == 1:
        spec.image = Optional[ImageDigestRef](
            ImageDigestRef.parse("team/app:1@" + digest("b"))
        )
    elif which == 2:
        spec.image = Optional[ImageDigestRef]()
    elif which == 3:
        spec.command.append("again")
    elif which == 4:
        spec.args = _reversed(spec.args)
    elif which == 5:
        _ = spec.env.insert("MODE", "prod")
    elif which == 6:
        spec.needs = Needs.whole_host()
    elif which == 7:
        spec.needs = _needs(2001, 1 << 30, 1, "accel-a", 1 << 32)
    elif which == 8:
        spec.needs = _needs(2000, 1 << 31, 1, "accel-a", 1 << 32)
    elif which == 9:
        spec.needs = _needs(2000, 1 << 30, 2, "accel-a", 1 << 32)
    elif which == 10:
        spec.needs = _needs(2000, 1 << 30, 1, "accel-b", 1 << 32)
    elif which == 11:
        spec.needs = _needs(2000, 1 << 30, 1, "accel-a", 1 << 33)
    elif which == 12:
        spec.constraints.os = Optional[String]("macos")
    elif which == 13:
        spec.constraints.arch = Optional[String]()
    elif which == 14:
        spec.constraints.exec = Optional[ExecMode](ExecMode.SandboxExec)
    elif which == 15:
        spec.constraints.isolation = Isolation.Host
    elif which == 16:
        spec.constraints.capabilities = OrderedMap[String, String]()
    elif which == 17:
        spec.wall_limit_secs += 1
    elif which == 18:
        spec.network = NetworkPolicy.Open
    elif which == 19:
        spec.ports = List[DeclaredPort]()
    elif which == 20:
        var files = spec.files.contents_map.copy()
        _ = files.insert("more", List[UInt8]())
        spec.files = JobFiles.of_contents(files^)
    elif which == 21:
        spec.labels = Labels.default()
    elif which == 22:
        spec.history_key = Optional[HistoryKey]()
    elif which == 23:
        spec.history_key = Optional[HistoryKey](
            HistoryKey.parse("root//crates/js-sched:js-sched")
        )
    elif which == 24:
        _ = spec.layers.pop()
    elif which == 25:
        spec.layers = _reversed(spec.layers)
    elif which == 26:
        _ = spec.mounts.pop()
    elif which == 27:
        spec.mounts = _reversed(spec.mounts)
    elif which == 28:
        spec.mounts[0].source = MountSource.from_host_path("/srv/trees/other")
    elif which == 29:
        spec.mounts[0].target = "/work/src"
    elif which == 30:
        spec.mounts[0].mode = MountMode.ReadOnly
    elif which == 31:
        spec.mounts[0].sub_path = Optional[String]()
    elif which == 32:
        spec.mounts[0].no_exec = False
    elif which == 33:
        _ = spec.host_ports.pop()
    elif which == 34:
        spec.host_ports = _reversed(spec.host_ports)
    elif which == 35:
        spec.host_ports[0].host_port = 7072
    elif which == 36:
        spec.host_ports[0].container_port = Optional[UInt16](7172)
    elif which == 37:
        spec.vm = Optional[VmJob](
            VmJob(
                image=VmImage.of("guest", _repeat("a", 64)),
                outputs=List[String](),
            )
        )
    else:
        raise Error("change: there is no change " + String(which))


def same_id_different_job_is_a_conflict[B: Backend](backend: B) raises:
    """The same id with a job that differs in any one field of the spec is a
    conflict, and the stored row is untouched. Each field is changed on its own,
    so a comparison that skips any field fails here. Catches an idempotency
    comparison that leaves a field of the spec out, and a conflict that writes
    the row."""
    var name = String("same_id_different_job_is_a_conflict")
    var r = rig(backend)
    var id = r.queue("b")
    var before = r.raw("job/b")
    var labels = change_labels()
    check(len(labels) == _CHANGES, name, "the table of changes")
    for i in range(len(labels)):
        var spec = full_spec()
        change(i, spec)
        check(
            not (spec == full_spec()),
            name,
            "the change of " + labels[i] + " does not change the spec",
        )
        expect_refused(
            insert_refusal(r.jobs, new_job(id, spec, 0)),
            JobStoreError.job_id_conflict(id),
            name,
            "a job with another " + labels[i] + " was not a conflict",
        )
        expect_opt_eq(
            r.raw("job/b"),
            before,
            name,
            "the conflict over " + labels[i] + " wrote the row",
        )


def a_priority_only_difference_is_the_same_job[B: Backend](backend: B) raises:
    """A resubmit that differs only in priority is the same job. Catches a
    priority taken as part of the job's identity, and a resubmit that changes
    the stored priority."""
    var name = String("a_priority_only_difference_is_the_same_job")
    var r = rig(backend)
    var id = r.queue("c")
    var before = r.raw("job/c")
    var again = insert_ok(
        r.jobs,
        new_job(id, full_spec(), Int32.MAX),
        name,
        "a priority change is no conflict",
    )
    check(not again.created, name, "the resubmit was created")
    expect_eq(
        again.record.priority,
        Int32(0),
        name,
        "the stored priority changed",
    )
    expect_opt_eq(r.raw("job/c"), before, name, "the resubmit wrote the row")


def _from(id: JobId, client: Optional[ClientName]) -> NewJob:
    """The full spec under `id` at priority 0, submitted by `client`."""
    var job = new_job(id, full_spec(), 0)
    job.client = client.copy()
    return job^


def _client(text: String, name: String) raises -> Optional[ClientName]:
    try:
        return Optional[ClientName](ClientName.parse(text))
    except e:
        raise Error(name + ": a client name: " + String(e))


def a_retry_by_another_client_keeps_the_first[B: Backend](backend: B) raises:
    """A job recorded with a client, and the same id with the same job again
    from another client and from none: each retry is answered from the stored
    record with the first client, writes nothing, and the row reads back with
    that client; a job without an id is recorded with its client. The client is
    not part of the idempotency comparison, and a retry never overwrites it.
    Catches a retry from another client that conflicts or replaces the client,
    and a minted job that loses its client."""
    var name = String("a_retry_by_another_client_keeps_the_first")
    var r = rig(backend)
    var id = job_id("by-a")
    var client_a = _client("client-a", name)
    var first = insert_ok(
        r.jobs, _from(id, client_a), name, "the first insert"
    )
    check(first.created, name, "the first insert did not record its client")
    expect_opt_eq(
        first.record.client,
        client_a,
        name,
        "the first insert did not record its client",
    )
    var before = r.raw("job/by-a")
    var retries = List[Optional[ClientName]]()
    retries.append(_client("client-b", name))
    retries.append(Optional[ClientName]())
    for i in range(len(retries)):
        var again = insert_ok(
            r.jobs, _from(id, retries[i]), name, "a retry answers"
        )
        var from_text = String("None")
        if retries[i] is not None:
            from_text = "Some(" + String(retries[i].value()) + ")"
        check(
            not again.created and again.record == first.record,
            name,
            "a retry from " + from_text + " did not answer the stored record",
        )
    expect_opt_eq(r.raw("job/by-a"), before, name, "a retry wrote the row")
    var stored = _job_of(r, id, name)
    expect_opt_eq(
        stored.client, client_a, name, "the row lost its client"
    )
    var minted_job = _from(id, _client("client-c", name))
    minted_job.id = Optional[JobId]()
    var minted = insert_ok(r.jobs, minted_job, name, "a minted insert")
    expect_opt_eq(
        minted.record.client,
        _client("client-c", name),
        name,
        "a job without an id lost its client",
    )


def a_concurrent_insert_answers_from_the_job_it_made[
    B: Backend
](backend: B) raises:
    """A second writer records the id between this insert's read and its
    commit: the same job is answered from the second writer's record, a
    different one is a conflict, and neither writes over it. Catches an insert
    that overwrites a row that appeared after its read, or answers its own job
    where the stored one differs."""
    var name = String("a_concurrent_insert_answers_from_the_job_it_made")
    var r = rig(backend)
    var id = job_id("d")
    r.store[].before_next(Hook.insert_queued(new_job(id, full_spec(), 5)))
    var answer = insert_ok(
        r.jobs,
        new_job(id, full_spec(), 0),
        name,
        "the same job answers",
    )
    check(not answer.created, name, "the insert that lost the race created")
    expect_eq(
        answer.record.priority,
        Int32(5),
        name,
        "the answer is not the stored job",
    )

    var other = job_id("e")
    r.store[].before_next(
        Hook.insert_queued(new_job(other, whole_host_spec(), 0))
    )
    expect_refused(
        insert_refusal(r.jobs, new_job(other, full_spec(), 0)),
        JobStoreError.job_id_conflict(other),
        name,
        "a different job won the race",
    )
    var stored = _job_of(r, other, name)
    check(
        stored.spec == whole_host_spec(),
        name,
        "the losing insert wrote the row",
    )


def a_read_handed_to_the_insert_is_not_made_again[B: Backend](backend: B) raises:
    """A record the caller read of the id and handed to the insert
    (`insert_queued_after_get`) is the answer, with no read of the id and no
    write: the same job at another priority is answered with the stored record,
    a different job is a conflict. With nothing handed, the job is recorded;
    and when a job was recorded under the id after the caller's read (nothing
    handed for an id that is taken), the insert's commit finds the row, which is
    read and answered as `insert_queued` answers it. Catches an insert that
    reads the id again after it was handed the record, one that answers a
    handed record that is not the job's, and a stale read that overwrites."""
    var name = String("a_read_handed_to_the_insert_is_not_made_again")
    var r = rig(backend)
    var id = job_id("h")
    var made: Inserted
    try:
        made = r.jobs.insert_queued_after_get(
            new_job(id, full_spec(), 1), Optional[JobRecord]()
        )
    except e:
        raise Error(name + ": the first insert: " + String(e))
    check(made.created, name, "nothing handed, and nothing recorded")
    var stored = _job_of(r, id, name)
    var row = r.raw("job/h")
    _ = r.store[].take_reads()
    var again: Inserted
    try:
        again = r.jobs.insert_queued_after_get(
            new_job(id, full_spec(), 9), Optional[JobRecord](stored.copy())
        )
    except e:
        raise Error(name + ": the same job answers: " + String(e))
    check(
        not again.created and again.record == stored,
        name,
        "not the handed record",
    )
    var conflict = Optional[JobStoreError]()
    try:
        _ = r.jobs.insert_queued_after_get(
            new_job(id, whole_host_spec(), 0),
            Optional[JobRecord](stored.copy()),
        )
    except e:
        conflict = Optional[JobStoreError](e^)
    expect_refused(
        conflict,
        JobStoreError.job_id_conflict(id),
        name,
        "a different job is not a conflict",
    )
    check(
        len(r.store[].take_reads()) == 0,
        name,
        "the id was read again",
    )
    var late: Inserted
    try:
        late = r.jobs.insert_queued_after_get(
            new_job(id, full_spec(), 3), Optional[JobRecord]()
        )
    except e:
        raise Error(name + ": a stale read answers: " + String(e))
    check(
        not late.created and late.record == stored,
        name,
        "a stale read is not the stored job",
    )
    expect_opt_eq(r.raw("job/h"), row, name, "an answer wrote the row")
