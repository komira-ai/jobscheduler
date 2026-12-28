# =============================================================================
# run_result.mojo: the run result and its neighbours of the heartbeat:
# `RunResult`, `Taint`, `RefusalReason`, `ExclusiveRefusal` and `ResultAck`.
#
# The port of the types of crates/js-agent-wire/src/heartbeat.rs that need
# neither `Command`, `Heartbeat` nor a per-job type (`HeldState`, `Outcome`,
# `Ack` and `LogTail` live in vocab.mojo).
#
# Differences from Rust:
#
#   - `RefusalReason` is serde's `from = "String"`: any text reads, and a text
#     it does not know reads as `SetupFailed`; a JSON kind that is not a
#     string is refused.
#   - `cut_detail` is the Rust `cut_detail` decoder, taking the text.
#   - the `exit_code` member is written through `write_i64`, as the codec has
#     no `i32` writer; the digits are the same.
# =============================================================================

from json import JsonValue

from .check import At, ident, opt_ident, opt_text, text
from .codec import (
    DecodeError,
    begin_object,
    def_string,
    end_object,
    expect_object,
    member,
    opt_i32,
    opt_string,
    opt_value,
    put_opt_string,
    put_string,
    read_string,
    req_string,
    req_value,
    write_i64,
    write_string,
)
from .error import Rule, ValidationError
from .limits import MAX_DETAIL_LEN, MAX_LOG_STREAM_LEN, MAX_REFUSAL_DETAIL, MAX_TAINT_TEXT_LEN
from .refusal import INVALID_HEARTBEAT, INVALID_REPLY
from .vocab import Ack, LogTail, Outcome


@fieldwise_init
struct RunResult(Copyable, Movable):
    """The result of one run, resent in every heartbeat until a `ResultAck`
    names it. An agent of this release sends none; a job's result travels in
    `jobs`."""

    # The run's id.
    var run_id: String
    # The lease the run was started under.
    var lease_id: String
    # How the run ended.
    var outcome: Outcome
    # The exit status, when the job exited by itself.
    var exit_code: Optional[Int32]
    # A refusal code or short text saying why, when the outcome is not a clean
    # exit.
    var detail: Optional[String]
    # The end of what the job printed, when the agent could read it.
    var log_tail: Optional[LogTail]

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The result of the object `{"run_id", "lease_id", "outcome"}` with
        the optional `exit_code`, `detail` and `log_tail`."""
        expect_object(v, "run_result")
        var run_id = req_string(v, "run_id")
        var lease_id = req_string(v, "lease_id")
        var outcome = Outcome.from_json(req_value(v, "outcome"))
        var exit_code = opt_i32(v, "exit_code")
        var detail = opt_string(v, "detail")
        var log_tail: Optional[LogTail] = None
        var tail = opt_value(v, "log_tail")
        if tail:
            log_tail = LogTail.from_json(tail.value())
        return Self(run_id^, lease_id^, outcome, exit_code, detail^, log_tail^)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out what is
        none."""
        var sep = begin_object(buf)
        put_string(buf, sep, "run_id", self.run_id)
        put_string(buf, sep, "lease_id", self.lease_id)
        member(buf, sep, "outcome")
        self.outcome.write_json(buf)
        if self.exit_code:
            member(buf, sep, "exit_code")
            write_i64(buf, Int64(self.exit_code.value()))
        put_opt_string(buf, sep, "detail", self.detail.copy())
        if self.log_tail:
            member(buf, sep, "log_tail")
            self.log_tail.value().write_json(buf)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the ids, the detail text, and that the exit status agrees
        with the outcome: a success exits with 0, a failure does not."""
        self.check(At("results", INVALID_HEARTBEAT))

    def check(self, at: At) raises ValidationError:
        """`validate` under the field and code of `at`."""
        ident(at.at("results.run_id"), self.run_id)
        ident(at.at("results.lease_id"), self.lease_id)
        opt_text(at.at("results.detail"), self.detail.copy(), MAX_DETAIL_LEN)
        if self.log_tail:
            # Free text, so only its length is checked (a log holds newlines
            # and escapes).
            ref tail = self.log_tail.value()
            if tail.stdout.byte_length() > MAX_LOG_STREAM_LEN:
                raise at.at("results.log_tail.stdout").fail(Rule.TooLong)
            if tail.stderr.byte_length() > MAX_LOG_STREAM_LEN:
                raise at.at("results.log_tail.stderr").fail(Rule.TooLong)
        if self.exit_code:
            var code = self.exit_code.value()
            if self.outcome == Outcome.Succeeded and code != 0:
                raise at.at("results.exit_code").fail(Rule.Inconsistent)
            if (self.outcome == Outcome.Failed or self.outcome == Outcome.FailedToStart) and code == 0:
                raise at.at("results.exit_code").fail(Rule.Inconsistent)


@fieldwise_init
struct Taint(Copyable, Movable):
    """A host's report that it can no longer be trusted clean, sent in every
    heartbeat until the server acknowledges it."""

    # A short code for why the host is tainted.
    var reason: String
    # The run whose job or cleanup led to it, when there is one.
    var run_id: Optional[String]
    # The check that found it, when a check did.
    var check: Optional[String]

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The taint of the object `{"reason"}` with the optional `run_id`
        and `check`."""
        expect_object(v, "taint")
        var reason = req_string(v, "reason")
        var run_id = opt_string(v, "run_id")
        var check = opt_string(v, "check")
        return Self(reason^, run_id^, check^)

    def write_json(self, mut buf: List[UInt8]):
        """Writes `reason`, then `run_id` and `check` when present."""
        var sep = begin_object(buf)
        put_string(buf, sep, "reason", self.reason)
        put_opt_string(buf, sep, "run_id", self.run_id.copy())
        put_opt_string(buf, sep, "check", self.check.copy())
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the reason, the run id and the check name."""
        self.check_at(At("taint", INVALID_HEARTBEAT))

    def check_at(self, at: At) raises ValidationError:
        """`validate` under the field and code of `at`. (Named `check_at`
        because `check` is a field.)"""
        text(at.at("taint.reason"), self.reason, MAX_TAINT_TEXT_LEN)
        opt_ident(at.at("taint.run_id"), self.run_id.copy())
        opt_text(at.at("taint.check"), self.check.copy(), MAX_TAINT_TEXT_LEN)


@fieldwise_init
struct RefusalReason(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a host will not take a whole-node lease. The scheduler acts on the
    code only and never parses the detail.

    An unknown code text reads as `SetupFailed`: a refusal this version
    cannot classify still counts as a failed prepare, never as a success."""

    var _v: UInt8

    # The host is not quiet: other work runs on it.
    comptime NotQuiet = RefusalReason(_v=0)
    # The host's noise is over the pool's bound.
    comptime NoiseOverBound = RefusalReason(_v=1)
    # The agent's setup failed. Also what a code this version does not know
    # reads as.
    comptime SetupFailed = RefusalReason(_v=2)
    # The host is not safe to hand over whole.
    comptime HostUnsafe = RefusalReason(_v=3)
    # The host cannot serve a whole-node lease at all.
    comptime Unsupported = RefusalReason(_v=4)

    def name(self) -> StaticString:
        """The wire text (`not-quiet`, `noise-over-bound`, `setup-failed`,
        `host-unsafe`, `unsupported`)."""
        if self._v == 0:
            return "not-quiet"
        elif self._v == 1:
            return "noise-over-bound"
        elif self._v == 3:
            return "host-unsafe"
        elif self._v == 4:
            return "unsupported"
        return "setup-failed"

    @staticmethod
    def parse(text: String) -> Self:
        """The reason `text` names; any other text is `SetupFailed`."""
        if text == "not-quiet":
            return Self.NotQuiet
        if text == "noise-over-bound":
            return Self.NoiseOverBound
        if text == "host-unsafe":
            return Self.HostUnsafe
        if text == "unsupported":
            return Self.Unsupported
        return Self.SetupFailed

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The reason of a JSON string; any other JSON kind is refused."""
        return Self.parse(read_string(v, "code"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


def cut_detail(text: String) -> String:
    """A refusal detail cut to the longest prefix within `MAX_REFUSAL_DETAIL`
    bytes that ends on a character boundary, so a long detail is shortened
    instead of failing the heartbeat."""
    if text.byte_length() <= MAX_REFUSAL_DETAIL:
        return text.copy()
    var bytes = text.as_bytes()
    var end = MAX_REFUSAL_DETAIL
    # A byte of the form 10xxxxxx continues a character, so a cut before it
    # splits one.
    while (bytes[end] & 0xC0) == 0x80:
        end -= 1
    return String(text[byte=0:end])


@fieldwise_init
struct ExclusiveRefusal(Copyable, Movable):
    """An agent's refusal of an exclusive lease it was told to prepare for.

    Decoding cuts a `detail` over `MAX_REFUSAL_DETAIL` bytes (see
    `cut_detail`); `validate` does not cut: it refuses a detail over the
    bound, a sender's own check. An empty detail is accepted without the text
    check; a non-empty one holds no control or format character."""

    # The lease the refusal is for.
    var lease_id: String
    # Why, as a code from the bounded set.
    var code: RefusalReason
    # Free text for a person.
    var detail: String

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The refusal of the object `{"lease_id", "code"}` with the
        optional `detail`, cut to the bound."""
        expect_object(v, "exclusive_refused")
        var lease_id = req_string(v, "lease_id")
        var code = RefusalReason.from_json(req_value(v, "code"))
        var detail = cut_detail(def_string(v, "detail"))
        return Self(lease_id^, code, detail^)

    def write_json(self, mut buf: List[UInt8]):
        """Writes `lease_id`, `code` and `detail`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "lease_id", self.lease_id)
        member(buf, sep, "code")
        self.code.write_json(buf)
        put_string(buf, sep, "detail", self.detail)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the lease id and the detail."""
        self.check(At("exclusive_refused", INVALID_HEARTBEAT))

    def check(self, at: At) raises ValidationError:
        """`validate` under the field and code of `at`."""
        ident(at.at("exclusive_refused.lease_id"), self.lease_id)
        if self.detail.byte_length() == 0:
            return
        text(at.at("exclusive_refused.detail"), self.detail, MAX_REFUSAL_DETAIL)


@fieldwise_init
struct ResultAck(Copyable, Movable):
    """The server's acknowledgement of one run result; the agent then drops
    it. A server of this release sends none."""

    # The run the result was for.
    var run_id: String
    # The verdict.
    var ack: Ack

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The acknowledgement of the object `{"run_id", "ack"}`."""
        expect_object(v, "result_ack")
        var run_id = req_string(v, "run_id")
        var ack = Ack.from_json(req_value(v, "ack"))
        return Self(run_id^, ack)

    def write_json(self, mut buf: List[UInt8]):
        """Writes `run_id` and `ack`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "run_id", self.run_id)
        member(buf, sep, "ack")
        self.ack.write_json(buf)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the run id."""
        self.check(At("result_acks", INVALID_REPLY))

    def check(self, at: At) raises ValidationError:
        """`validate` under the field and code of `at`."""
        ident(at.at("result_acks.run_id"), self.run_id)
