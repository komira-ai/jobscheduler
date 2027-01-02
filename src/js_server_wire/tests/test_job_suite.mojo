# =============================================================================
# test_job_suite.mojo: js-conformance's job-service suite (js_job_conformance,
# the 15 scenarios of `Scenario::ALL`) against the BUILT program, over the
# wire: every call of a scenario is a gRPC call to the program's job port.
#
# `WireHarness` is the port of `ServiceHarness` to a running program. Its
# `call` is `calls.grpc_call` (the code, the message and the refusal of the
# details, as the program answered them). What no client can do, the harness
# does as a second server over the same Postgres database would: `step` moves
# a job on the job tables of the test's own process (the placing pass, an
# agent's start, run and exit, a lost host, a failed start), `sweep` runs the
# retention sweep on them, and `advance` moves the clock of both the program
# and those tables through the offset file of js_server_wire_clock: the
# program is the test build `js-lease-server-clocked`, the shipped program
# with its clock read from that file.
#
# Each scenario runs on a program and a database of its own. Before it, the
# harness writes the row of one host (`HOST`, the pool's shape) and moves the
# clock six hours on, so the host is known and lost: admission counts a lost
# host as capable (js_sched `can_ever_serve`), so a submit is admitted, and the
# program's own placement pass offers no lost host, so it places nothing a
# scenario did not place itself. The tick is a day apart (`--tick 24h`), so the
# program's own job pass does not run while a scenario does.
#
# Not run over the wire, with its reason: `CallbackOnceAfterRetries`. The
# program's callback deliverers claim a due callback as soon as it is due;
# the scenario's `DeliverCallback` step would race them for the claim. The
# delivery itself is asserted by js_server's test_callbacks_* and the
# scenario by the in-process suite (js_job_conformance test_service_suite).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_job_conformance.harness import JobHarness, Step
from js_job_conformance.service_harness import DELIVERER, HOST, Gone, booked
from js_job_conformance.suite import SCENARIO_COUNT, run_scenario, scenario_names
from js_job_service.status import CallStatus
from js_jobs import (
    InstanceId,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    NodeHello,
    Output,
    RandomIds,
    Retention,
    StartFailure,
)
from js_jobs._ordered import OrderedMap
from js_server_passes import Freed, PassMetrics, end_or_retry, free_allocation, lose_absent
from js_server_passes.testing_rows import shape_with
from js_state.postgres import PostgresConfig, PostgresStore
from js_state_testdb import TestServer
from js_types import CallbackAnswer, HostId, Shape
from js_wire import Phase

from js_server_wire.calls import grpc_call
from js_server_wire.running import Running, port_of, value_after
from js_server_wire.setup import CLIENT, CLOCKED, files, job_args, joined, scratch, staged, store_args
from js_server_wire_clock import CLOCK_FLAG, FileClock, advance_file

comptime _Store = PostgresStore[FileClock]
comptime _Jobs = JobStore[_Store, RandomIds]

comptime _HOUR_NS: UInt64 = 3_600 * 1_000_000_000

comptime _CALLBACK_SCENARIO = 14
"""`CallbackOnceAfterRetries`, which is not run over the wire (see the header)."""


def _known_host(jobs: _Jobs) raises:
    """Writes the row of `HOST`: the pool's shape on `x86_64`, serving."""
    var pairs = List[Tuple[String, String]]()
    pairs.append(("arch", "x86_64"))
    _ = jobs.hello_node(
        HostId.new(HOST),
        NodeHello(
            session=None,
            pool=String("burst"),
            claim=Optional[Shape](shape_with(pairs)),
            shape=Optional[Shape](shape_with(pairs)),
            labels=OrderedMap[String, String](),
            phase=Phase.Serving,
            agent_process=None,
            agent_version=None,
            swap_bytes=None,
            agent_start_secs=None,
            silence_limit_ms=None,
        ),
    )


struct WireHarness(JobHarness):
    """The built program over a database of its own, with the hooks."""

    var running: Running
    var port: UInt16
    var jobs: ArcPointer[_Jobs]
    var clock_file: String

    def __init__(out self, var running: Running, port: UInt16, var jobs: ArcPointer[_Jobs], clock_file: String):
        self.running = running^
        self.port = port
        self.jobs = jobs^
        self.clock_file = clock_file.copy()

    @staticmethod
    def fresh() raises -> Self:
        raise Error("a WireHarness is started over a database of a test server: WireHarness.over")

    @staticmethod
    def over(server: TestServer, index: Int) raises -> WireHarness:
        """The program of scenario `index`, over a new database on `server`,
        listening, with the one host known and lost."""
        var database = "suite_" + String(index)
        server.create_database(database)
        var dir = scratch(database)
        files(dir)
        var clock_file = dir + "clock"
        advance_file(clock_file, 0)
        var url = server.config_url(database)
        var args = List[String]()
        args.append(String(CLOCK_FLAG) + "=" + clock_file)
        args = joined(args^, job_args(dir, "24h"))
        args = joined(args^, store_args(dir, url))
        args.append(String("--job-retention"))
        args.append(String("1m"))
        var running = Running.start(staged(String(CLOCKED)), args)
        var line = running.stderr_line("listening for the job service")
        var port = port_of(value_after(line, "addr="))
        var opened: _Store
        try:
            opened = _Store.open(PostgresConfig.parse(url)).with_clock(FileClock(clock_file))
        except e:
            raise Error("the test's store: " + String(e))
        var store = ArcPointer[_Store](opened^)
        var tables = _Jobs.new(store, RandomIds())
        var jobs = ArcPointer[_Jobs](tables^.with_retention(Retention.new(Retention.MIN_NS)))
        _known_host(jobs[])
        advance_file(clock_file, 6 * _HOUR_NS)
        return WireHarness(running^, port, jobs^, clock_file)

    def stop(mut self) raises:
        """Stops the program with SIGTERM; it must exit 0."""
        self.running.terminate()
        var exit = self.running.wait()
        assert_equal(Int(exit.exit_code), 0, self.running.stderr)

    def call(mut self, path: String, body: List[UInt8]) raises CallStatus -> List[UInt8]:
        return grpc_call(self.port, path, body)

    def client_name(self) -> String:
        return String(CLIENT)

    def retention_ns(self) -> UInt64:
        return self.jobs[].retention().window_ns()

    def advance(mut self, by_ns: UInt64) raises:
        advance_file(self.clock_file, by_ns)

    def sweep(mut self) raises:
        _ = self.jobs[].tick()

    def step(mut self, job: String, step: Step) raises -> Bool:
        """As `ServiceHarness.step`, on the test's own job tables over the
        program's database."""
        var parsed = Optional[JobId]()
        try:
            parsed = Optional[JobId](JobId.parse(job))
        except:
            return False
        var id = parsed.take()
        var found = self.jobs[].get_job(id)
        if not found:
            return False
        ref record = found.value()
        var state = record.state.copy()
        if step.kind == Step.PLACE:
            var now = self.jobs[].now()
            var waits = record.attempt.retry_not_before()
            if waits and now < waits.value():
                return False
            try:
                _ = self.jobs[].place(id, HostId.new(HOST), booked())
                return True
            except:
                return False
        if step.kind == Step.START:
            return self._moved(id, state, JobState.Starting)
        if step.kind == Step.RUN:
            return self._moved(id, state, JobState.Running)
        if step.kind == Step.EXIT:
            if state.is_ended():
                return False
            try:
                _ = self.jobs[].end_job(id, JobEnd.exited(step.code, Output()))
                return True
            except:
                return False
        if step.kind == Step.HOST_LOST:
            if not (state == JobState.Placed or state == JobState.Starting or state == JobState.Running):
                return False
            _ = lose_absent(self.jobs[], Gone(), PassMetrics())
            return True
        if step.kind == Step.START_FAILED:
            return self._start_failed(record.copy(), state)
        return self._deliver(id)

    def _moved(self, id: JobId, state: JobState, next: JobState) -> Bool:
        try:
            _ = self.jobs[].transition(id, state, next)
            return True
        except:
            return False

    def _start_failed(self, record: JobRecord, state: JobState) raises -> Bool:
        if not (state == JobState.Placed or state == JobState.Starting):
            return False
        var id = record.id.copy()
        var settled = end_or_retry(self.jobs[], record, JobEnd.failed_to_start(StartFailure.StartTimeout), PassMetrics())
        if settled.is_retried():
            _ = free_allocation(self.jobs[], id, Freed.HostConfirmed)
        return True

    def _deliver(self, job: JobId) raises -> Bool:
        var now = self.jobs[].now()
        var claims = self.jobs[].claim_callbacks(InstanceId(String(DELIVERER)), now, 1)
        for i in range(len(claims)):
            if claims[i].job == job:
                self.jobs[].answer_callback(claims[i], CallbackAnswer.Delivered(), now)
                return True
        return False


def test_the_built_program_passes_the_job_service_suite_over_the_wire() raises:
    """Every scenario but `CallbackOnceAfterRetries` passes against the built
    program, each on a program and a database of its own, in `Scenario::ALL`
    order; the failure text lists every verdict."""
    var server = TestServer.start()
    var names = scenario_names()
    var text = String()
    var failed = 0
    for i in range(SCENARIO_COUNT):
        if i == _CALLBACK_SCENARIO:
            text += names[i] + ": not run over the wire (the program's deliverers claim a due callback)\n"
            continue
        var harness = WireHarness.over(server, i)
        var verdict = String()
        try:
            run_scenario(harness, i)
        except e:
            verdict = String(e)
        harness.stop()
        if verdict.byte_length() > 0:
            failed += 1
            text += names[i] + ": FAILED " + verdict + "\n"
        else:
            text += names[i] + ": passed\n"
    server.stop()
    assert_equal(failed, 0, text)
    assert_true(names[_CALLBACK_SCENARIO] == "CallbackOnceAfterRetries")


def main() raises:
    test_the_built_program_passes_the_job_service_suite_over_the_wire()
    print("test_job_suite: PASS")
