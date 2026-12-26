# =============================================================================
# callback.mojo: the completion callback of a job as the store keeps it
# (docs/design/job-retry-and-completion-callback.md, sections 5.2 and 5.5):
# what a job asks for (`JobCallback`, part of its spec), a due call one
# instance has claimed (`CallbackClaim`, what the store's `claim_callbacks`
# hands out and `answer_callback` takes back), and where a job's delivery
# stands (`CallbackStatus`, what `callback_status` reads).
#
# The port of the types and constants of crates/js-jobs/src/callback.rs. The
# delivery itself is the row `callback/<job id>`, `CallbackRecord`, in
# callback_record.mojo (it holds the codec's `Carried`, and this module is
# below the job's spec, which the codec imports). The row is the one place the
# signing key is held. It is written armed in the commit that records the job,
# made due in the commit that ends it, and erases its key when the delivery
# reaches a final state. The job row holds the key's SHA-256 alone
# (`CallbackKey.Digest`).
#
# Differences from the Rust code:
#   - `Duration` constants are `UInt64` nanoseconds with the suffix `_ns`.
#   - `CallbackKey` is a tag with both payloads beside it (the unused one is a
#     placeholder); `KeyDigest` holds its 32 bytes in a `List[UInt8]`, made by
#     `KeyDigest(_bytes=...)`.
#   - `pub(crate)` items (the constants, `same_as`, `digested`, `Held`, the
#     `held` field of a claim) are public, for the store and the codec.
#   - The `Debug` texts are `write_to`; a `JobId` is written as Rust's `Debug`
#     does, `JobId("job-1")`.
#   - `CallbackState` has the codes the callback row writes (`code`,
#     `from_code`).
# =============================================================================

from crypto import sha256
from js_state import StoreTime
from js_types import FailureClass, JobId, SigningKey

from ._eq import _opt_eq
from .ids import InstanceId

# How long the server keeps trying a job's callback when the job names no
# deadline: a day from the job's end, cut to its retention end.
comptime DEFAULT_CALLBACK_DEADLINE_NS: UInt64 = 86_400 * 1_000_000_000

# How long a claim of a due callback holds it: a claim not answered by then
# lapses, and the callback is handed out again.
comptime CALLBACK_CLAIM_LEASE_NS: UInt64 = 30 * 1_000_000_000

# The wait after a callback's first failed try. Each further failure doubles
# it, up to `LONGEST_CALLBACK_WAIT_NS`.
comptime FIRST_CALLBACK_WAIT_NS: UInt64 = 5 * 1_000_000_000

# The longest wait between two tries of a callback.
comptime LONGEST_CALLBACK_WAIT_NS: UInt64 = 600 * 1_000_000_000


def quoted(text: String) -> String:
    """`text` as Rust's `{:?}` writes a string: in double quotes, with `"`, `\\`,
    newline, return, tab and NUL escaped, and any other control byte as `\\u{..}`."""
    var out = String("\"")
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        var b = bytes[i]
        var piece = String("")
        if b == 0x22:
            piece = String("\\\"")
        elif b == 0x5C:
            piece = String("\\\\")
        elif b == 0x0A:
            piece = String("\\n")
        elif b == 0x0D:
            piece = String("\\r")
        elif b == 0x09:
            piece = String("\\t")
        elif b == 0x00:
            piece = String("\\0")
        elif b < 0x20 or b == 0x7F:
            var digits = String("0123456789abcdef")
            var d = digits.as_bytes()
            piece = String("\\u{")
            if (b >> 4) > 0:
                piece += chr(Int(d[Int(b >> 4)]))
            piece += chr(Int(d[Int(b & 0x0F)]))
            piece += "}"
        else:
            continue
        out += String(text[byte=start:i])
        out += piece
        start = i + 1
    out += String(text[byte=start:])
    out += "\""
    return out^


def job_id_debug(id: JobId) -> String:
    """A job id as Rust's `Debug` writes it: `JobId("job-1")`."""
    return "JobId(" + quoted(id.as_str()) + ")"


@fieldwise_init
struct KeyDigest(Copyable, Equatable, Movable, Writable):
    """The SHA-256 of a callback's signing key: 32 bytes."""

    # The 32 bytes.
    var _bytes: List[UInt8]

    @staticmethod
    def of(key: SigningKey) -> KeyDigest:
        """The SHA-256 of `key`'s bytes."""
        var input = key.as_bytes()
        var digest = sha256(Span(input))
        var out = List[UInt8]()
        for i in range(32):
            out.append(UInt8(digest[i]))
        return KeyDigest(_bytes=out^)

    def bytes(self) -> List[UInt8]:
        """The 32 bytes of the digest."""
        return self._bytes.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._bytes == other._bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `KeyDigest([n, n, ...])` as Rust's derived `Debug` does."""
        writer.write("KeyDigest([")
        for i in range(len(self._bytes)):
            if i > 0:
                writer.write(", ")
            writer.write(self._bytes[i])
        writer.write("])")


comptime _KEY: UInt8 = 0
comptime _DIGEST: UInt8 = 1


struct CallbackKey(Copyable, Equatable, Movable, Writable):
    """A callback's key in the form a job holds it: `Key(key)`, as submitted
    (what the store's `insert_queued` takes for a new job, and writes into the
    job's `callback/` row alone), or `Digest(digest)`, the SHA-256 of the key
    (what the job row holds, so every job a read returns). Two values are equal
    when they are the same form with the same payload, as Rust derives it, so a
    `Key` is never equal to the `Digest` of the same key. It writes `Key(..)`
    or `Digest(..)`, nothing of either."""

    var _tag: UInt8
    # `Key`: the key; a placeholder in `Digest`.
    var _key: SigningKey
    # `Digest`: the digest; a placeholder in `Key`.
    var _digest: KeyDigest

    def __init__(out self, *, _tag: UInt8, _key: SigningKey, _digest: KeyDigest):
        self._tag = _tag
        self._key = _key.copy()
        self._digest = _digest.copy()

    @staticmethod
    def Key(key: SigningKey) -> Self:
        """The key as submitted."""
        return Self(
            _tag=_KEY,
            _key=key,
            _digest=KeyDigest(_bytes=List[UInt8](length=32, fill=0)),
        )

    @staticmethod
    def Digest(digest: KeyDigest) -> Self:
        """The SHA-256 of the key."""
        return Self(
            _tag=_DIGEST,
            _key=SigningKey(_unchecked=List[UInt8]()),
            _digest=digest,
        )

    def is_key(self) -> Bool:
        """Whether this is `Key`."""
        return self._tag == _KEY

    def is_digest(self) -> Bool:
        """Whether this is `Digest`."""
        return self._tag == _DIGEST

    def signing_key(self) -> SigningKey:
        """The key of a `Key` (an empty placeholder in a `Digest`)."""
        return self._key.copy()

    def digest(self) -> KeyDigest:
        """The SHA-256 of the key, computed from the key or as stored."""
        if self._tag == _KEY:
            return KeyDigest.of(self._key)
        return self._digest.copy()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _KEY:
            return self._key == other._key
        return self._digest == other._digest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Key(..)` or `Digest(..)`."""
        if self._tag == _KEY:
            writer.write("Key(..)")
        else:
            writer.write("Digest(..)")


@fieldwise_init
struct JobCallback(Copyable, Equatable, Movable, Writable):
    """The completion callback a job asks for: where the server POSTs once the
    job reaches its final state, the key it signs each call with, and how long
    it keeps trying. It is part of the job's spec, so a resubmit with another
    URL, key or deadline is another job. It writes the deadline alone: neither
    the URL, whose path or query may carry the receiver's own reference, nor
    anything of the key."""

    # Where the call goes, as the submitter gave it.
    var url: String
    # The key, as submitted, or its digest, as stored.
    var key: CallbackKey
    # How long the server keeps trying, in seconds from the job's end; nothing:
    # a day (86 400 seconds). Either is cut to the job's retention end.
    var deadline_seconds: Optional[UInt32]

    def same_as(self, other: JobCallback) -> Bool:
        """Whether `self` and `other` ask for the same callback: the same URL
        and deadline, and keys with the same SHA-256, whichever form each side
        holds."""
        var same_url = self.url == other.url
        var same_deadline = _opt_eq(self.deadline_seconds, other.deadline_seconds)
        var same_key = self.key.digest() == other.key.digest()
        return same_url and same_deadline and same_key

    def digested(self) -> JobCallback:
        """This callback with its key replaced by the key's digest: what the job
        row holds."""
        return JobCallback(
            url=self.url,
            key=CallbackKey.Digest(self.key.digest()),
            deadline_seconds=self.deadline_seconds.copy(),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.url == other.url
            and self.key == other.key
            and _opt_eq(self.deadline_seconds, other.deadline_seconds)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `JobCallback { deadline_seconds: Some(60), .. }` (or `None`)."""
        writer.write("JobCallback { deadline_seconds: ")
        if self.deadline_seconds:
            writer.write("Some(", self.deadline_seconds.value(), ")")
        else:
            writer.write("None")
        writer.write(", .. }")


def deadline_of_ns(seconds: Optional[UInt32]) -> UInt64:
    """The deadline from a job's end, in nanoseconds, that `seconds` asks for:
    `DEFAULT_CALLBACK_DEADLINE_NS` when it asks for none."""
    if not seconds:
        return DEFAULT_CALLBACK_DEADLINE_NS
    return UInt64(seconds.value()) * 1_000_000_000


@fieldwise_init
struct Held(Copyable, Equatable, Movable, Writable):
    """Which claim of a callback's row is which: the instance that made it and
    the number of the try it made. Every claim counts a try, so no two claims
    of one row are the same."""

    # The instance that claimed the row.
    var by: InstanceId
    # The row's try count the claim wrote.
    var tries: UInt32

    def __eq__(self, other: Self) -> Bool:
        return self.by == other.by and self.tries == other.tries

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Held { by: InstanceId("a"), tries: 1 }`."""
        writer.write(
            "Held { by: InstanceId(", quoted(self.by.as_str()), "), tries: "
        )
        writer.write(self.tries, " }")


@fieldwise_init
struct CallbackClaim(Copyable, Equatable, Movable, Writable):
    """A due callback that one instance has claimed: what it sends, and the
    claim it answers. Only the store makes one, and only an answer of the claim
    that made it counts. It writes the job and the `webhook-id` alone: neither
    the key nor the URL, whose path or query may carry the receiver's own
    reference."""

    # The job the callback is for.
    var job: JobId
    # Where the call goes, as the submitter gave it.
    var url: String
    # The key the call is signed with.
    var key: SigningKey
    # The call's `webhook-id`: minted at submit, the same on every try, and
    # holding nothing of the job.
    var webhook_id: String
    # The instance that holds the claim, and the try it is: the callback's row
    # holds the claim while it records both. For the store.
    var held: Held

    def __eq__(self, other: Self) -> Bool:
        return (
            self.job == other.job
            and self.url == other.url
            and self.key == other.key
            and self.webhook_id == other.webhook_id
            and self.held == other.held
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `CallbackClaim { job: JobId("j"), webhook_id: "w", .. }`."""
        writer.write(
            "CallbackClaim { job: ",
            job_id_debug(self.job),
            ", webhook_id: ",
            quoted(self.webhook_id),
            ", .. }",
        )


struct CallbackState(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Where the delivery of a job's callback stands, as the job API's
    `CallbackState` tells it. Writes the variant name. The code is the byte the
    callback row writes."""

    var _v: UInt8

    # The job has not ended, so nothing is due.
    comptime Armed = CallbackState(_v=0)
    # The job ended and no try has been answered 2xx or 410 yet.
    comptime Pending = CallbackState(_v=1)
    # The receiver answered 2xx.
    comptime Delivered = CallbackState(_v=2)
    # The delivery deadline passed first.
    comptime Expired = CallbackState(_v=3)
    # The receiver answered 410.
    comptime Abandoned = CallbackState(_v=4)

    def __init__(out self, *, _v: UInt8):
        """The state whose code is `_v` (not checked: use `from_code` for a
        byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The byte the callback row writes."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The state whose code is `code`, nothing when no state has it."""
        if code <= 4:
            return Optional[Self](Self(_v=code))
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def name(self) -> String:
        """The variant name: Rust's `Debug` text."""
        if self._v == 0:
            return String("Armed")
        if self._v == 1:
            return String("Pending")
        if self._v == 2:
            return String("Delivered")
        if self._v == 3:
            return String("Expired")
        return String("Abandoned")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        writer.write(self.name())


@fieldwise_init
struct CallbackStatus(Copyable, Equatable, Movable, Writable):
    """Where the delivery of a job's callback stands, as `GetJob` shows it."""

    # Where it stands.
    var state: CallbackState
    # How many calls were tried.
    var tries: UInt32
    # When the last call was tried, on the store's clock.
    var last_try_at: Optional[StoreTime]
    # The class of the last failed try, if a try failed.
    var last_failure: Optional[FailureClass]
    # When the receiver answered 2xx, on the store's clock.
    var delivered_at: Optional[StoreTime]
    # Until when the server keeps trying, on the store's clock; nothing while
    # the job has not ended.
    var deadline_at: Optional[StoreTime]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.state == other.state
            and self.tries == other.tries
            and _opt_eq(self.last_try_at, other.last_try_at)
            and _opt_eq(self.last_failure, other.last_failure)
            and _opt_eq(self.delivered_at, other.delivered_at)
            and _opt_eq(self.deadline_at, other.deadline_at)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the state and the tries (Rust's derived `Debug` shape)."""
        writer.write(
            "CallbackStatus { state: ", self.state, ", tries: ", self.tries, " }"
        )
