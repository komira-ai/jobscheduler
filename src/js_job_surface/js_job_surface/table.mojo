# =============================================================================
# table.mojo: the types of the two tables js-job-surface writes for Mojo,
# `calls()` (calls.mojo) and `commands()` (commands.mojo).
#
# The Mojo form of the job surface of the Rust crate js-job-surface
# (crates/js-job-surface): `Call` is a call of `jobscheduler.v1.JobService` as
# the Rust `JobClient` makes it, `Command` and `Flag` are an entry of js-cli's
# `SURFACE` (crates/js-cli/src/jobs/mod.rs), `Kind` what a flag takes and
# `Idempotency` the call's `idempotency_level`. The values are the Rust
# generator's; nothing here derives them.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================


struct Idempotency:
    """The `idempotency_level` option of a call, as the codes the tables
    hold."""

    # Not stated.
    comptime UNKNOWN: Int = 0
    # The call changes nothing.
    comptime NO_SIDE_EFFECTS: Int = 1
    # Repeating the call is the same as making it once.
    comptime IDEMPOTENT: Int = 2


@fieldwise_init
struct Call(Copyable, Movable):
    """One call of the job service: what the client sends it by."""

    # The call's name, such as `SubmitJob`.
    var rpc: String
    # The gRPC path, `/<package>.<service>/<rpc>`.
    var path: String
    # The full name of the request message, without the leading dot.
    var request: String
    # The full name of the response message.
    var response: String
    # The server streams its answers.
    var streaming: Bool
    # One of the `Idempotency` codes.
    var idempotency: Int
    # The request field the call is idempotent on (its path of field names),
    # which a client fills with a fresh id when the caller left it empty; none
    # for every other call.
    var retry_key: Optional[List[String]]


@fieldwise_init
struct Choice(Copyable, Movable):
    """One value of an enum flag: the short name a user types and the value's
    own name."""

    # The value's name without the enum's prefix, in kebab case, such as
    # `allow-list`.
    var short: String
    # The value's own name, such as `NETWORK_LEVEL_ALLOW_LIST`.
    var name: String


@fieldwise_init
struct Kind(Copyable, Movable):
    """What a flag takes: a scalar, a whole number of seconds written as a
    duration, one value of an enum, `KEY=VALUE` of a map, or a file holding
    the field's value in proto3 JSON. Made by its static methods."""

    # `true` or `false`.
    comptime BOOL: Int = 1
    # The integers and floats, by their Rust types.
    comptime I32: Int = 2
    comptime I64: Int = 3
    comptime U32: Int = 4
    comptime U64: Int = 5
    comptime F32: Int = 6
    comptime F64: Int = 7
    # Text (`string`; `bytes` too, which a flag never takes).
    comptime TEXT: Int = 8
    # A duration, for an integer field named `*_seconds` or `*_secs`.
    comptime SECONDS: Int = 9
    # One value of an enum, by its short name.
    comptime ENUM: Int = 10
    # `KEY=VALUE` of a map.
    comptime PAIR: Int = 11
    # A path to a file holding the field's value in proto3 JSON.
    comptime FILE: Int = 12

    # One of the codes above.
    var code: Int
    # The values of an enum (`ENUM`, or a `PAIR` whose value is `ENUM`); empty
    # for every other kind.
    var choices: List[Choice]
    # The code of a map's key, a scalar's; set for a `PAIR` only.
    var key: Optional[Int]
    # The code of a map's value (a scalar, `SECONDS` or `ENUM`); set for a
    # `PAIR` only.
    var value: Optional[Int]

    @staticmethod
    def scalar(code: Int) -> Self:
        """A scalar: `code` is one of `BOOL` to `TEXT`."""
        return Self(code, List[Choice](), Optional[Int](), Optional[Int]())

    @staticmethod
    def seconds() -> Self:
        """A whole number of seconds, written as a duration."""
        return Self(Self.SECONDS, List[Choice](), Optional[Int](), Optional[Int]())

    @staticmethod
    def enumeration(var choices: List[Choice]) -> Self:
        """One value of an enum, one of `choices`."""
        return Self(Self.ENUM, choices^, Optional[Int](), Optional[Int]())

    @staticmethod
    def pair(key: Int, value: Int, var choices: List[Choice]) -> Self:
        """`KEY=VALUE` of a map from the scalar `key` to `value`, whose values
        are `choices` when it is `ENUM`."""
        return Self(Self.PAIR, choices^, Optional[Int](key), Optional[Int](value))

    @staticmethod
    def file() -> Self:
        """A file holding the field's value in proto3 JSON."""
        return Self(Self.FILE, List[Choice](), Optional[Int](), Optional[Int]())


@fieldwise_init
struct Flag(Copyable, Movable):
    """One flag of a command: one leaf of the call's request."""

    # The flag's name without its dashes, such as `spec.needs.cpu-millis`.
    var name: String
    # The path of field names from the request to the leaf.
    var field: List[String]
    # What the flag takes.
    var kind: Kind
    # The flag may be given more than once (a repeated field or a map).
    var repeated: Bool
    # The flag must be given: the request's subject.
    var required: Bool
    # The dotted path of the `oneof` the field is a member of, if it is one:
    # of one `oneof`, one flag at most may be given.
    var oneof: Optional[String]
    # The field's comment as one paragraph.
    var doc: String


@fieldwise_init
struct Command(Copyable, Movable):
    """One command of `js`: one call of the job service."""

    # The words after `js`, such as `job`, `submit`.
    var path: List[String]
    # The call.
    var rpc: String
    # The call's comment as one paragraph.
    var doc: String
    # One of the `Idempotency` codes.
    var idempotency: Int
    # The full name of the request message.
    var request: String
    # The full name of the response message.
    var response: String
    # The server streams its answers.
    var streaming: Bool
    # The request field of the call's retry key, which the command fills with
    # a fresh id when its flag is not given; none for every other call.
    var retry_key: Optional[List[String]]
    # The flags, in the order of the request's fields.
    var flags: List[Flag]
