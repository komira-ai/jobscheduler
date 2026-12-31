# =============================================================================
# wake.mojo: `Wake`, what a commit of the job store tells the other servers of
# its store to look at again (`docs/design/multi-instance.md`, section 0 and
# G16), sent as notices of the store (`Store.notify`) once the commit is made.
#
# The port of crates/js-jobs/src/wake.rs.
#
# - The queue (`QUEUE_CHANNEL`, no payload): a commit that queues a job (a
#   submit, a requeue, a retry: it puts an `idx/job/queued/` entry), one that
#   frees an allocation (it deletes an `idx/alloc/host/` entry, as the free of
#   a listing does) and a cancel. It wakes the placement of every server.
# - A host (`HOST_CHANNEL`, the host's id): a commit that writes a dispatch
#   message for the host (it puts a new `dispatch/<host>/` row: a start or a
#   stop). It wakes the held dispatch poll and held heartbeat of the host on
#   whichever server holds them.
#
# The rows decide, and a wake only ends a wait early: what a server finds when
# it looks is what it acts on, so a wake that comes twice, or for nothing new,
# costs one look.
#
# Differences from the Rust code:
# - `Wake` is a tagged struct (`Wake.queue()`, `Wake.host(id)`), ordered with
#   the queue before every host and hosts by id, as Rust's derived order is.
# - `CHANNELS` is a function `channels()` returning the two names in order.
# - `wakes_of` answers an `OrderedSet[Wake]` (Rust's `BTreeSet<Wake>`); the
#   per-operation rule is the private `_wake_of`.
# =============================================================================

from js_state import Notice, Op, Txn
from js_types import HostId

from ._ordered import OrderedSet
from .keys import DISPATCH, ON_HOST, QUEUED

# The channel of the queue's notices.
comptime QUEUE_CHANNEL: StaticString = "js_jobs_queue"

# The channel of a host's notices; the payload is the host's id.
comptime HOST_CHANNEL: StaticString = "js_jobs_host"


def channels() -> List[String]:
    """Every channel the job store sends notices on: what a server listens on.
    The queue's, then the host's."""
    return [String(QUEUE_CHANNEL), String(HOST_CHANNEL)]


struct Wake(Comparable, Copyable, Equatable, Movable, Writable):
    """What a notice of the job store asks a server to look at again."""

    # The queue: a job may be placeable now.
    comptime QUEUE: UInt8 = 0
    # The dispatch queue of a host.
    comptime HOST: UInt8 = 1

    var _tag: UInt8
    var _host: HostId

    def __init__(out self, tag: UInt8, var host: HostId):
        """A wake of kind `tag`; `host` is read only for `HOST`."""
        self._tag = tag
        self._host = host^

    @staticmethod
    def queue() -> Self:
        """The wake of the queue."""
        return Self(Self.QUEUE, HostId(_checked=""))

    @staticmethod
    def host(var id: HostId) -> Self:
        """The wake of the dispatch queue of the host `id`."""
        return Self(Self.HOST, id^)

    def is_queue(self) -> Bool:
        """Whether this is the wake of the queue."""
        return self._tag == Self.QUEUE

    def is_host(self) -> Bool:
        """Whether this is the wake of a host's dispatch queue."""
        return self._tag == Self.HOST

    def host_id(self) -> Optional[HostId]:
        """The host a `HOST` wake names; nothing for the queue."""
        if self._tag == Self.HOST:
            return Optional[HostId](self._host.copy())
        return Optional[HostId]()

    @staticmethod
    def of(notice: Notice) -> Optional[Wake]:
        """The wake `notice` asks for; nothing for a notice of another
        channel, or of a host channel whose payload is not a host id."""
        if notice.channel == QUEUE_CHANNEL:
            return Optional[Wake](Wake.queue())
        if notice.channel == HOST_CHANNEL:
            try:
                return Optional[Wake](Wake.host(HostId.new(notice.payload)))
            except:
                return Optional[Wake]()
        return Optional[Wake]()

    def notice(self) -> Notice:
        """The notice that asks for this wake."""
        if self._tag == Self.QUEUE:
            return Notice(channel=String(QUEUE_CHANNEL), payload=String())
        return Notice(
            channel=String(HOST_CHANNEL), payload=self._host.as_str()
        )

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag == Self.QUEUE or self._host == other._host

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return self._tag < other._tag
        return self._tag == Self.HOST and self._host < other._host

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Queue` or `Host(<id>)`."""
        if self._tag == Self.QUEUE:
            writer.write("Queue")
        else:
            writer.write("Host(", self._host, ")")


def wakes_of(txn: Txn) -> OrderedSet[Wake]:
    """The wakes a commit of `txn` asks for, each once, in order. For the job
    store's own commits (public for the store and its tests)."""
    var wakes = OrderedSet[Wake]()
    for i in range(len(txn.ops)):
        var wake = _wake_of(txn.ops[i])
        if wake:
            _ = wakes.insert(wake.value().copy())
    return wakes^


def _wake_of(op: Op) -> Optional[Wake]:
    """The wake the operation `op` asks for, if any."""
    if op.kind == Op.PUT and op.key.startswith(QUEUED):
        return Optional[Wake](Wake.queue())
    if op.kind == Op.DELETE and op.key.startswith(ON_HOST):
        return Optional[Wake](Wake.queue())
    if op.kind == Op.PUT and op.cond.is_absent():
        if not op.key.startswith(DISPATCH):
            return Optional[Wake]()
        var rest = String(op.key[byte = DISPATCH.byte_length() :])
        var slash = rest.find("/").or_else(-1)
        if slash < 0:
            return Optional[Wake]()
        try:
            return Optional[Wake](Wake.host(HostId.new(String(rest[byte=0:slash]))))
        except:
            return Optional[Wake]()
    return Optional[Wake]()
