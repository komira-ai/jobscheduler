# =============================================================================
# reply.mojo: the answer to a heartbeat: `HeartbeatReply`, and what its
# validation finds, command by command (`ReplyCheck`, `RefusedCommand`).
#
# The port of `HeartbeatReply`, `RefusedCommand`, `ReplyCheck`, `Taken` and
# `commands_or_unknown` of crates/js-agent-wire/src/heartbeat.rs.
#
# Differences from Rust:
#
#   - `ReplyCheck.commands` holds the indices into `HeartbeatReply.commands`
#     of the commands that passed (Rust holds references), in the reply's
#     order; no command is copied.
#   - A verdict of `ReplyCheck` is an `Optional[ValidationError]`: none is
#     Rust's `Ok(())`.
#   - `HeartbeatReply.check_acks` is public, as Mojo has no private method
#     a test of the same package could call.
#   - `commands` is read by `Command.lenient`: a command that does not
#     decode reads as `Command.unknown()`; a `commands` that is not an array
#     (or is `null`) is still refused.
#   - `Taken` keeps its job ids and GPU indices in lists, not sets.
# =============================================================================

from json import JsonValue

from .check import At, count, distinct_strings, opt_ident
from .codec import (
    DecodeError,
    begin_array,
    begin_object,
    def_bool,
    def_items,
    def_strings,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    opt_string,
    opt_value,
    parse_document,
    put_bool,
    put_string,
    put_strings,
    text_of,
)
from .command import Command
from .error import Rule, ValidationError
from .limits import MAX_COMMANDS, MAX_RESULTS
from .log_sink import LogGrant, lenient_log_grant
from .per_job import JobResultAck, check_ids, check_job_acks
from .refusal import INVALID_LOG_CREDENTIAL, INVALID_REPLY
from .run_result import ResultAck, Taint


@fieldwise_init
struct RefusedCommand(Copyable, Movable):
    """One command of a reply that failed validation, and why."""

    # Where the command sits in `HeartbeatReply.commands`.
    var index: Int
    # The rule it broke; its `code` is the refusal code for it.
    var error: ValidationError


struct ReplyCheck(Copyable, Movable):
    """What `HeartbeatReply.validate` found, command by command.

    The agent acts on every command in `commands`, and on every `JobStop`
    among them even when a `JobStart` of the same reply is in `refused`. One
    bad command never costs the commands beside it. Each verdict below is
    none when the part is acceptable; when it is an error the agent ignores
    that part and still acts on `commands`."""

    # The indices of the commands that passed, in the order the reply lists
    # them. An unknown command passes and is in here; the agent skips it.
    var commands: List[Int]
    # The commands that did not pass: refused one by one, never acted on.
    var refused: List[RefusedCommand]
    # `result_acks`: at most `MAX_RESULTS`, each with a good run id, none
    # twice.
    var acks: Optional[ValidationError]
    # The lease id of `exclusive`.
    var exclusive: Optional[ValidationError]
    # `job_acks`: at most `MAX_RESULTS`, each with a good job id, none twice.
    var job_acks: Optional[ValidationError]
    # `retired_acks`: at most `MAX_HELD` good job ids, none twice.
    var retired_acks: Optional[ValidationError]
    # `unknown_jobs`: at most `MAX_HELD` good job ids, none twice.
    var unknown_jobs: Optional[ValidationError]
    # `log_grant`: none when there is no grant; otherwise an error under
    # `INVALID_LOG_CREDENTIAL` naming the field that failed.
    var log_grant: Optional[ValidationError]
    # `host_taint`: none when there is no taint; otherwise held to the bounds
    # of a heartbeat's taint, an error under `INVALID_REPLY` naming the field
    # of the taint that failed, such as `taint.reason`.
    var host_taint: Optional[ValidationError]

    def __init__(
        out self,
        var commands: List[Int],
        var refused: List[RefusedCommand],
        acks: Optional[ValidationError],
        exclusive: Optional[ValidationError],
        job_acks: Optional[ValidationError],
        retired_acks: Optional[ValidationError],
        unknown_jobs: Optional[ValidationError],
        log_grant: Optional[ValidationError],
        host_taint: Optional[ValidationError],
    ):
        self.commands = commands^
        self.refused = refused^
        self.acks = acks
        self.exclusive = exclusive
        self.job_acks = job_acks
        self.retired_acks = retired_acks
        self.unknown_jobs = unknown_jobs
        self.log_grant = log_grant
        self.host_taint = host_taint


struct _Taken(Copyable, Movable):
    """The job ids and GPU indices the accepted job starts of a reply
    name."""

    var jobs: List[String]
    var gpus: List[UInt32]

    def __init__(out self):
        self.jobs = List[String]()
        self.gpus = List[UInt32]()

    def admit(mut self, at: At, command: Command) raises ValidationError:
        """Checks one command and, when it is a job start, records what it
        names. A start that names a job id or a GPU an earlier accepted start
        names is refused as `Rule.Duplicate`."""
        command.validate()
        if not command.is_job_start():
            return
        ref spec = command.start.value()
        var gpu_taken = False
        for gpu in spec.booked.gpu_indices:
            for taken in self.gpus:
                if taken == gpu:
                    gpu_taken = True
        if gpu_taken:
            raise at.fail(Rule.Duplicate)
        for job in self.jobs:
            if job == spec.job_id:
                raise at.fail(Rule.Duplicate)
        self.jobs.append(spec.job_id.copy())
        for gpu in spec.booked.gpu_indices:
            self.gpus.append(gpu)


def _verdict_ids(at: At, ids: List[String]) -> Optional[ValidationError]:
    """The verdict of `check_ids` as an optional error."""
    try:
        check_ids(at, ids)
    except e:
        return Optional[ValidationError](e)
    return None


struct HeartbeatReply(Copyable, Movable):
    """The answer to a heartbeat. Every member may be left out, so a server
    that does not yet send one is still understood."""

    # What the agent is to do now. A command that does not decode reads as
    # `Command.unknown()`.
    var commands: List[Command]
    # The run results the server has dealt with. A server of this release
    # always sends it empty.
    var result_acks: List[ResultAck]
    # Whether the taint report was recorded; the agent then stops sending it.
    var taint_ack: Bool
    # Whether the cleared taint was recorded; the agent then ends its taint.
    # Left out of the text when false.
    var taint_cleared_ack: Bool
    # The taint the server holds for the host once it has taken this
    # heartbeat. Informational; held to the bounds of a heartbeat's taint
    # (`ReplyCheck.host_taint`).
    var host_taint: Optional[Taint]
    # The lease id of an exclusive lease granted to this host: the agent is to
    # prepare for it.
    var exclusive: Optional[String]
    # The job results the server has dealt with, by job id. Left out when
    # empty.
    var job_acks: List[JobResultAck]
    # The ids of the heartbeat's `retired_jobs` the server has recorded. Left
    # out when empty.
    var retired_acks: List[String]
    # The ids of the heartbeat's `jobs` the server holds no record of for this
    # host; the agent keeps them running and tells its operator. Left out when
    # empty.
    var unknown_jobs: List[String]
    # The host's log credential, one for every job on the host. A value that
    # does not decode reads as none, and a bad one is reported in
    # `ReplyCheck.log_grant`.
    var log_grant: Optional[LogGrant]
    # Whether the agent is to send its next heartbeat at once instead of after
    # the interval. Left out when false.
    var beat_now: Bool

    def __init__(
        out self,
        var commands: List[Command] = List[Command](),
        var result_acks: List[ResultAck] = List[ResultAck](),
        taint_ack: Bool = False,
        taint_cleared_ack: Bool = False,
        var host_taint: Optional[Taint] = None,
        var exclusive: Optional[String] = None,
        var job_acks: List[JobResultAck] = List[JobResultAck](),
        var retired_acks: List[String] = List[String](),
        var unknown_jobs: List[String] = List[String](),
        var log_grant: Optional[LogGrant] = None,
        beat_now: Bool = False,
    ):
        self.commands = commands^
        self.result_acks = result_acks^
        self.taint_ack = taint_ack
        self.taint_cleared_ack = taint_cleared_ack
        self.host_taint = host_taint^
        self.exclusive = exclusive^
        self.job_acks = job_acks^
        self.retired_acks = retired_acks^
        self.unknown_jobs = unknown_jobs^
        self.log_grant = log_grant^
        self.beat_now = beat_now

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object; every member is optional. `commands` is an
        array whose elements each read by `Command.lenient`; `log_grant` that
        does not decode reads as none."""
        expect_object(v, "HeartbeatReply")
        var commands = List[Command]()
        for element in def_items(v, "commands"):
            commands.append(Command.lenient(element))
        var result_acks = List[ResultAck]()
        for element in def_items(v, "result_acks"):
            result_acks.append(ResultAck.from_json(element))
        var host_taint = Optional[Taint](None)
        var taint_value = opt_value(v, "host_taint")
        if taint_value:
            host_taint = Taint.from_json(taint_value.value())
        var job_acks = List[JobResultAck]()
        for element in def_items(v, "job_acks"):
            job_acks.append(JobResultAck.from_json(element))
        var log_grant = Optional[LogGrant](None)
        var grant_value = opt_value(v, "log_grant")
        if grant_value:
            log_grant = lenient_log_grant(grant_value.value())
        return Self(
            commands^,
            result_acks^,
            def_bool(v, "taint_ack"),
            def_bool(v, "taint_cleared_ack"),
            host_taint^,
            opt_string(v, "exclusive"),
            job_acks^,
            def_strings(v, "retired_acks"),
            def_strings(v, "unknown_jobs"),
            log_grant^,
            def_bool(v, "beat_now"),
        )

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """Reads a reply from JSON text."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `commands`, `result_acks` and `taint_ack`, then the members
        that are set: `taint_cleared_ack`, `host_taint`, `exclusive`,
        `job_acks`, `retired_acks`, `unknown_jobs`, `log_grant`, `beat_now`."""
        var sep = begin_object(buf)
        member(buf, sep, "commands")
        var commands = begin_array(buf)
        for command in self.commands:
            item(buf, commands)
            command.write_json(buf)
        end_array(buf)
        member(buf, sep, "result_acks")
        var acks = begin_array(buf)
        for ack in self.result_acks:
            item(buf, acks)
            ack.write_json(buf)
        end_array(buf)
        put_bool(buf, sep, "taint_ack", self.taint_ack)
        if self.taint_cleared_ack:
            put_bool(buf, sep, "taint_cleared_ack", True)
        if self.host_taint:
            member(buf, sep, "host_taint")
            self.host_taint.value().write_json(buf)
        if self.exclusive:
            put_string(buf, sep, "exclusive", self.exclusive.value())
        if len(self.job_acks) > 0:
            member(buf, sep, "job_acks")
            var job_acks = begin_array(buf)
            for ack in self.job_acks:
                item(buf, job_acks)
                ack.write_json(buf)
            end_array(buf)
        if len(self.retired_acks) > 0:
            put_strings(buf, sep, "retired_acks", self.retired_acks)
        if len(self.unknown_jobs) > 0:
            put_strings(buf, sep, "unknown_jobs", self.unknown_jobs)
        if self.log_grant:
            member(buf, sep, "log_grant")
            self.log_grant.value().write_json(buf)
        if self.beat_now:
            put_bool(buf, sep, "beat_now", True)
        end_object(buf)

    def encode(self) -> String:
        """The reply as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) -> ReplyCheck:
        """Checks the reply the way the agent must before it acts on it.

        Every command is checked on its own (`Command.validate`); a job start
        that names a job id or a GPU index an earlier accepted job start of
        the reply already names is refused too, and so is every command at an
        index of `MAX_COMMANDS` or more (the first `MAX_COMMANDS` are still
        read, so a `JobStop` early in a reply from a server with a higher cap
        is not lost). See `ReplyCheck` for what the agent does with the
        answer."""
        var at = At("reply", INVALID_REPLY)
        var taken = _Taken()
        var commands = List[Int]()
        var refused = List[RefusedCommand]()
        for index in range(len(self.commands)):
            try:
                if index < MAX_COMMANDS:
                    taken.admit(at.at("commands"), self.commands[index])
                else:
                    raise at.at("commands").fail(Rule.TooMany)
                commands.append(index)
            except e:
                refused.append(RefusedCommand(index, e))
        var acks = Optional[ValidationError](None)
        try:
            self.check_acks(at)
        except e:
            acks = Optional[ValidationError](e)
        var exclusive = Optional[ValidationError](None)
        try:
            opt_ident(at.at("exclusive"), self.exclusive.copy())
        except e:
            exclusive = Optional[ValidationError](e)
        var job_acks = Optional[ValidationError](None)
        try:
            check_job_acks(at, self.job_acks)
        except e:
            job_acks = Optional[ValidationError](e)
        var log_grant = Optional[ValidationError](None)
        if self.log_grant:
            try:
                self.log_grant.value().check(At("log_grant", INVALID_LOG_CREDENTIAL))
            except e:
                log_grant = Optional[ValidationError](e)
        var host_taint = Optional[ValidationError](None)
        if self.host_taint:
            try:
                self.host_taint.value().check_at(At("host_taint", INVALID_REPLY))
            except e:
                host_taint = Optional[ValidationError](e)
        return ReplyCheck(
            commands^,
            refused^,
            acks,
            exclusive,
            job_acks,
            _verdict_ids(at.at("retired_acks"), self.retired_acks),
            _verdict_ids(at.at("unknown_jobs"), self.unknown_jobs),
            log_grant,
            host_taint,
        )

    def check_acks(self, at: At) raises ValidationError:
        """Checks `result_acks`: at most `MAX_RESULTS`, each with a good run
        id, none twice."""
        count(at.at("result_acks"), len(self.result_acks), MAX_RESULTS)
        for ack in self.result_acks:
            ack.check(at)
        var ids = List[String](capacity=len(self.result_acks))
        for ack in self.result_acks:
            ids.append(ack.run_id.copy())
        distinct_strings(at.at("result_acks"), ids)
