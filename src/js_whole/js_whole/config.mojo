# =============================================================================
# config.mojo: the pool settings of the whole-node class, with the defaults of
# the design's table.
#
# The port of `js_whole::config` (crates/js-whole/src/config.rs). Plain data:
# nothing here reads a clock or a file. A value is checked against its pool
# elsewhere; `zero_key` only names the first setting that is zero where zero is
# meaningless.
#
# Differences from the Rust code: a Rust `usize` is a `UInt64` (the hosts this
# runs on are 64-bit). A Mojo struct cannot hold a field and a method of one
# name, so the method `drain_deadline_ms(max_wall_ms)` is
# `WholeNodeConfig.deadline_for_wall(max_wall_ms)`; the field keeps its name.
# `zero_key` returns an `Optional[String]` for the Rust `Option<&'static str>`.
# =============================================================================

# How long a host stays excluded for a request after a failed prepare: five
# minutes.
comptime DEFAULT_RESERVE_BACKOFF_MS: UInt64 = 300_000

# The default time a lease may take to become ready, counted from its commit:
# ten minutes.
comptime DEFAULT_PREPARE_TIMEOUT_MS: UInt64 = 600_000

# The default time after a boot in which an unclaimed reservation record is
# kept: the wire's heartbeat grace, since hosts re-announce themselves within
# it.
comptime DEFAULT_REGAIN_GRACE_MS: UInt64 = 15_000


@fieldwise_init
struct WholeNodeConfig(Copyable, Movable, Equatable):
    """What an operator decides about the whole-node class of one pool. Times
    are milliseconds. The fields are public so that a file's overrides read as
    a change of one field on a default; a value is checked when it is put on a
    pool. Build one with `dedicated` or `mixed`."""

    # Most hosts whole (reserved plus held) at once; absent sets no count of its
    # own: every capable host of the pool may be whole, as many as are counted
    # when a whole-node request is decided.
    var max_whole_node: Optional[UInt64]
    # Most hosts reserved and not yet held at once.
    var max_draining: UInt64
    # Most hosts one consumer has whole at once; absent is `max_whole_node`
    # (the merged service has one bearer token, so every client is one consumer).
    var max_whole_node_per_consumer: Optional[UInt64]
    # Fewest hosts of a mixed pool left neither reserved nor held.
    var keep_for_ordinary: UInt64
    # Whether a reservation may start on the last capable host of an older
    # ordinary request.
    var allow_last_capable: Bool
    # Deprecated and ignored: a request reserves a host at once, with no wait
    # before it. Still parsed and checked so that existing pool files load
    # unchanged.
    var drain_after_ms: UInt64
    # When a reservation's host is expected to be drained at the latest,
    # counted from the reservation; absent is the request's wall limit at use
    # time. Reaching it changes nothing: a reservation is never given up, and
    # no running work is stopped. There is no default and no cap.
    var drain_deadline_ms: Optional[UInt64]
    # How long a host stays excluded for a request after a failed prepare.
    var reserve_backoff_ms: UInt64
    # Deprecated and ignored: a reservation is never given up, so there are no
    # attempts to count. Still parsed and checked (it may not be zero) so that
    # existing pool files load unchanged.
    var max_reserve_attempts: UInt32
    # The time a lease may take to become ready, counted from its commit.
    var prepare_timeout_ms: UInt64
    # Prepare failures after which a request fails `exclusive-not-ready`.
    var max_replace: UInt32
    # How long after a boot an unclaimed reservation record is kept.
    var regain_grace_ms: UInt64

    @staticmethod
    def dedicated(max_machines: Optional[UInt64]) -> Self:
        """The defaults of a dedicated pool of `max_machines` hosts: every
        host may be whole, none is kept for ordinary work. A pool with no
        machine cap (absent) sets no `max_whole_node`, so the hosts that
        joined it bound its whole hosts."""
        return Self._with_ceiling(max_machines, 0)

    @staticmethod
    def mixed(max_whole_node: UInt64) -> Self:
        """The defaults of a mixed pool that gives up to `max_whole_node`
        hosts, keeping one for ordinary work."""
        return Self._with_ceiling(Optional[UInt64](max_whole_node), 1)

    @staticmethod
    def _with_ceiling(
        max_whole_node: Optional[UInt64], keep_for_ordinary: UInt64
    ) -> Self:
        return Self(
            max_whole_node=max_whole_node,
            max_draining=1,
            max_whole_node_per_consumer=Optional[UInt64](),
            keep_for_ordinary=keep_for_ordinary,
            allow_last_capable=False,
            drain_after_ms=0,
            drain_deadline_ms=Optional[UInt64](),
            reserve_backoff_ms=DEFAULT_RESERVE_BACKOFF_MS,
            max_reserve_attempts=2,
            prepare_timeout_ms=DEFAULT_PREPARE_TIMEOUT_MS,
            max_replace=3,
            regain_grace_ms=DEFAULT_REGAIN_GRACE_MS,
        )

    def deadline_for_wall(self, max_wall_ms: UInt64) -> UInt64:
        """The reservation deadline for a request whose wall limit is
        `max_wall_ms`: `drain_deadline_ms` when set, else `max_wall_ms`."""
        if self.drain_deadline_ms:
            return self.drain_deadline_ms.value()
        return max_wall_ms

    def per_consumer_limit(self) -> Optional[UInt64]:
        """The most hosts one consumer may have whole at once:
        `max_whole_node_per_consumer`, else `max_whole_node`; absent when
        neither is set (every capable host)."""
        if self.max_whole_node_per_consumer:
            return self.max_whole_node_per_consumer
        return self.max_whole_node

    def zero_key(self) -> Optional[String]:
        """The first setting that is zero where zero is meaningless, by key
        name; absent when none is. A count that is not set is not zero."""
        if _is_zero(self.max_whole_node):
            return Optional[String]("max_whole_node")
        if self.max_draining == 0:
            return Optional[String]("max_draining")
        if _is_zero(self.per_consumer_limit()):
            return Optional[String]("max_whole_node_per_consumer")
        if self.max_reserve_attempts == 0:
            return Optional[String]("max_reserve_attempts")
        if self.max_replace == 0:
            return Optional[String]("max_replace")
        if self.reserve_backoff_ms == 0:
            return Optional[String]("reserve_backoff")
        if self.prepare_timeout_ms == 0:
            return Optional[String]("prepare_timeout")
        if self.regain_grace_ms == 0:
            return Optional[String]("regain_grace")
        if self.deadline_for_wall(1) == 0:
            return Optional[String]("drain_deadline")
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_whole_node == other.max_whole_node
            and self.max_draining == other.max_draining
            and self.max_whole_node_per_consumer
            == other.max_whole_node_per_consumer
            and self.keep_for_ordinary == other.keep_for_ordinary
            and self.allow_last_capable == other.allow_last_capable
            and self.drain_after_ms == other.drain_after_ms
            and self.drain_deadline_ms == other.drain_deadline_ms
            and self.reserve_backoff_ms == other.reserve_backoff_ms
            and self.max_reserve_attempts == other.max_reserve_attempts
            and self.prepare_timeout_ms == other.prepare_timeout_ms
            and self.max_replace == other.max_replace
            and self.regain_grace_ms == other.regain_grace_ms
        )


def _is_zero(count: Optional[UInt64]) -> Bool:
    """Whether `count` is set and zero: a count that is not set is not zero."""
    return Bool(count) and count.value() == 0
