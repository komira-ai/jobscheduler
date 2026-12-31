# =============================================================================
# mode.mojo: the contract of a network mode, what a launch tells it, what it
# adds to the launch, and the errors it answers with.
#
# The port of crates/js-lease-server/src/network/mod.rs. What differs from the
# Rust crate:
#   - `ApiFailure` and `NetworkError` are structs with static constructors named
#     as the Rust variants, `String(error)` is the Rust `to_string()`, and the
#     wrapped failure of an error comes out through `failure()`. Mojo has one
#     text form, so Rust's `Debug` and `Display` are the same text here.
#   - Time is `UInt64` nanoseconds: `LaunchCtx.valid_for_ns`, and the `asked_ns`
#     of `KeyLifetime`, which prints as Rust's `Debug` of a `Duration`
#     (`debug_duration`).
#   - The Rust trait is `Send + Sync`; here the methods take `self` and a mode
#     that keeps state (the token of Tailscale) keeps it behind a lock.
# =============================================================================

from js_elastic import BootStep, HostName, Secret, SlotName


struct LaunchCtx(Copyable, Movable):
    """What a mode is told about the launch it contributes to."""

    var pool: String
    """The pool the machine is for."""
    var host: HostName
    """The machine's name."""
    var valid_for_ns: UInt64
    """How long a secret minted for this launch stays valid, in nanoseconds."""

    def __init__(out self, pool: String, var host: HostName, valid_for_ns: UInt64):
        """A launch of `host` for `pool` whose secrets live `valid_for_ns`."""
        self.pool = pool.copy()
        self.host = host^
        self.valid_for_ns = valid_for_ns


struct SlotSecret(Movable):
    """A secret and the slot of the plan it fills."""

    var slot: SlotName
    """The slot the steps name."""
    var secret: Secret
    """The secret itself, which never prints."""

    def __init__(out self, var slot: SlotName, var secret: Secret):
        """The `secret` for `slot`."""
        self.slot = slot^
        self.secret = secret^


struct Contribution(Movable, Writable):
    """What a mode adds to one launch's plan. Its text form shows the secrets
    as `***`."""

    var steps: List[BootStep]
    """Boot steps, in order. They name secrets by slot, never hold them."""
    var secrets: List[SlotSecret]
    """The secrets those steps name, by slot."""

    def __init__(out self, var steps: List[BootStep], var secrets: List[SlotSecret]):
        """A contribution of `steps` and the `secrets` they name."""
        self.steps = steps^
        self.secrets = secrets^

    @staticmethod
    def empty() -> Self:
        """A contribution of nothing."""
        return Self(List[BootStep](), List[SlotSecret]())

    def write_to(self, mut writer: Some[Writer]):
        """Writes the steps and the slots of the secrets, each secret as `***`."""
        writer.write("Contribution { steps: [")
        for i in range(len(self.steps)):
            if i > 0:
                writer.write(", ")
            writer.write(self.steps[i])
        writer.write("], secrets: [")
        for i in range(len(self.secrets)):
            if i > 0:
                writer.write(", ")
            writer.write("(", self.secrets[i].slot, ", ", self.secrets[i].secret, ")")
        writer.write("] }")


comptime _TRANSPORT = 0
comptime _REJECTED = 1
comptime _UNAVAILABLE = 2
comptime _UNEXPECTED = 3
comptime _MALFORMED = 4


struct ApiFailure(Copyable, Equatable, Movable, Writable):
    """How a call to a remote API failed. No kind holds the body of an answer,
    which can echo a secret."""

    var _kind: Int
    var _text: String
    var _status: Int

    def __init__(out self, kind: Int, text: String, status: Int):
        """A failure of the private `kind`; the static constructors are the way
        to make one."""
        self._kind = kind
        self._text = text.copy()
        self._status = status

    @staticmethod
    def Transport(text: String) -> Self:
        """The request did not complete: it could not be made, timed out, or
        the answer was longer than the limit. `text` says why."""
        return Self(_TRANSPORT, text, 0)

    @staticmethod
    def Rejected(status: Int) -> Self:
        """The server refused the request (status 400 to 499)."""
        return Self(_REJECTED, String(""), status)

    @staticmethod
    def Unavailable(status: Int) -> Self:
        """The server failed (status 500 to 599)."""
        return Self(_UNAVAILABLE, String(""), status)

    @staticmethod
    def Unexpected(status: Int) -> Self:
        """The server answered a status that is neither a success nor an error
        class."""
        return Self(_UNEXPECTED, String(""), status)

    @staticmethod
    def Malformed() -> Self:
        """The answer was a success but did not say what it must."""
        return Self(_MALFORMED, String(""), 0)

    def transient(self) -> Bool:
        """Whether the same call may succeed if made again: a transport
        failure and a server error."""
        return self._kind == _TRANSPORT or self._kind == _UNAVAILABLE

    def is_transport(self) -> Bool:
        """Whether this is a transport failure."""
        return self._kind == _TRANSPORT

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same kind with the same text and status."""
        return self._kind == other._kind and self._text == other._text and self._status == other._status

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the words of the failure."""
        if self._kind == _TRANSPORT:
            writer.write("the request failed: ", self._text)
        elif self._kind == _REJECTED:
            writer.write("refused with status ", self._status)
        elif self._kind == _UNAVAILABLE:
            writer.write("server error, status ", self._status)
        elif self._kind == _UNEXPECTED:
            writer.write("unexpected status ", self._status)
        else:
            writer.write("the answer is malformed")


comptime _MISCONFIGURED = 0
comptime _CLIENT_FILE = 1
comptime _CREDENTIALS = 2
comptime _KEY_MINT = 3
comptime _DEVICE_DELETE = 4
comptime _KEY_LIFETIME = 5


struct NetworkError(Copyable, Equatable, Movable, Writable):
    """Why a network mode could not do what the service asked. The words are
    fit for a status page: none holds a secret."""

    var _kind: Int
    var _text: String
    var _failure: ApiFailure
    var _asked_ns: UInt64
    var _max_secs: UInt64

    def __init__(out self, kind: Int, text: String, failure: ApiFailure, asked_ns: UInt64, max_secs: UInt64):
        """An error of the private `kind`; the static constructors are the way
        to make one."""
        self._kind = kind
        self._text = text.copy()
        self._failure = failure.copy()
        self._asked_ns = asked_ns
        self._max_secs = max_secs

    @staticmethod
    def Misconfigured(text: String) -> Self:
        """The mode's settings are unusable; `text` says how."""
        return Self(_MISCONFIGURED, text, ApiFailure.Malformed(), 0, 0)

    @staticmethod
    def ClientFile(text: String) -> Self:
        """The OAuth client file is unusable; `text` says how."""
        return Self(_CLIENT_FILE, text, ApiFailure.Malformed(), 0, 0)

    @staticmethod
    def Credentials(var failure: ApiFailure) -> Self:
        """The OAuth client could not be exchanged for an access token."""
        return Self(_CREDENTIALS, String(""), failure^, 0, 0)

    @staticmethod
    def KeyMint(var failure: ApiFailure) -> Self:
        """An auth key could not be minted."""
        return Self(_KEY_MINT, String(""), failure^, 0, 0)

    @staticmethod
    def DeviceDelete(var failure: ApiFailure) -> Self:
        """A device could not be deleted."""
        return Self(_DEVICE_DELETE, String(""), failure^, 0, 0)

    @staticmethod
    def KeyLifetime(asked_ns: UInt64, max_secs: UInt64) -> Self:
        """The key lifetime asked for (`asked_ns`) is zero or over the limit
        (`max_secs`, in seconds)."""
        return Self(_KEY_LIFETIME, String(""), ApiFailure.Malformed(), asked_ns, max_secs)

    def _wraps_failure(self) -> Bool:
        return self._kind == _CREDENTIALS or self._kind == _KEY_MINT or self._kind == _DEVICE_DELETE

    def failure(self) -> Optional[ApiFailure]:
        """The failure a `Credentials`, `KeyMint` or `DeviceDelete` wraps; none
        for the other kinds."""
        if self._wraps_failure():
            return Optional[ApiFailure](self._failure.copy())
        return Optional[ApiFailure]()

    def transient(self) -> Bool:
        """Whether making the same call again may succeed: only a wrapped
        failure that is transient."""
        return self._wraps_failure() and self._failure.transient()

    def is_misconfigured(self) -> Bool:
        """Whether this is `Misconfigured`."""
        return self._kind == _MISCONFIGURED

    def is_client_file(self) -> Bool:
        """Whether this is `ClientFile`."""
        return self._kind == _CLIENT_FILE

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same kind with the same parts."""
        return (
            self._kind == other._kind
            and self._text == other._text
            and self._failure == other._failure
            and self._asked_ns == other._asked_ns
            and self._max_secs == other._max_secs
        )

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the words of the error, which name the step and the status."""
        if self._kind == _MISCONFIGURED:
            writer.write("network: ", self._text)
        elif self._kind == _CLIENT_FILE:
            writer.write("network: oauth client file: ", self._text)
        elif self._kind == _CREDENTIALS:
            writer.write("network: credentials failed: ", self._failure)
        elif self._kind == _KEY_MINT:
            writer.write("network: key mint failed: ", self._failure)
        elif self._kind == _DEVICE_DELETE:
            writer.write("network: device delete failed: ", self._failure)
        else:
            writer.write(
                "network: a key may be valid for 1 to ",
                self._max_secs,
                " seconds, not ",
                debug_duration(self._asked_ns),
            )


def _fraction(whole: UInt64, part: UInt64, width: Int, unit: String) -> String:
    """`whole`, a `.` and the `width` digits of `part` without their trailing
    zeros (no `.` when none is left), then `unit`."""
    var digits = String(part)
    var padded = String("0") * (width - digits.byte_length()) + digits
    var end = padded.byte_length()
    while end > 0 and padded.as_bytes()[end - 1] == UInt8(ord("0")):
        end -= 1
    if end == 0:
        return String(whole) + unit
    return String(whole) + "." + String(padded[byte=0:end]) + unit


def debug_duration(ns: UInt64) -> String:
    """`ns` nanoseconds as Rust's `Debug` of a `Duration` prints them: in the
    largest unit among `s`, `ms`, `µs` and `ns` that they fill, the whole part,
    and the fraction of that unit without trailing zeros."""
    if ns >= 1_000_000_000:
        return _fraction(ns // 1_000_000_000, ns % 1_000_000_000, 9, "s")
    if ns >= 1_000_000:
        return _fraction(ns // 1_000_000, ns % 1_000_000, 6, "ms")
    if ns >= 1_000:
        return _fraction(ns // 1_000, ns % 1_000, 3, "µs")
    return String(ns) + "ns"


trait NetworkMode:
    """How machines launched for a pool reach the service. A provider neither
    implements nor sees it: it receives the opaque boot payload the renderer
    makes from a plan."""

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        """The contribution to the plan of one launch, with its secret minted
        now. Never called in plan mode, where a dry run creates nothing.

        Raises `NetworkError` when the secret cannot be had; the launch is then
        not made."""
        ...

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        """The same steps as `prepare` with their secret slots empty, for plan
        mode and the status page. Creates nothing."""
        ...

    def check(self) raises NetworkError:
        """Whether the mode can issue what a launch needs. Creates nothing.

        Raises `NetworkError` naming what is wrong."""
        ...

    def forget(self, host: HostName) raises NetworkError:
        """Cleans up after `host` is released. Best effort with a bounded
        number of tries.

        Raises `NetworkError` when the cleanup did not happen; the release goes
        on without it."""
        ...
