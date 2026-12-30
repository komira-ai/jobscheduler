# =============================================================================
# js_job_conformance/harness.mojo -- the harness a job service is held to
# =============================================================================
#
# The port of `JobHarness`, `Step` and the spec builders of crates/js-conformance/
# src/jobs/mod.rs. A scenario talks to the service through `JobHarness.call` (the
# surface every client uses: a call by path with the request's bytes, answered
# with the response's bytes or a `CallStatus`) and drives what no client can
# through the other hooks: the scheduler placing a job, the agent starting and
# ending it, the host being lost, the callback being delivered, and time.
#
# Differences from the Rust trait:
#
#   - `call` takes a path and bytes where the Rust `client()` hands out a tonic
#     client; the scenarios encode and decode the messages themselves.
#   - `fresh()` is the maker of a harness (Rust passes `run` a closure): `run_all`
#     asks the type for one harness per scenario.
#   - `step`, `advance` and `sweep` raise: a hook whose own write to the store
#     fails is an error of the run (the Rust hooks `expect` and panic), not a
#     refused move.
#   - Durations are nanoseconds.
# =============================================================================

from js_job_service.status import CallStatus
from js_job_service.testing import blank
from js_proto.job import JobSpec, RetryPolicy

comptime WALL_SECONDS: UInt64 = 600
"""The wall limit of `spec`: ten minutes."""

comptime NS_PER_SECOND: UInt64 = 1_000_000_000
"""Nanoseconds in a second."""


@fieldwise_init
struct Step(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """One move of a job's state machine that only the server itself makes."""

    comptime PLACE = 0
    comptime START = 1
    comptime RUN = 2
    comptime EXIT = 3
    comptime HOST_LOST = 4
    comptime START_FAILED = 5
    comptime DELIVER_CALLBACK = 6

    var kind: Int
    """Which move."""
    var code: Int32
    """The exit code of `Exit`; 0 for every other move."""

    @staticmethod
    def Place() -> Self:
        """The placing pass puts the job on a host: queued to placed."""
        return Self(Self.PLACE, 0)

    @staticmethod
    def Start() -> Self:
        """The agent reports the job starting: placed to starting."""
        return Self(Self.START, 0)

    @staticmethod
    def Run() -> Self:
        """The agent reports the job running: starting to running."""
        return Self(Self.RUN, 0)

    @staticmethod
    def Exit(code: Int32) -> Self:
        """The agent reports the job's process ended with `code`: running to
        succeeded (code 0) or failed (any other code)."""
        return Self(Self.EXIT, code)

    @staticmethod
    def HostLost() -> Self:
        """The job's host is lost while the job is placed, starting or
        running."""
        return Self(Self.HOST_LOST, 0)

    @staticmethod
    def StartFailed() -> Self:
        """The job's start fails for a cause of its host: the job is placed or
        starting."""
        return Self(Self.START_FAILED, 0)

    @staticmethod
    def DeliverCallback() -> Self:
        """One try of the job's completion callback, answered 2xx."""
        return Self(Self.DELIVER_CALLBACK, 0)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.code == other.code

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the step as Rust's `Debug` does: `Place`, `Exit(3)`."""
        if self.kind == Self.PLACE:
            writer.write("Place")
        elif self.kind == Self.START:
            writer.write("Start")
        elif self.kind == Self.RUN:
            writer.write("Run")
        elif self.kind == Self.EXIT:
            writer.write("Exit(", self.code, ")")
        elif self.kind == Self.HOST_LOST:
            writer.write("HostLost")
        elif self.kind == Self.START_FAILED:
            writer.write("StartFailed")
        else:
            writer.write("DeliverCallback")


trait JobHarness(Deinitable, Movable):
    """A job service under test, with the hooks that do what no client can."""

    @staticmethod
    def fresh() raises -> Self:
        """A harness over a service with no jobs."""
        ...

    def call(
        mut self, path: String, body: List[UInt8]
    ) raises CallStatus -> List[UInt8]:
        """The call at `path` (`/jobscheduler.v1.JobService/<Rpc>`) with the
        request's bytes, as the client `client_name` names makes it: the
        response's bytes, or the status the service refused it with."""
        ...

    def client_name(self) -> String:
        """The name the service gives the caller of `call`: the name a
        submitted job records."""
        ...

    def retention_ns(self) -> UInt64:
        """How long the service keeps an ended job's result, in nanoseconds:
        from the job's end until its result reads as expired."""
        ...

    def step(mut self, job: String, step: Step) raises -> Bool:
        """Makes `step` on job `job` as the server's placing pass or an agent
        heartbeat would. False when the job is in no state that `step` starts
        from (or no job has that id): the job is left as it was."""
        ...

    def advance(mut self, by_ns: UInt64) raises:
        """Moves the service's clock forward by `by_ns`."""
        ...

    def sweep(mut self) raises:
        """Runs the service's retention sweep once: every ended job whose
        retention has ended is deleted."""
        ...


def image() -> String:
    """The pinned image every scenario's job runs."""
    return "registry.example/conformance@sha256:" + String("a") * 64


def spec(id: String) raises -> JobSpec:
    """The spec every scenario submits, with job id `id`: a pinned image, one
    command, the `WALL_SECONDS` wall limit, no needs, no labels."""
    var made = blank[JobSpec]()
    made.job_id = id.copy()
    made.image = image()
    made.command = "true"
    made.wall_limit_seconds = Optional[UInt64](WALL_SECONDS)
    return made^


def other_spec(id: String) raises -> JobSpec:
    """`spec` with `args` set: the same id, another job."""
    var made = spec(id)
    made.args.append("other")
    return made^


def retry_policy(
    max_attempts: UInt32, initial: UInt32, longest: UInt32
) raises -> RetryPolicy:
    """A policy of `max_attempts` attempts waiting `initial` seconds before
    the second and at most `longest` between any two."""
    var policy = blank[RetryPolicy]()
    policy.max_attempts = max_attempts
    policy.initial_backoff_seconds = Optional[UInt32](initial)
    policy.max_backoff_seconds = Optional[UInt32](longest)
    return policy^
