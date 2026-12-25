# =============================================================================
# heartbeat.mojo: the periodic message, agent to server: `Heartbeat`, the
# check of its `providers_down` list (`check_providers_down`), and the claim a
# beat's swap facts make of a host's (`swap_claim`).
#
# The port of `Heartbeat`, its `Debug`, `check_providers_down` and
# `swap_claim` of
# crates/js-agent-wire/src/heartbeat.rs. `HeartbeatReply` is in reply.mojo;
# `HeldRun`/`check_held` are in held.mojo; `RunResult`, `Taint` and
# `ExclusiveRefusal` are in run_result.mojo.
#
# Differences from the Rust code:
#
#   - `Heartbeat.write_to` writes the Rust `{:?}` text with the session as
#     `".."`. The `{:?}` of a `NodeLoad` and of a job's result is not written
#     in full: a load prints as `NodeLoad { .. }` and a job's result as
#     `JobResult { .. }`; every other member prints as Rust prints it.
#   - A struct built by `Heartbeat(host_id, epoch, session, phase)` has the
#     lists empty and every optional none; set the others by assignment.
#   - `Heartbeat` is not `Equatable`: no Rust logic compares heartbeats.
# =============================================================================

from json import JsonValue

from js_types import SWAP_BYTES_KEY, ZSWAP_KEY, Shape
from js_types._debug import debug_quoted

from .check import At, count, distinct_strings, host_id, in_range, opt_ident, session
from .codec import (
    DecodeError,
    begin_array,
    begin_object,
    def_items,
    def_string,
    def_strings,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    member_index,
    opt_bool,
    opt_string,
    opt_u64,
    opt_value,
    parse_document,
    put_bool,
    put_opt_string,
    put_opt_u64,
    put_string,
    put_strings,
    put_u64,
    read_strings,
    req_string,
    req_u64,
    req_value,
    text_of,
)
from .error import Rule, ValidationError
from .held import HeldRun, check_held
from .limits import MAX_CAPABILITIES, MAX_DISK_GIB, MAX_MEMORY_BYTES, MAX_RESULTS
from .load import NodeLoad, lenient_load
from .log_sink import LogGrantState, lenient_log_grant_state
from .per_job import HeldJob, check_ids, check_jobs
from .refusal import INVALID_HEARTBEAT
from .rootfs import is_provider_name
from .run_result import ExclusiveRefusal, RunResult, Taint
from .vocab import Phase


struct Heartbeat(Copyable, Movable, Writable):
    """The periodic message, agent to server. Its `Writable` text is the Rust
    `{:?}` text with the session secret redacted to `".."`."""

    # The host's id.
    var host_id: String
    # The session epoch from the welcome.
    var epoch: UInt64
    # The session secret from the welcome, the one issued at the hello that
    # began this epoch. A heartbeat body with no `session` decodes as an empty
    # text so the rest of it can be read, and the server refuses it; `validate`
    # accepts an empty text for that reason and holds a present one to
    # `MAX_SESSION_LEN` and `[A-Za-z0-9._-]`.
    var session: String
    # The host's phase.
    var phase: Phase
    # Every run the agent holds, results not yet acknowledged included. An
    # agent of this release always sends it empty and lists its jobs in `jobs`.
    var held: List[HeldRun]
    # Run results the server has not yet acknowledged. An agent of this
    # release always sends it empty.
    var results: List[RunResult]
    # The taint report, until the server acknowledges it.
    var taint: Optional[Taint]
    # The taint the agent has found cleared, until the server acknowledges it
    # with `taint_ack`.
    var taint_cleared: Optional[Taint]
    # Whether the agent holds a taint as it sends this beat; absent from an
    # agent from before the field.
    var tainted: Optional[Bool]
    # The lease id of the exclusive lease the host has finished preparing for.
    # Not sent together with `exclusive_refused`.
    var exclusive_ready: Optional[String]
    # The host's refusal of an exclusive lease. Not sent together with
    # `exclusive_ready`.
    var exclusive_refused: Optional[ExclusiveRefusal]
    # What the host measured about itself. Telemetry: a load that is present
    # but malformed reads as none, and `validate` never looks at it.
    var load: Optional[NodeLoad]
    # The whole GiB of free scratch disk the host offers now, at most
    # `MAX_DISK_GIB`. Absent means unchanged.
    var disk_gib: Optional[UInt64]
    # The mount providers whose file system the agent finds gone: the whole
    # list, replacing the one the server holds. At most `MAX_CAPABILITIES`
    # names, each a provider's name, none twice. Absent means unchanged.
    var providers_down: Optional[List[String]]
    # Every job the agent holds that a job start started, keyed by job id: at
    # most `MAX_HELD`, no job id twice. Left out of the wire when empty.
    var jobs: List[HeldJob]
    # The job ids the agent retired on a stop for a job it did not hold: at
    # most `MAX_HELD`, none twice. Left out of the wire when empty.
    var retired_jobs: List[String]
    # What the agent holds of the host's log credential. Not checked beyond
    # decoding; a value that does not decode reads as absent.
    var log_grant_state: Optional[LogGrantState]
    # The beat's sequence in its session: the agent raises it for every
    # heartbeat it sends, and starts it again at 1 after each welcome.
    var seq: Optional[UInt64]
    # The host's swap size in bytes as the agent reads it now, at most
    # `MAX_MEMORY_BYTES`; absent means what the session's hello said.
    var swap_bytes: Optional[UInt64]
    # Whether zswap is on, as the agent reads it now; absent means what the
    # session's hello said.
    var zswap: Optional[Bool]

    def __init__(out self, var host_id: String, epoch: UInt64, var session: String, phase: Phase):
        """A heartbeat of the four required members; the lists are empty and
        every optional member is none."""
        self.host_id = host_id^
        self.epoch = epoch
        self.session = session^
        self.phase = phase
        self.held = List[HeldRun]()
        self.results = List[RunResult]()
        self.taint = None
        self.taint_cleared = None
        self.tainted = None
        self.exclusive_ready = None
        self.exclusive_refused = None
        self.load = None
        self.disk_gib = None
        self.providers_down = None
        self.jobs = List[HeldJob]()
        self.retired_jobs = List[String]()
        self.log_grant_state = None
        self.seq = None
        self.swap_bytes = None
        self.zswap = None

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a heartbeat as serde does: `host_id`, `epoch` and `phase` are
        required; `session`, `held`, `results`, `jobs` and `retired_jobs` read
        as empty when absent; every optional member reads as none when absent
        or `null`; `load` and `log_grant_state` read as none when they do not
        decode."""
        expect_object(v, "Heartbeat")
        var out = Self(
            req_string(v, "host_id"),
            req_u64(v, "epoch"),
            def_string(v, "session"),
            Phase.from_json(req_value(v, "phase")),
        )
        for x in def_items(v, "held"):
            out.held.append(HeldRun.from_json(x))
        for x in def_items(v, "results"):
            out.results.append(RunResult.from_json(x))
        var taint = opt_value(v, "taint")
        if taint:
            out.taint = Taint.from_json(taint.value())
        var cleared = opt_value(v, "taint_cleared")
        if cleared:
            out.taint_cleared = Taint.from_json(cleared.value())
        out.tainted = opt_bool(v, "tainted")
        out.exclusive_ready = opt_string(v, "exclusive_ready")
        var refused = opt_value(v, "exclusive_refused")
        if refused:
            out.exclusive_refused = ExclusiveRefusal.from_json(refused.value())
        var load_at = member_index(v, "load")
        if load_at >= 0:
            out.load = lenient_load(v.children[load_at])
        out.disk_gib = opt_u64(v, "disk_gib")
        var down = opt_value(v, "providers_down")
        if down:
            out.providers_down = read_strings(down.value(), "providers_down")
        for x in def_items(v, "jobs"):
            out.jobs.append(HeldJob.from_json(x))
        out.retired_jobs = def_strings(v, "retired_jobs")
        var grant_at = member_index(v, "log_grant_state")
        if grant_at >= 0:
            out.log_grant_state = lenient_log_grant_state(v.children[grant_at])
        out.seq = opt_u64(v, "seq")
        out.swap_bytes = opt_u64(v, "swap_bytes")
        out.zswap = opt_bool(v, "zswap")
        return out^

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """The heartbeat of the JSON `text`."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order: `session`, `held` and
        `results` always, an optional member only when present, `jobs` and
        `retired_jobs` only when not empty."""
        var sep = begin_object(buf)
        put_string(buf, sep, "host_id", self.host_id)
        put_u64(buf, sep, "epoch", self.epoch)
        put_string(buf, sep, "session", self.session)
        member(buf, sep, "phase")
        self.phase.write_json(buf)
        member(buf, sep, "held")
        var held = begin_array(buf)
        for h in self.held:
            item(buf, held)
            h.write_json(buf)
        end_array(buf)
        member(buf, sep, "results")
        var results = begin_array(buf)
        for r in self.results:
            item(buf, results)
            r.write_json(buf)
        end_array(buf)
        if self.taint:
            member(buf, sep, "taint")
            self.taint.value().write_json(buf)
        if self.taint_cleared:
            member(buf, sep, "taint_cleared")
            self.taint_cleared.value().write_json(buf)
        if self.tainted:
            put_bool(buf, sep, "tainted", self.tainted.value())
        put_opt_string(buf, sep, "exclusive_ready", self.exclusive_ready)
        if self.exclusive_refused:
            member(buf, sep, "exclusive_refused")
            self.exclusive_refused.value().write_json(buf)
        if self.load:
            member(buf, sep, "load")
            self.load.value().write_json(buf)
        put_opt_u64(buf, sep, "disk_gib", self.disk_gib)
        if self.providers_down:
            put_strings(buf, sep, "providers_down", self.providers_down.value())
        if len(self.jobs) > 0:
            member(buf, sep, "jobs")
            var jobs = begin_array(buf)
            for j in self.jobs:
                item(buf, jobs)
                j.write_json(buf)
            end_array(buf)
        if len(self.retired_jobs) > 0:
            put_strings(buf, sep, "retired_jobs", self.retired_jobs)
        if self.log_grant_state:
            member(buf, sep, "log_grant_state")
            self.log_grant_state.value().write_json(buf)
        put_opt_u64(buf, sep, "seq", self.seq)
        put_opt_u64(buf, sep, "swap_bytes", self.swap_bytes)
        if self.zswap:
            put_bool(buf, sep, "zswap", self.zswap.value())
        end_object(buf)

    def encode(self) -> String:
        """The heartbeat as compact JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the heartbeat against every bound of `limits`: the host id,
        the session when present, the held runs and results (no run id twice
        in either), the taints, the disk, the swap size, the providers down, the jobs and
        the retired job ids, and the exclusive reports. It reads no state:
        whether the epoch is current and whether the host is known is the
        server's."""
        var at = At("heartbeat", INVALID_HEARTBEAT)
        host_id(at.at("host_id"), self.host_id)
        if self.session.byte_length() != 0:
            session(at.at("session"), self.session)
        check_held(at.at("held"), self.held)
        var results = at.at("results")
        count(results, len(self.results), MAX_RESULTS)
        for result in self.results:
            result.check(at)
        var ids = List[String](capacity=len(self.results))
        for result in self.results:
            ids.append(result.run_id.copy())
        distinct_strings(results, ids)
        if self.taint:
            self.taint.value().check_at(at)
        if self.taint_cleared:
            self.taint_cleared.value().check_at(at)
        if self.disk_gib:
            in_range(at.at("disk_gib"), self.disk_gib.value(), 0, MAX_DISK_GIB)
        if self.swap_bytes:
            in_range(at.at("swap_bytes"), self.swap_bytes.value(), 0, MAX_MEMORY_BYTES)
        if self.providers_down:
            check_providers_down(at.at("providers_down"), self.providers_down.value())
        check_jobs(at, self.jobs)
        check_ids(at.at("retired_jobs"), self.retired_jobs)
        self._check_exclusive(at)

    def _check_exclusive(self, at: At) raises ValidationError:
        """The lease id of a ready or refused report, and that the two are not
        both sent."""
        opt_ident(at.at("exclusive_ready"), self.exclusive_ready)
        if self.exclusive_refused:
            self.exclusive_refused.value().check(at)
            if self.exclusive_ready:
                raise at.at("exclusive_refused").fail(Rule.Inconsistent)

    def write_to(self, mut writer: Some[Writer]):
        """Writes every member but `session`, which prints as `".."`: the
        secret never reaches a log or a panic message. The text is Rust's
        `{:?}` of the heartbeat."""
        writer.write("Heartbeat { host_id: ", debug_quoted(self.host_id))
        writer.write(", epoch: ", self.epoch)
        writer.write(", session: \"..\", phase: ", _pascal(self.phase.name()))
        writer.write(", held: ")
        var held = List[String]()
        for h in self.held:
            held.append(
                String("HeldRun { run_id: ")
                + debug_quoted(h.run_id)
                + ", state: "
                + _pascal(h.state.name())
                + " }"
            )
        writer.write(_list(held))
        var results = List[String]()
        for r in self.results:
            results.append(_debug_result(r))
        writer.write(", results: ", _list(results))
        writer.write(", taint: ", _debug_opt_taint(self.taint))
        writer.write(", taint_cleared: ", _debug_opt_taint(self.taint_cleared))
        writer.write(", tainted: ", _debug_opt_bool(self.tainted))
        writer.write(", exclusive_ready: ", _debug_opt_text(self.exclusive_ready))
        writer.write(", exclusive_refused: ")
        if self.exclusive_refused:
            ref refused = self.exclusive_refused.value()
            writer.write(
                "Some(ExclusiveRefusal { lease_id: ",
                debug_quoted(refused.lease_id),
                ", code: ",
                _pascal(refused.code.name()),
                ", detail: ",
                debug_quoted(refused.detail),
                " })",
            )
        else:
            writer.write("None")
        writer.write(", load: ", "Some(NodeLoad { .. })" if self.load else "None")
        writer.write(", disk_gib: ", _debug_opt_u64(self.disk_gib))
        writer.write(", providers_down: ")
        if self.providers_down:
            var names = List[String]()
            for n in self.providers_down.value():
                names.append(debug_quoted(n))
            writer.write("Some(", _list(names), ")")
        else:
            writer.write("None")
        var jobs = List[String]()
        for j in self.jobs:
            jobs.append(
                String("HeldJob { job_id: ")
                + debug_quoted(j.job_id)
                + ", state: "
                + _pascal(j.state.name())
                + ", result: "
                + ("Some(JobResult { .. })" if j.result else "None")
                + ", memory_bytes: "
                + _debug_opt_u64(j.memory_bytes)
                + " }"
            )
        writer.write(", jobs: ", _list(jobs))
        var retired = List[String]()
        for id in self.retired_jobs:
            retired.append(debug_quoted(id))
        writer.write(", retired_jobs: ", _list(retired))
        writer.write(", log_grant_state: ")
        if self.log_grant_state:
            ref state = self.log_grant_state.value()
            writer.write(
                "Some(LogGrantState { stale: ",
                "true" if state.stale else "false",
                ", until_ms: ",
                _debug_opt_u64(state.until_ms),
                " })",
            )
        else:
            writer.write("None")
        writer.write(", swap_bytes: ", _debug_opt_u64(self.swap_bytes))
        writer.write(", zswap: ", _debug_opt_bool(self.zswap))
        writer.write(" }")


def check_providers_down(at: At, down: List[String]) raises ValidationError:
    """The providers of `Heartbeat.providers_down`: at most `MAX_CAPABILITIES`,
    each a provider's name (`is_provider_name`), none twice."""
    count(at, len(down), MAX_CAPABILITIES)
    for name in down:
        if not is_provider_name(name):
            raise at.fail(Rule.BadChars)
    distinct_strings(at, down)


# ---- the Debug text ---------------------------------------------------------


def _pascal(wire: StaticString) -> String:
    """A wire spelling (`exited_unacked`, `memory-pressure`) as the Rust
    variant name (`ExitedUnacked`, `MemoryPressure`)."""
    var out = List[UInt8]()
    var up = True
    for b in String(wire).as_bytes():
        if b == 0x5F or b == 0x2D:
            up = True
        elif up:
            out.append(b - 32 if b >= 0x61 and b <= 0x7A else b)
            up = False
        else:
            out.append(b)
    return text_of(out)


def _list(parts: List[String]) -> String:
    var out = String("[")
    for i in range(len(parts)):
        if i > 0:
            out += ", "
        out += parts[i]
    out += "]"
    return out


def _debug_opt_text(value: Optional[String]) -> String:
    if value:
        return String("Some(") + debug_quoted(value.value()) + ")"
    return String("None")


def _debug_opt_u64(value: Optional[UInt64]) -> String:
    if value:
        return String("Some(") + String(value.value()) + ")"
    return String("None")


def _debug_opt_bool(value: Optional[Bool]) -> String:
    if value:
        return String("Some(true)") if value.value() else String("Some(false)")
    return String("None")


def _debug_opt_taint(value: Optional[Taint]) -> String:
    if not value:
        return String("None")
    ref t = value.value()
    return (
        String("Some(Taint { reason: ")
        + debug_quoted(t.reason)
        + ", run_id: "
        + _debug_opt_text(t.run_id)
        + ", check: "
        + _debug_opt_text(t.check)
        + " })"
    )


def _debug_result(r: RunResult) -> String:
    var code = String("None")
    if r.exit_code:
        code = String("Some(") + String(Int(r.exit_code.value())) + ")"
    var tail = String("None")
    if r.log_tail:
        ref t = r.log_tail.value()
        tail = (
            String("Some(LogTail { stdout: ")
            + debug_quoted(t.stdout)
            + ", stderr: "
            + debug_quoted(t.stderr)
            + ", truncated: "
            + ("true" if t.truncated else "false")
            + " })"
        )
    return (
        String("RunResult { run_id: ")
        + debug_quoted(r.run_id)
        + ", lease_id: "
        + debug_quoted(r.lease_id)
        + ", outcome: "
        + _pascal(r.outcome.name())
        + ", exit_code: "
        + code
        + ", detail: "
        + _debug_opt_text(r.detail)
        + ", log_tail: "
        + tail
        + " }"
    )


def swap_claim(claim: Shape, swap_bytes: Optional[UInt64], zswap: Optional[Bool]) -> Optional[Shape]:
    """The claim a host whose last claim was `claim` has after a heartbeat
    that reported `swap_bytes` and `zswap`: `claim` with each reported fact
    written over it as a hello writes it (`swap-bytes` the size in decimal
    bytes, `zswap` `true` when on and absent when off), or none when that
    changes nothing."""
    var capabilities = claim.capabilities()
    if swap_bytes:
        _ = capabilities.insert(String(SWAP_BYTES_KEY), String(swap_bytes.value()))
    if zswap:
        if zswap.value():
            _ = capabilities.insert(String(ZSWAP_KEY), "true")
        else:
            _ = capabilities.remove(String(ZSWAP_KEY))
    if capabilities == claim.capabilities():
        return None
    return Shape(claim.resources(), capabilities^)
