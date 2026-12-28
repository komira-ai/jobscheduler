# =============================================================================
# answer.mojo: what a provider answers: the machines it holds, and the outcome
# of an acquire and of a release.
#
# The port of `js_elastic::answer` (crates/js-elastic/src/answer.rs). The calls
# block and each is bound by the time limit of the client under it; a call that
# runs out of time answers `Acquired.Unknown()`, `Released.Unknown()` or an
# error, never a guess.
#
# What differs from the Rust crate: `Acquired.Deferred` holds its wait as
# milliseconds (`wait_ms`), and its text form says `wait_ms`.
# =============================================================================

from js_types._debug import debug_quoted

from .ids import HostRef, _opt_str_eq, _write_opt_str

# The longest status text kept.
comptime _STATUS_KEPT: Int = 40


struct HostStatus(Copyable, Movable, Equatable, Writable):
    """A machine's status. A value a provider adds later reads as `Unknown`;
    one unknown value never fails a list. Written as its variant name, with the
    text of `Unknown` quoted in parentheses."""

    var _tag: UInt8
    var _text: String

    def __init__(out self, tag: UInt8, var text: String):
        self._tag = tag
        self._text = text^

    @staticmethod
    def Booting() -> Self:
        """Starting."""
        return Self(0, String(""))

    @staticmethod
    def Active() -> Self:
        """Up."""
        return Self(1, String(""))

    @staticmethod
    def Unhealthy() -> Self:
        """Up and failing its health check."""
        return Self(2, String(""))

    @staticmethod
    def Terminated() -> Self:
        """Gone."""
        return Self(3, String(""))

    @staticmethod
    def Terminating() -> Self:
        """Being terminated."""
        return Self(4, String(""))

    @staticmethod
    def Preempted() -> Self:
        """Reclaimed by the provider. Whether it still bills is the provider's
        to say."""
        return Self(5, String(""))

    @staticmethod
    def Unknown(var text: String) -> Self:
        """A status this package does not know, printable ASCII only and
        shortened. Treat it as a machine that exists and may bill."""
        return Self(6, text^)

    @staticmethod
    def parse(text: String) -> Self:
        """The status named by `text`, in the lower case words providers use.
        Any other text is `Unknown`, cut to its printable ASCII characters and
        to 40 of them."""
        if text == "booting":
            return Self.Booting()
        if text == "active":
            return Self.Active()
        if text == "unhealthy":
            return Self.Unhealthy()
        if text == "terminated":
            return Self.Terminated()
        if text == "terminating":
            return Self.Terminating()
        if text == "preempted":
            return Self.Preempted()
        var kept = List[UInt8]()
        for b in text.as_bytes():
            if len(kept) >= _STATUS_KEPT:
                break
            if b >= 0x21 and b <= 0x7E:
                kept.append(b)
        return Self.Unknown(String(unsafe_from_utf8=Span(kept)))

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self._tag == 6

    def unknown_text(self) -> String:
        """The text of `Unknown`; empty for any other status."""
        if self._tag == 6:
            return self._text
        return String("")

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag != 6 or self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant as Rust's `Debug` does."""
        if self._tag == 0:
            writer.write("Booting")
        elif self._tag == 1:
            writer.write("Active")
        elif self._tag == 2:
            writer.write("Unhealthy")
        elif self._tag == 3:
            writer.write("Terminated")
        elif self._tag == 4:
            writer.write("Terminating")
        elif self._tag == 5:
            writer.write("Preempted")
        else:
            writer.write("Unknown(", debug_quoted(self._text), ")")


def _write_host_ref(id: HostRef, mut writer: Some[Writer]):
    """Writes `id` as Rust's `Debug` of a `HostRef` does."""
    writer.write("HostRef(", debug_quoted(id.as_str()), ")")


@fieldwise_init
struct Held(Copyable, Movable, Equatable, Writable):
    """A machine this scheduler launched."""

    # The provider's id for it.
    var id: HostRef
    # The acquire id it carries, empty when the provider's marks do not hold
    # one.
    var acquire: String
    # The name, when it has one.
    var name: Optional[String]
    # The id of the offer it was launched from.
    var offer: String
    # The zone it runs in, when the provider has zones.
    var zone: Optional[String]
    # The status.
    var status: HostStatus
    # When the machine's reserved block ends, in seconds since the Unix epoch
    # (UTC): the provider takes it back then. None for a machine that runs
    # until it is released.
    var ends_unix_seconds: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        if self.id != other.id or self.acquire != other.acquire:
            return False
        if not _opt_str_eq(self.name, other.name):
            return False
        if self.offer != other.offer or not _opt_str_eq(self.zone, other.zone):
            return False
        if self.status != other.status:
            return False
        if self.ends_unix_seconds and other.ends_unix_seconds:
            return self.ends_unix_seconds.value() == other.ends_unix_seconds.value()
        return (not self.ends_unix_seconds) and (not other.ends_unix_seconds)

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the machine as Rust's `Debug` does."""
        writer.write("Held { id: ")
        _write_host_ref(self.id, writer)
        writer.write(", acquire: ", debug_quoted(self.acquire), ", name: ")
        _write_opt_str(self.name, writer)
        writer.write(", offer: ", debug_quoted(self.offer), ", zone: ")
        _write_opt_str(self.zone, writer)
        writer.write(", status: ", self.status, ", ends_unix_seconds: ")
        if self.ends_unix_seconds:
            writer.write("Some(", self.ends_unix_seconds.value(), ")")
        else:
            writer.write("None")
        writer.write(" }")


@fieldwise_init
struct Claim(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What the markers of a machine say about whose it is. Written as its
    variant name."""

    var _v: UInt8

    # Every marker is whole and carries this scheduler's id.
    comptime Ours = Claim(_v=0)
    # Some mark of this scheduler's, not all: it may be ours, renamed or
    # retagged. It counts toward the cost guard, blocks launches and is never
    # terminated.
    comptime Suspect = Claim(_v=1)
    # No mark of this scheduler's.
    comptime Foreign = Claim(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Ours")
        elif self._v == 1:
            writer.write("Suspect")
        else:
            writer.write("Foreign")


@fieldwise_init
struct RefusalCode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The plain constants a refusal is one of. Written as its variant
    name."""

    var _v: UInt8

    # The account's limit was reached.
    comptime Quota = RefusalCode(_v=0)
    # The provider has no capacity for that offer now. The caller falls
    # through to its next option or provider.
    comptime Capacity = RefusalCode(_v=1)
    # The request does not fit: an offer, zone or key the account does not
    # know, a label that cannot become a mark, or a payload the provider
    # cannot carry. A configuration error, not a state of the world.
    comptime Shape = RefusalCode(_v=2)
    # The request was not made: the key is refused, or a guard of the provider
    # stopped it.
    comptime Denied = RefusalCode(_v=3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Quota")
        elif self._v == 1:
            writer.write("Capacity")
        elif self._v == 2:
            writer.write("Shape")
        else:
            writer.write("Denied")


struct Reason(Copyable, Movable, Equatable, Writable):
    """Why a request was refused, for logs and operators. `text` is the text
    of `Label`, `Firewall`, `Boot`, `SshKey` and `Api`; `len`, `limit`,
    `count`, `held` and `max_machines` are the counts of their variants. A
    field a variant does not carry is empty or zero."""

    var _tag: UInt8
    var text: String
    var _first: Int
    var _second: Int

    def __init__(out self, tag: UInt8, var text: String, first: Int, second: Int):
        self._tag = tag
        self.text = text^
        self._first = first
        self._second = second

    @staticmethod
    def Disabled() -> Self:
        """The provider is not enabled."""
        return Self(0, String(""), 0, 0)

    @staticmethod
    def DryRun() -> Self:
        """The provider is in dry-run mode: the request was built and logged,
        not sent."""
        return Self(1, String(""), 0, 0)

    @staticmethod
    def NotAllowed() -> Self:
        """The offer is not one this provider lists: an unknown id, or no
        zone."""
        return Self(2, String(""), 0, 0)

    @staticmethod
    def Name() -> Self:
        """The host name does not carry the prefix of this scheduler, so the
        machine could not be recognised as ours after it launched."""
        return Self(3, String(""), 0, 0)

    @staticmethod
    def PayloadTooLarge(len: Int, limit: Int) -> Self:
        """The payload is larger than the provider carries: its size in bytes
        and the most the provider carries."""
        return Self(4, String(""), len, limit)

    @staticmethod
    def Label(var text: String) -> Self:
        """A label or the pool name cannot become a mark; the provider's words
        for why."""
        return Self(5, text^, 0, 0)

    @staticmethod
    def Firewall(var text: String) -> Self:
        """The machine cannot get the firewall every launch needs; the
        provider's words for why (no secret in them). Nothing was launched."""
        return Self(6, text^, 0, 0)

    @staticmethod
    def Boot(var text: String) -> Self:
        """The service could not render what the machine boots with; the
        service's words for why (no secret in them). Nothing was sent to the
        provider."""
        return Self(7, text^, 0, 0)

    @staticmethod
    def SshKey(var text: String) -> Self:
        """The machine cannot get an ssh key to be launched with; the
        provider's words for why (no secret in them). Nothing was launched."""
        return Self(8, text^, 0, 0)

    @staticmethod
    def HalfMarked(count: Int) -> Self:
        """Machines with some of this scheduler's marks, not all, exist:
        launching more could exceed the cap unseen. An operator clears them.
        `count` is how many there are."""
        return Self(9, String(""), count, 0)

    @staticmethod
    def AtMaxMachines(held: Int, max_machines: Int) -> Self:
        """The machines held, and launches not yet resolved, reach the cap:
        the count and the limit."""
        return Self(10, String(""), held, max_machines)

    @staticmethod
    def Api(var text: String) -> Self:
        """The provider's API refused with this code, in the provider's
        spelling."""
        return Self(11, text^, 0, 0)

    def len(self) -> Int:
        """The payload's size of `PayloadTooLarge`; zero for any other."""
        return self._first if self._tag == 4 else 0

    def limit(self) -> Int:
        """The provider's limit of `PayloadTooLarge`; zero for any other."""
        return self._second if self._tag == 4 else 0

    def count(self) -> Int:
        """The count of `HalfMarked`; zero for any other."""
        return self._first if self._tag == 9 else 0

    def held(self) -> Int:
        """The machines held of `AtMaxMachines`; zero for any other."""
        return self._first if self._tag == 10 else 0

    def max_machines(self) -> Int:
        """The limit of `AtMaxMachines`; zero for any other."""
        return self._second if self._tag == 10 else 0

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        var t = self._tag
        if t == 4 or t == 10:
            return self._first == other._first and self._second == other._second
        if t == 9:
            return self._first == other._first
        if t >= 5 and t != 9 and t != 10:
            return self.text == other.text
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason as Rust's `Debug` does."""
        var t = self._tag
        if t == 0:
            writer.write("Disabled")
        elif t == 1:
            writer.write("DryRun")
        elif t == 2:
            writer.write("NotAllowed")
        elif t == 3:
            writer.write("Name")
        elif t == 4:
            writer.write(
                "PayloadTooLarge { len: ",
                self._first,
                ", limit: ",
                self._second,
                " }",
            )
        elif t == 5:
            writer.write("Label(", debug_quoted(self.text), ")")
        elif t == 6:
            writer.write("Firewall(", debug_quoted(self.text), ")")
        elif t == 7:
            writer.write("Boot(", debug_quoted(self.text), ")")
        elif t == 8:
            writer.write("SshKey(", debug_quoted(self.text), ")")
        elif t == 9:
            writer.write("HalfMarked { count: ", self._first, " }")
        elif t == 10:
            writer.write(
                "AtMaxMachines { held: ",
                self._first,
                ", max_machines: ",
                self._second,
                " }",
            )
        else:
            writer.write("Api(", debug_quoted(self.text), ")")


@fieldwise_init
struct Refusal(Copyable, Movable, Equatable, Writable):
    """A refusal: the constant, and why."""

    # The constant.
    var code: RefusalCode
    # The reason.
    var reason: Reason

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal as Rust's `Debug` does."""
        writer.write("Refusal { code: ", self.code, ", reason: ", self.reason, " }")


struct Released(Copyable, Movable, Equatable, Writable):
    """The answer to a release. `status` is the status of `Terminating`
    (`HostStatus.Unknown("")` for any other answer) and `claim` the claim of
    `Refused` (`Claim.Ours` for any other answer)."""

    var _tag: UInt8
    var status: HostStatus
    var claim: Claim

    def __init__(out self, tag: UInt8, var status: HostStatus, claim: Claim):
        self._tag = tag
        self.status = status^
        self.claim = claim

    @staticmethod
    def Gone() -> Self:
        """The provider said, for a read by id, that the machine does not
        exist. This is the only evidence of "gone": a terminate answer, an
        empty list or a `terminated` status are not."""
        return Self(0, HostStatus.Unknown(String("")), Claim.Ours)

    @staticmethod
    def Terminating(var status: HostStatus) -> Self:
        """The machine is being terminated, or terminate was accepted; the
        status read."""
        return Self(1, status^, Claim.Ours)

    @staticmethod
    def Refused(claim: Claim) -> Self:
        """The machine is not entirely ours, or the reference is not this
        provider's at all (`Claim.Foreign`); nothing was sent."""
        return Self(2, HostStatus.Unknown(String("")), claim)

    @staticmethod
    def Unknown() -> Self:
        """No answer: nothing observed shows the machine gone or going.
        Callers must treat this as "retry", never as "gone"."""
        return Self(3, HostStatus.Unknown(String("")), Claim.Ours)

    def is_gone(self) -> Bool:
        """Whether this is `Gone`."""
        return self._tag == 0

    def is_terminating(self) -> Bool:
        """Whether this is `Terminating`."""
        return self._tag == 1

    def is_refused(self) -> Bool:
        """Whether this is `Refused`."""
        return self._tag == 2

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self._tag == 3

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 1:
            return self.status == other.status
        if self._tag == 2:
            return self.claim == other.claim
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the answer as Rust's `Debug` does."""
        if self._tag == 0:
            writer.write("Gone")
        elif self._tag == 1:
            writer.write("Terminating(", self.status, ")")
        elif self._tag == 2:
            writer.write("Refused(", self.claim, ")")
        else:
            writer.write("Unknown")


@fieldwise_init
struct Extra(Copyable, Movable, Equatable, Writable):
    """The release of a machine that was not the one wanted, with the
    outcome."""

    # The machine.
    var id: HostRef
    # What releasing it read back.
    var released: Released

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.released == other.released

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the extra as Rust's `Debug` does."""
        writer.write("Extra { id: ")
        _write_host_ref(self.id, writer)
        writer.write(", released: ", self.released, " }")


struct Acquired(Copyable, Movable, Equatable, Writable):
    """The answer to an acquire. `held` and `extras` are those of `Accepted`
    (None and empty for any other answer), `refusal` that of `Refused` (None
    for any other), `wait_ms` that of `Deferred` (zero for any other)."""

    var _tag: UInt8
    var held: Optional[Held]
    var extras: List[Extra]
    var refusal: Optional[Refusal]
    var wait_ms: UInt64

    def __init__(
        out self,
        tag: UInt8,
        var held: Optional[Held],
        var extras: List[Extra],
        var refusal: Optional[Refusal],
        wait_ms: UInt64,
    ):
        self._tag = tag
        self.held = held^
        self.extras = extras^
        self.refusal = refusal^
        self.wait_ms = wait_ms

    @staticmethod
    def Accepted(var held: Held, var extras: List[Extra]) -> Self:
        """A machine of this acquire exists: launched now, or found launched
        earlier. Launched, not ready: the machine's own agent says when it is.
        `extras` are further machines one launch answer named, which were
        released at once."""
        return Self(0, Optional[Held](held^), extras^, Optional[Refusal](), 0)

    @staticmethod
    def Refused(var refusal: Refusal) -> Self:
        """Nothing was launched, for a reason that is an answer."""
        return Self(
            1, Optional[Held](), List[Extra](), Optional[Refusal](refusal^), 0
        )

    @staticmethod
    def Unknown() -> Self:
        """No answer: the call timed out or failed in a way that may have
        launched a machine. Nothing is retried here; list before asking
        again."""
        return Self(2, Optional[Held](), List[Extra](), Optional[Refusal](), 0)

    @staticmethod
    def Deferred(wait_ms: UInt64) -> Self:
        """Nothing was asked of the provider: a launch left too recently, or
        an earlier launch of this acquire is unresolved. Try again after
        `wait_ms` milliseconds."""
        return Self(
            3, Optional[Held](), List[Extra](), Optional[Refusal](), wait_ms
        )

    def is_accepted(self) -> Bool:
        """Whether this is `Accepted`."""
        return self._tag == 0

    def is_refused(self) -> Bool:
        """Whether this is `Refused`."""
        return self._tag == 1

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self._tag == 2

    def is_deferred(self) -> Bool:
        """Whether this is `Deferred`."""
        return self._tag == 3

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            if self.held.value() != other.held.value():
                return False
            if len(self.extras) != len(other.extras):
                return False
            for i in range(len(self.extras)):
                if self.extras[i] != other.extras[i]:
                    return False
            return True
        if self._tag == 1:
            return self.refusal.value() == other.refusal.value()
        if self._tag == 3:
            return self.wait_ms == other.wait_ms
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the answer as Rust's `Debug` does."""
        if self._tag == 0:
            writer.write("Accepted { held: ", self.held.value(), ", extras: [")
            for i in range(len(self.extras)):
                if i > 0:
                    writer.write(", ")
                writer.write(self.extras[i])
            writer.write("] }")
        elif self._tag == 1:
            writer.write("Refused(", self.refusal.value(), ")")
        elif self._tag == 2:
            writer.write("Unknown")
        else:
            writer.write("Deferred { wait_ms: ", self.wait_ms, " }")


struct Observed(Copyable, Movable, Equatable, Writable):
    """What a read of one machine by id found. `status` is the status of
    `Present` (`HostStatus.Unknown("")` for any other answer)."""

    var _tag: UInt8
    var status: HostStatus

    def __init__(out self, tag: UInt8, var status: HostStatus):
        self._tag = tag
        self.status = status^

    @staticmethod
    def Present(var status: HostStatus) -> Self:
        """The provider holds the machine, in this status
        (`HostStatus.Terminated()` included: a terminated machine is still
        read)."""
        return Self(0, status^)

    @staticmethod
    def Absent() -> Self:
        """The provider said, for a read by id, that the machine does not
        exist. This is the only answer that frees what the machine was booked
        for."""
        return Self(1, HostStatus.Unknown(String("")))

    @staticmethod
    def Unknown() -> Self:
        """No answer: the read failed, was throttled or timed out, or the
        reference is not one the provider can read. Never read as absent."""
        return Self(2, HostStatus.Unknown(String("")))

    def is_present(self) -> Bool:
        """Whether this is `Present`."""
        return self._tag == 0

    def is_absent(self) -> Bool:
        """Whether this is `Absent`."""
        return self._tag == 1

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self._tag == 2

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag != 0 or self.status == other.status

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the answer as Rust's `Debug` does."""
        if self._tag == 0:
            writer.write("Present(", self.status, ")")
        elif self._tag == 1:
            writer.write("Absent")
        else:
            writer.write("Unknown")
