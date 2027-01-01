# =============================================================================
# testing.mojo: the job tables, jobs and ends the tests of the passes share.
#
# The port of the helpers of crates/js-lease-server/src/agent_api_job_rig.rs
# that need no server: `BOOKED` (`booked_share`), `image`, `spec`, `tables` and `placed`; with
# the helpers the J28 tests of retry, alloc and loss each wrote for themselves
# (`policy`, `sized`, `run`, `reread`, `exited`, `secs`) and `outcomes`, the
# list of retries a `PassMetrics` answers after that many of one kind.
#
# This module is in the package, not in `tests/`, so that the tests of every
# pass build on one copy and its lines are measured.
#
# Differences from the Rust code:
# - `tables()` is a `js_jobs_suite` `Rig` over the in-memory store: the rig
#   holds the store's manual clock (`Rig.clock`, which a test moves with
#   `advance_ns`), the wrapper that fails or races the next commit and the job
#   store (`Rig.jobs`). Rust's `tables_on(clock, retention)` is a rig whose
#   `jobs` the test gives its own retention.
# - A `Duration` is a `UInt64` of nanoseconds.
# - `spec` takes the retry policy of the job (Rust sets `spec.retry` after
#   calling `spec()`); `sized` is `spec` with its memory and CPU left to the
#   history.
# - The server, the registry and the fake agent of that file (`Rig`,
#   `FakeAgent`) are not here: they come with the passes that need them.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    Booked,
    Constraints,
    DeclaredPort,
    IdSource,
    JobCallback,
    JobEnd,
    JobFiles,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    JobStore,
    Needs,
    NetworkPolicy,
    NewJob,
    Output,
    VmJob,
)
from js_jobs._ordered import OrderedMap
from js_jobs_suite.harness import Rig, rig
from js_state import Flaw, Store
from js_state_conformance import FakeBackend
from js_types import (
    HistoryKey,
    HostId,
    ImageDigestRef,
    Labels,
    Resources,
    RetryPolicy,
)
from js_wire import HostPort, JobMount, Layer

from .metrics import RetryOutcome

comptime Tables = Rig[FakeBackend]
"""The job tables over the in-memory store, behind the wrapper that fails or
races a commit, on a clock at zero."""

comptime START_MS: UInt64 = 5_000_000
"""When a rig's clock starts: the registry's reading, in milliseconds."""


def tables() raises -> Tables:
    """Empty job tables over a fresh in-memory store that can fail a commit, so
    a test without a server runs the code a heartbeat does."""
    return rig(FakeBackend(Flaw.NONE))


def secs(n: UInt64) -> UInt64:
    """`n` seconds in nanoseconds."""
    return n * 1_000_000_000


def image() -> String:
    """The image every job runs: `team/app` by a digest of 64 `a`."""
    return "team/app@sha256:" + "a" * 64


def booked_share() -> Booked:
    """What a job placed with no other word books: a share of a host with no
    GPU, 1500 millicores of CPU, 1 GiB of memory and 2 GiB of disk."""
    return Booked.shape(1500, UInt64(1) << 30, UInt64(2) << 30, 0, 0)


def booked(memory: UInt64) -> Booked:
    """A share of a host that books `memory` bytes of memory, with the CPU and
    the disk of `booked_share`."""
    return Booked.shape(1500, memory, UInt64(2) << 30, 0, 0)


def policy(max_attempts: UInt32) -> RetryPolicy:
    """A retry policy of `max_attempts` attempts with the default waits."""
    return RetryPolicy(
        max_attempts=max_attempts,
        initial_backoff_ns=Optional[UInt64](),
        max_backoff_ns=Optional[UInt64](),
    )


def _spec_needing(
    needs: Needs, retry: Optional[RetryPolicy]
) raises -> JobSpec:
    """A job that runs `run --fast` from `image` for at most ten minutes under
    `retry`, asking for `needs`, with no network and no port."""
    var command = List[String]()
    command.append("run")
    var args = List[String]()
    args.append("--fast")
    return JobSpec(
        image=Optional[ImageDigestRef](ImageDigestRef.parse(image())),
        command=command^,
        args=args^,
        env=OrderedMap[String, String](),
        needs=needs.copy(),
        constraints=Constraints.default(),
        wall_limit_secs=600,
        network=NetworkPolicy.Nothing,
        ports=List[DeclaredPort](),
        files=JobFiles(),
        labels=Labels(),
        layers=List[Layer](),
        mounts=List[JobMount](),
        host_ports=List[HostPort](),
        history_key=Optional[HistoryKey](),
        retry=retry.copy(),
        callback=Optional[JobCallback](),
        vm=Optional[VmJob](),
    )


def spec(retry: Optional[RetryPolicy]) raises -> JobSpec:
    """A job that runs `run --fast` from `image` for at most ten minutes, with
    no network, asking for 1500 millicores and 1 GiB, under `retry`."""
    return _spec_needing(
        Needs.shape(
            Resources.new(1500, UInt64(1) << 30, 0, Optional[String]())
        ),
        retry,
    )


def sized(retry: Optional[RetryPolicy]) raises -> JobSpec:
    """`spec` with its memory and CPU left to the job's history (it asks for
    none)."""
    return _spec_needing(
        Needs.shape(Resources.new(0, 0, 0, Optional[String]())), retry
    )


def placed[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    id: String,
    on: String,
    var spec: JobSpec,
    booking: Booked,
) raises -> Tuple[JobRecord, AllocationRecord]:
    """Records the job `id` with `spec` and places it on the host `on` with
    `booking`; its records."""
    var job = JobId.parse(id)
    _ = jobs.insert_queued(
        NewJob(
            id=Optional[JobId](job.copy()),
            spec=spec^,
            priority=0,
            client=None,
        )
    )
    return jobs.place(job, HostId.new(on), booking)


def run[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> JobRecord:
    """Moves the placed job `id` to running; its record."""
    _ = jobs.transition(id, JobState.Placed, JobState.Starting)
    return jobs.transition(id, JobState.Starting, JobState.Running)


def reread[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> JobRecord:
    """The record of the job `id`, which the store must hold."""
    return jobs.get_job(id).value().copy()


def exited(code: Int32) -> JobEnd:
    """An exit with `code` and no output."""
    return JobEnd.exited(code, Output())


def outcomes(outcome: RetryOutcome, count: Int) -> List[RetryOutcome]:
    """`count` retries, each told as `outcome`: what `PassMetrics.retried`
    answers after that many retries of one kind."""
    var out = List[RetryOutcome]()
    for _ in range(count):
        out.append(outcome)
    return out^
