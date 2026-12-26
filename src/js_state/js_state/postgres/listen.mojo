# =============================================================================
# listen.mojo: notices between the processes of one database (docs/design/
# multi-instance.md, section 0, G16): `Store.notify` sends a write's notices
# with `pg_notify` after the write's commit (`store_read.SendCall`), and a
# `Listener` hears them on a connection of its own.
#
# The port of crates/js-state/src/postgres/listen.rs (`Heard`, `Listener`).
#
# A notice is best effort, and the rows decide: a process that waits for a
# write still polls for it, and a notice only ends that wait early. So a notice
# that cannot be sent is dropped, and nothing waits for one. Postgres delivers
# a notice to every connection that listens on its channel when it is sent, in
# the order sent, and to none that listens later: a listener whose connection
# was gone may have missed notices, so it says so when its connection is made
# again (`Heard.is_listening`), and its caller wakes every waiter once.
#
# The listening connection is made as the store's own are (the configuration's
# TLS mode and application name), without the server limits a session of the
# store sets: it holds no transaction and runs one statement, its `LISTEN`. It
# is not one of the pool's connections, so it takes no slot of the store's.
#
# Differences from the Rust code:
# - The connection and its waiting are komira's `PgListener`: a wait is a poll
#   of the socket for at most the wait (in whole milliseconds, a wait under one
#   millisecond rounded up), after which the `LISTEN` is run again to find a
#   connection that closed while it waited. A notice that arrives with the
#   reply of a `LISTEN` is kept for the next call.
# - komira's client has no network limits (connect timeout, keepalives,
#   `TCP_USER_TIMEOUT`): a peer that vanishes without closing is found by the
#   next `LISTEN`.
# - `Listener` owns the runtime komira's client needs, as `Conn` does.
# - A listener of no channel, or of an empty channel name, is refused when it
#   is made, as komira's `PgListener` refuses it (Rust makes `LISTEN` of the
#   empty name and lets the server say).
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db_postgres.wire.connection import PgConnection
from db_postgres.wire.pg_listen import (
    PG_HEARD_LISTENING,
    PG_HEARD_LOST,
    PG_HEARD_NOTICE,
    PgHeard,
    PgListener,
)

from ..types import Notice, StoreError
from .config import PostgresConfig
from .fail import Fail

comptime _Rt = BlockingRuntime[NoopSink]

# The kinds of a `Heard`.
comptime _LISTENING: UInt8 = 0
comptime _NOTICE: UInt8 = 1
comptime _QUIET: UInt8 = 2
comptime _LOST: UInt8 = 3


struct Heard(Copyable, Movable):
    """What `Listener.next` heard: the connection made (`listening`), a notice
    of a channel listened on, nothing within the wait (`quiet`), or the
    connection lost."""

    var _kind: UInt8
    var _notice: Optional[Notice]
    var _error: Optional[StoreError]

    def __init__(
        out self,
        kind: UInt8,
        var notice: Optional[Notice],
        var error: Optional[StoreError],
    ):
        self._kind = kind
        self._notice = notice^
        self._error = error^

    @staticmethod
    def made() -> Heard:
        """The connection was made, the first time or again, and listens on
        every channel: a notice sent while it was not made was missed, so
        whoever waits on one is to look again."""
        return Heard(_LISTENING, Optional[Notice](), Optional[StoreError]())

    @staticmethod
    def got(var notice: Notice) -> Heard:
        """A notice of a channel listened on."""
        return Heard(
            _NOTICE, Optional[Notice](notice^), Optional[StoreError]()
        )

    @staticmethod
    def nothing() -> Heard:
        """The wait passed and nothing came."""
        return Heard(_QUIET, Optional[Notice](), Optional[StoreError]())

    @staticmethod
    def gone(var error: StoreError) -> Heard:
        """The connection could not be made, or was lost while it waited: the
        next call makes it again. The error says what the client met."""
        return Heard(_LOST, Optional[Notice](), Optional[StoreError](error^))

    def is_listening(self) -> Bool:
        """Whether the connection was just made."""
        return self._kind == _LISTENING

    def is_notice(self) -> Bool:
        """Whether a notice was heard."""
        return self._kind == _NOTICE

    def is_quiet(self) -> Bool:
        """Whether nothing came within the wait."""
        return self._kind == _QUIET

    def is_lost(self) -> Bool:
        """Whether the connection could not be made or was lost."""
        return self._kind == _LOST

    def notice(self) -> Notice:
        """The notice heard; an empty notice unless `is_notice`."""
        if self._notice:
            return self._notice.value().copy()
        return Notice(String(), String())

    def lost(self) -> StoreError:
        """Why the connection was lost; `StoreError.failed("")` unless
        `is_lost`."""
        if self._error:
            return self._error.value().copy()
        return StoreError.failed(String())


struct Listener(Movable):
    """A connection of its own that listens on a fixed set of channels: each
    call of `next` answers the next thing it hears. Calls block; a caller on an
    async runtime keeps the listener on a thread of its own."""

    var _rt: _Rt
    var _inner: PgListener

    def __init__(
        out self, var config: PostgresConfig, channels: List[String]
    ) raises StoreError:
        """A listener on `channels` of the database `config` names. Nothing is
        connected until the first `next`."""
        try:
            self._rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
            self._inner = PgListener(config.pg_config(), channels)
        except e:
            raise StoreError.failed(String(e))  # cov: unreachable BlockingRuntime.new and PgListener's constructor do not fail on this host

    def next(mut self, wait_ns: UInt64) -> Heard:
        """The next thing heard, waiting at most `wait_ns` for a notice. With
        no connection, it is made and listens (`Heard.is_listening`, waiting for
        nothing), or could not be (`Heard.is_lost`). With one, the next notice of
        a channel listened on, a notice already received first; nothing
        within the wait, after the connection answered its `LISTEN` again (so
        a connection that closed while it waited, which a wait alone does not
        tell apart from a quiet one, is found); or the connection was lost,
        and the next call makes it again."""
        if not self._inner.connected():
            return self._connect()
        var wait_ms = Int(wait_ns // 1_000_000)
        if wait_ms == 0 and wait_ns > 0:
            wait_ms = 1
        ref reactor = self._rt.reactor()
        var heard = self._inner.next[_Rt](reactor, wait_ms)
        return _heard_of(heard)

    def _connect(mut self) -> Heard:
        """Makes the connection and listens on it."""
        ref reactor = self._rt.reactor()
        try:
            var conn = PgConnection.connect[_Rt](
                reactor, self._inner.config()
            )
            var heard = self._inner.listen_on[_Rt](reactor, conn^)
            return _heard_of(heard)
        except e:
            return Heard.gone(Fail.pg(String(e), False).into_store())


def _heard_of(heard: PgHeard) -> Heard:
    """What komira's listener heard, as the store tells it."""
    if heard.kind == PG_HEARD_NOTICE and heard.notice:
        ref notice = heard.notice.value()
        return Heard.got(Notice(notice.channel.copy(), notice.payload.copy()))
    if heard.kind == PG_HEARD_LISTENING:
        return Heard.made()
    if heard.kind == PG_HEARD_LOST:
        return Heard.gone(Fail.pg(heard.error, True).into_store())
    return Heard.nothing()
