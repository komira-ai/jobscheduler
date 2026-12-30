# =============================================================================
# js_job_conformance/flawed.mojo -- harnesses that each break one rule
# =============================================================================
#
# A check that cannot fail proves nothing. `Flawed[D]` is the real service
# harness with one hook broken, so the scenarios that depend on that hook must
# fail and the others must not (test_flawed.mojo says which):
#
#   - `ALWAYS_TAKEN`: a step reports taken whatever the service answered, so a
#     refused move is not seen as refused.
#   - `OTHER_CLIENT`: the client is named something other than the caller the
#     jobs record.
#   - `NO_TIME`: `advance` does nothing, so no wait and no retention passes.
#   - `NO_SWEEP`: `sweep` does nothing, so no ended job is ever deleted.
#   - `STEP_ERROR`: a step fails with an error that has no text, so a scenario
#     that makes one ends with the suite's own text for it.
# =============================================================================

from js_job_service.status import CallStatus

from js_job_conformance.harness import JobHarness, Step
from js_job_conformance.service_harness import ServiceHarness

comptime ALWAYS_TAKEN = 0
"""A step reports taken whatever the service answered."""
comptime OTHER_CLIENT = 1
"""The client is named something other than the caller the jobs record."""
comptime NO_TIME = 2
"""`advance` does nothing."""
comptime NO_SWEEP = 3
"""`sweep` does nothing."""
comptime STEP_ERROR = 4
"""A step fails with an error that has no text."""


struct Flawed[D: Int](JobHarness):
    """The real service harness with the flaw `D` (one of the constants of
    this module)."""

    var inner: ServiceHarness

    def __init__(out self) raises:
        self.inner = ServiceHarness()

    @staticmethod
    def fresh() raises -> Self:
        return Self()

    def call(
        mut self, path: String, body: List[UInt8]
    ) raises CallStatus -> List[UInt8]:
        return self.inner.call(path, body)

    def client_name(self) -> String:
        comptime if Self.D == OTHER_CLIENT:
            return String("someone-else")
        else:
            return self.inner.client_name()

    def retention_ns(self) -> UInt64:
        return self.inner.retention_ns()

    def step(mut self, job: String, step: Step) raises -> Bool:
        comptime if Self.D == STEP_ERROR:
            raise Error("")
        var taken = self.inner.step(job, step)
        comptime if Self.D == ALWAYS_TAKEN:
            return True
        else:
            return taken

    def advance(mut self, by_ns: UInt64) raises:
        comptime if Self.D == NO_TIME:
            return
        else:
            self.inner.advance(by_ns)

    def sweep(mut self) raises:
        comptime if Self.D == NO_SWEEP:
            return
        else:
            self.inner.sweep()
