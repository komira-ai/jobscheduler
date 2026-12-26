# =============================================================================
# held.mojo: a run the agent already holds (`HeldRun`) and the held list of a
# hello or heartbeat (`check_held`).
#
# The port of `HeldRun` and `check_held` of crates/js-agent-wire/src/
# heartbeat.rs. The Rust crate keeps them in the heartbeat's module and
# `hello.rs` reads them; a Mojo package has no import cycles, so both messages
# read them from here.
# =============================================================================

from json import JsonValue

from .check import At, count, distinct_strings, ident
from .codec import (
    DecodeError,
    begin_object,
    end_object,
    expect_object,
    put_string,
    member,
    req_string,
    req_value,
)
from .error import ValidationError
from .limits import MAX_HELD
from .refusal import INVALID_HEARTBEAT
from .vocab import HeldState


@fieldwise_init
struct HeldRun(Copyable, Movable, Equatable):
    """A run the agent still holds after a restart or a lost session: it is
    listed in every heartbeat until the run's result is sent and acknowledged,
    so the server never sees a gap that would make it requeue running work."""

    # The run's id.
    var run_id: String
    # Where the run is.
    var state: HeldState

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `run_id` and `state`, both required; a state text this
        version does not know reads as `Unknown`."""
        expect_object(v, "HeldRun")
        return Self(req_string(v, "run_id"), HeldState.from_json(req_value(v, "state")))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"run_id":..,"state":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "run_id", self.run_id)
        member(buf, sep, "state")
        self.state.write_json(buf)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the run id."""
        self.check(At("held", INVALID_HEARTBEAT))

    def check(self, at: At) raises ValidationError:
        """Checks the run id as an id, under the field `held.run_id`."""
        ident(at.at("held.run_id"), self.run_id)

    def __eq__(self, other: Self) -> Bool:
        return self.run_id == other.run_id and self.state == other.state

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def check_held(at: At, held: List[HeldRun]) raises ValidationError:
    """The held list of a hello or heartbeat: at most `MAX_HELD` entries, each
    with a good run id, no run id twice."""
    count(at, len(held), MAX_HELD)
    var ids = List[String]()
    for run in held:
        run.check(at)
        ids.append(run.run_id)
    distinct_strings(at, ids)
