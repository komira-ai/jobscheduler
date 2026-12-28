# =============================================================================
# per_job.mojo: the results a host agent reports by job id: `JobResult` and
# its `JobUsage`, the `HeldJob` that lists one in a heartbeat, the
# `JobResultAck` that answers one, and the list checks of a heartbeat and a
# reply (`check_jobs`, `check_ids`, `check_job_acks`).
#
# The port of the result part of crates/js-agent-wire/src/per_job.rs. The job
# start (`BookedResources`, `JobStartSpec`) is ported apart, and the series
# types (`CpuPeak`, `CpuSeries`, `CpuThrottle`, `MemorySeries`) are in
# series.mojo, `StopReason` in vocab.mojo.
#
# A result is resent in every heartbeat until a `JobResultAck` names the job.
# Its telemetry members (`logs`, `usage`, `cpu_series`, `memory_series`,
# `host_memory`, and the counters inside a usage) never refuse it: each is
# read leniently, and a value that does not decode reads as absent (or false).
#
# Differs from Rust:
#   - Rust's one generic `log_sink::lenient::<T>` is one small reader per
#     type here (`_lenient_*`), as Mojo has no serde to be generic over;
#   - the derived `PartialEq` of the types is not ported: nothing in the crate
#     compares them; tests compare their encoded text.
# =============================================================================

from json import JsonValue

from .check import At, count, distinct_strings, ident, opt_text
from .codec import (
    last_wins,
    DecodeError,
    begin_object,
    def_value,
    end_object,
    expect_object,
    member,
    opt_i32,
    opt_string,
    opt_value,
    put_bool,
    put_i64,
    put_opt_string,
    put_opt_u64,
    put_string,
    put_u64,
    read_bool,
    read_u64,
    req_string,
    req_u64,
    req_value,
    text_of,
)
from .error import Rule, ValidationError
from .limits import MAX_DETAIL_LEN, MAX_HELD, MAX_LOG_STREAM_LEN, MAX_RESULTS
from .log_sink import LogReport, lenient_log_report
from .refusal import INVALID_HEARTBEAT
from .series import CpuPeak, CpuSeries, CpuThrottle, MemorySeries
from .vocab import Ack, HeldState, LogTail, Outcome


# ---- lenient readers --------------------------------------------------------


def _lenient_u64(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[UInt64]:
    """The `u64` member `name` read leniently: absent, `null` and a value that
    is not a `u64` read as none."""
    var given = def_value(obj, name)
    if not given:
        return None
    try:
        return read_u64(given.value(), name)
    except:
        return None


def _lenient_flag(obj: JsonValue, name: StringSlice) raises DecodeError -> Bool:
    """The flag member `name` read leniently: a value that is not a boolean
    reads as false."""
    var given = def_value(obj, name)
    if not given:
        return False
    try:
        return read_bool(given.value(), name)
    except:
        return False


def _lenient_usage(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[JobUsage]:
    """The `usage` member read leniently: a value that is not a usage reads as
    none."""
    var given = def_value(obj, name)
    if not given:
        return None
    try:
        return JobUsage.from_json(last_wins(given.value()))
    except:
        return None


def _lenient_throttle(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[CpuThrottle]:
    """The `cpu_throttle` member read leniently."""
    var given = def_value(obj, name)
    if not given:
        return None
    try:
        return CpuThrottle.from_json(last_wins(given.value()))
    except:
        return None


def _lenient_peak(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[CpuPeak]:
    """The `cpu_peak` member read leniently."""
    var given = def_value(obj, name)
    if not given:
        return None
    try:
        return CpuPeak.from_json(last_wins(given.value()))
    except:
        return None


def _lenient_cpu_series(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[CpuSeries]:
    """The `cpu_series` member read leniently: a value that is not a well
    formed series reads as none."""
    var given = def_value(obj, name)
    if not given:
        return None
    try:
        return CpuSeries.from_json(last_wins(given.value()))
    except:
        return None


def _lenient_memory_series(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[MemorySeries]:
    """The `memory_series` member read leniently: a value that is not a well
    formed series reads as none."""
    var given = def_value(obj, name)
    if not given:
        return None
    try:
        return MemorySeries.from_json(last_wins(given.value()))
    except:
        return None


def _lenient_logs(obj: JsonValue) raises DecodeError -> Optional[LogReport]:
    """The `logs` member read leniently."""
    var given = def_value(obj, "logs")
    if not given:
        return None
    return lenient_log_report(given.value())


# ---- JobUsage ---------------------------------------------------------------


@fieldwise_init
struct JobUsage(ImplicitlyCopyable, Copyable, Movable):
    """What one job used while it ran, as its host read it from the job's
    control group once it ended. The first two numbers are measured: an agent
    that cannot read one sends no usage at all, so a zero is a measured zero.
    The rest are optional: each is absent for an agent from before it and when
    the agent could not read that counter, and a value that does not decode
    reads as absent and leaves the rest of the usage intact."""

    # The most memory the job's group held at once, in bytes (`memory.peak`).
    var peak_memory_bytes: UInt64
    # The CPU time the job's group used, in microseconds (`usage_usec` of
    # `cpu.stat`).
    var cpu_usage_usec: UInt64
    # The job group's CPU throttle counters when it ended.
    var cpu_throttle: Optional[CpuThrottle]
    # The time, in microseconds, some task of the group waited for a CPU.
    var cpu_pressure_some_usec: Optional[UInt64]
    # The most CPU the group used over any window of its run.
    var cpu_peak: Optional[CpuPeak]
    # The most swap the group held at once, in bytes (`memory.swap.peak`).
    var peak_swap_bytes: Optional[UInt64]
    # The most open files the job's processes held together at one sample.
    var peak_open_files: Optional[UInt64]

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a usage: the two measured numbers are required, every counter
        is read leniently."""
        expect_object(v, "JobUsage")
        var peak_memory_bytes = req_u64(v, "peak_memory_bytes")
        var cpu_usage_usec = req_u64(v, "cpu_usage_usec")
        return Self(
            peak_memory_bytes,
            cpu_usage_usec,
            _lenient_throttle(v, "cpu_throttle"),
            _lenient_u64(v, "cpu_pressure_some_usec"),
            _lenient_peak(v, "cpu_peak"),
            _lenient_u64(v, "peak_swap_bytes"),
            _lenient_u64(v, "peak_open_files"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the usage; the counters only when present."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "peak_memory_bytes", self.peak_memory_bytes)
        put_u64(buf, sep, "cpu_usage_usec", self.cpu_usage_usec)
        if self.cpu_throttle:
            member(buf, sep, "cpu_throttle")
            self.cpu_throttle.value().write_json(buf)
        put_opt_u64(buf, sep, "cpu_pressure_some_usec", self.cpu_pressure_some_usec)
        if self.cpu_peak:
            member(buf, sep, "cpu_peak")
            self.cpu_peak.value().write_json(buf)
        put_opt_u64(buf, sep, "peak_swap_bytes", self.peak_swap_bytes)
        put_opt_u64(buf, sep, "peak_open_files", self.peak_open_files)
        end_object(buf)

    def encode(self) -> String:
        """The usage as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)


# ---- JobResult --------------------------------------------------------------


@fieldwise_init
struct JobResult(Copyable, Movable):
    """The result of one job, resent in every heartbeat (inside its `HeldJob`)
    until a `JobResultAck` names the job. The fields and their bounds are those
    of a run's result."""

    # The job's id.
    var job_id: String
    # The allocation the job was started under.
    var allocation_id: String
    # How the job ended.
    var outcome: Outcome
    # The exit status, when the job exited by itself.
    var exit_code: Optional[Int32]
    # A refusal code or short text saying why, when the outcome is not a clean
    # exit.
    var detail: Optional[String]
    # The end of what the job printed, when the agent could read it.
    var log_tail: Optional[LogTail]
    # What the capture saw of each stream, from a runtime that uploads live
    # logs. Never part of the result's acceptance: a value that does not
    # decode reads as absent, and `validate` does not look at it.
    var logs: Optional[LogReport]
    # The code of an input the host provides that failed while the job ran
    # (`input-unreadable`, `host-port-lost`, ...). The failure is then the
    # host's, whatever the outcome and exit status, which are kept as they
    # were.
    var input_failure: Optional[String]
    # What the job's control group used, when the agent could read it. Never
    # part of the result's acceptance.
    var usage: Optional[JobUsage]
    # The job's CPU second by second over its run. Never part of the result's
    # acceptance: a value that does not decode reads as absent.
    var cpu_series: Optional[CpuSeries]
    # The job's non-file memory second by second over its run. Never part of
    # the result's acceptance.
    var memory_series: Optional[MemorySeries]
    # Whether the kernel's OOM killer ended the job because its host ran short
    # of memory, not for a memory limit inside its lease. Left out when false;
    # a value that is not a boolean reads as false.
    var host_memory: Bool

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a result: the ids and the outcome are required, the other
        members optional, and the telemetry members read leniently."""
        expect_object(v, "JobResult")
        var job_id = req_string(v, "job_id")
        var allocation_id = req_string(v, "allocation_id")
        var outcome = Outcome.from_json(req_value(v, "outcome"))
        var exit_code = opt_i32(v, "exit_code")
        var detail = opt_string(v, "detail")
        var log_tail = Optional[LogTail]()
        var tail = opt_value(v, "log_tail")
        if tail:
            log_tail = LogTail.from_json(tail.value())
        var logs = _lenient_logs(v)
        var input_failure = opt_string(v, "input_failure")
        var usage = _lenient_usage(v, "usage")
        var cpu_series = _lenient_cpu_series(v, "cpu_series")
        var memory_series = _lenient_memory_series(v, "memory_series")
        var host_memory = _lenient_flag(v, "host_memory")
        return Self(
            job_id^,
            allocation_id^,
            outcome,
            exit_code,
            detail^,
            log_tail^,
            logs^,
            input_failure^,
            usage^,
            cpu_series^,
            memory_series^,
            host_memory,
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the result in declaration order, an absent member and a false
        `host_memory` left out."""
        var sep = begin_object(buf)
        put_string(buf, sep, "job_id", self.job_id)
        put_string(buf, sep, "allocation_id", self.allocation_id)
        member(buf, sep, "outcome")
        self.outcome.write_json(buf)
        if self.exit_code:
            put_i64(buf, sep, "exit_code", Int64(self.exit_code.value()))
        put_opt_string(buf, sep, "detail", self.detail)
        if self.log_tail:
            member(buf, sep, "log_tail")
            self.log_tail.value().write_json(buf)
        if self.logs:
            member(buf, sep, "logs")
            self.logs.value().write_json(buf)
        put_opt_string(buf, sep, "input_failure", self.input_failure)
        if self.usage:
            member(buf, sep, "usage")
            self.usage.value().write_json(buf)
        if self.cpu_series:
            member(buf, sep, "cpu_series")
            self.cpu_series.value().write_json(buf)
        if self.memory_series:
            member(buf, sep, "memory_series")
            self.memory_series.value().write_json(buf)
        if self.host_memory:
            put_bool(buf, sep, "host_memory", True)
        end_object(buf)

    def encode(self) -> String:
        """The result as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the ids, the detail, the input failure, the log tail and that
        the exit status agrees with the outcome, as a run's result is checked.
        It does not look at `logs`. The input failure is bounded as `detail`
        is; its code is not checked against a list."""
        self.check(At("jobs", INVALID_HEARTBEAT))

    def logs_report(self) -> Optional[LogReport]:
        """The result's report when it has one in which neither stream dropped
        more bytes than it had; none otherwise."""
        if self.logs:
            if self.logs.value().consistent():
                return self.logs.value().copy()
        return None

    def check(self, at: At) raises ValidationError:
        """The checks of `validate`, under the field and code of `at`."""
        ident(at.at("jobs.result.job_id"), self.job_id)
        ident(at.at("jobs.result.allocation_id"), self.allocation_id)
        opt_text(at.at("jobs.result.detail"), self.detail, MAX_DETAIL_LEN)
        opt_text(at.at("jobs.result.input_failure"), self.input_failure, MAX_DETAIL_LEN)
        if self.log_tail:
            if self.log_tail.value().stdout.byte_length() > MAX_LOG_STREAM_LEN:
                raise at.at("jobs.result.log_tail.stdout").fail(Rule.TooLong)
            if self.log_tail.value().stderr.byte_length() > MAX_LOG_STREAM_LEN:
                raise at.at("jobs.result.log_tail.stderr").fail(Rule.TooLong)
        if self.exit_code:
            var code = self.exit_code.value()
            var exit = at.at("jobs.result.exit_code")
            if self.outcome == Outcome.Succeeded and code != 0:
                raise exit.fail(Rule.Inconsistent)
            if (self.outcome == Outcome.Failed or self.outcome == Outcome.FailedToStart) and code == 0:
                raise exit.fail(Rule.Inconsistent)


# ---- HeldJob ----------------------------------------------------------------


@fieldwise_init
struct HeldJob(Copyable, Movable):
    """A job the agent holds, keyed by job id. A job stays listed until its
    container and scratch are gone and its result is acknowledged."""

    # The job's id.
    var job_id: String
    # Where the job is.
    var state: HeldState
    # The job's result, once it has ended, until a `JobResultAck` names the
    # job.
    var result: Optional[JobResult]
    # The memory the running job holds now, in bytes. Telemetry, not checked:
    # a value that is not a `u64` reads as absent.
    var memory_bytes: Optional[UInt64]

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a listing: the id and the state are required, the result
        optional and the memory read leniently."""
        expect_object(v, "HeldJob")
        var job_id = req_string(v, "job_id")
        var state = HeldState.from_json(req_value(v, "state"))
        var result = Optional[JobResult]()
        var given = opt_value(v, "result")
        if given:
            result = JobResult.from_json(given.value())
        return Self(job_id^, state, result^, _lenient_u64(v, "memory_bytes"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the listing; an absent result and memory are left out."""
        var sep = begin_object(buf)
        put_string(buf, sep, "job_id", self.job_id)
        member(buf, sep, "state")
        self.state.write_json(buf)
        if self.result:
            member(buf, sep, "result")
            self.result.value().write_json(buf)
        put_opt_u64(buf, sep, "memory_bytes", self.memory_bytes)
        end_object(buf)

    def encode(self) -> String:
        """The listing as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the job id and the result; a result names the job it is
        listed under."""
        self.check(At("jobs", INVALID_HEARTBEAT))

    def check(self, at: At) raises ValidationError:
        """The checks of `validate`, under the field and code of `at`."""
        ident(at.at("jobs.job_id"), self.job_id)
        if not self.result:
            return
        self.result.value().check(at)
        if self.result.value().job_id != self.job_id:
            raise at.at("jobs.result.job_id").fail(Rule.Inconsistent)


def check_jobs(at: At, jobs: List[HeldJob]) raises ValidationError:
    """The job listing of a heartbeat: at most `MAX_HELD` jobs, no job id
    twice."""
    var listed = at.at("jobs")
    count(listed, len(jobs), MAX_HELD)
    for job in jobs:
        job.check(at)
    var ids = List[String](capacity=len(jobs))
    for job in jobs:
        ids.append(job.job_id.copy())
    distinct_strings(listed, ids)


def check_ids(at: At, ids: List[String]) raises ValidationError:
    """A list of job ids (`retired_jobs` of a heartbeat, `retired_acks` of a
    reply): at most `MAX_HELD` ids, each a good id, none twice."""
    count(at, len(ids), MAX_HELD)
    for id in ids:
        ident(at, id)
    distinct_strings(at, ids)


# ---- JobResultAck -----------------------------------------------------------


@fieldwise_init
struct JobResultAck(Copyable, Movable):
    """The server's verdict on the result of one job; the agent then drops the
    result. An `Ack.Unknown` keeps the result."""

    # The job the result was for.
    var job_id: String
    # The verdict.
    var ack: Ack

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads an acknowledgement: both members are required."""
        expect_object(v, "JobResultAck")
        var job_id = req_string(v, "job_id")
        return Self(job_id^, Ack.from_json(req_value(v, "ack")))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"job_id":..,"ack":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "job_id", self.job_id)
        member(buf, sep, "ack")
        self.ack.write_json(buf)
        end_object(buf)

    def encode(self) -> String:
        """The acknowledgement as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)


def check_job_acks(at: At, acks: List[JobResultAck]) raises ValidationError:
    """The `job_acks` of a reply: at most `MAX_RESULTS`, each a good job id,
    none twice."""
    var field = at.at("job_acks")
    count(field, len(acks), MAX_RESULTS)
    for ack in acks:
        ident(field, ack.job_id)
    var ids = List[String](capacity=len(acks))
    for ack in acks:
        ids.append(ack.job_id.copy())
    distinct_strings(field, ids)
