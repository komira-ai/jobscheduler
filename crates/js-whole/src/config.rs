//! The pool settings of the whole-node class (design whole-node.md, section 6 and the
//! timing keys of sections 3 to 5): plain data with the defaults of the design's table.
//! Nothing here reads a clock or a file; `js_registry::PoolConfig::with_whole_node` checks a
//! value against its pool.
//!
//! A pool file's values are loaded into this type and put on the registry's pool. The
//! registry reads the caps and `drain_deadline` of its reservations (`whole::reserve`),
//! `reserve_backoff`, `prepare_timeout` and `max_replace` (the prepare failure handling,
//! and how long a request's record is kept) and the dedicated defaults for a pool that has
//! none; the lease server also hands `prepare_timeout` to its job pass.

/// How long a host stays excluded for a request after a failed prepare: five minutes.
pub const DEFAULT_RESERVE_BACKOFF_MS: u64 = 300_000;
/// The default time a lease may take to become ready, counted from its commit: ten
/// minutes.
pub const DEFAULT_PREPARE_TIMEOUT_MS: u64 = 600_000;
/// The default time after a boot in which an unclaimed reservation record is kept: the
/// wire's heartbeat grace (`js_agent_wire::DEFAULT_GRACE_MS`, which a js-registry test
/// keeps equal to this), since hosts re-announce themselves within it.
pub const DEFAULT_REGAIN_GRACE_MS: u64 = 15_000;

/// What an operator decides about the whole-node class of one pool. Times are
/// milliseconds. The fields are public so a file's overrides read as struct update on a
/// default; a value is checked when it is put on a pool.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WholeNodeConfig {
    /// Most hosts whole (reserved plus held) at once; `None` sets no count of its own: every
    /// capable host of the pool may be whole, as many as are counted when a whole-node
    /// request is decided.
    pub max_whole_node: Option<usize>,
    /// Most hosts reserved and not yet held at once.
    pub max_draining: usize,
    /// Most hosts one consumer has whole at once; `None` is `max_whole_node` (the merged
    /// service has one bearer token, so every client is one consumer).
    pub max_whole_node_per_consumer: Option<usize>,
    /// Fewest hosts of a mixed pool left neither reserved nor held.
    pub keep_for_ordinary: usize,
    /// Whether a reservation may start on the last capable host of an older ordinary
    /// request.
    pub allow_last_capable: bool,
    /// Deprecated and ignored: a request reserves a host at once, with no wait before it.
    /// Still parsed and checked so that existing pool files load unchanged.
    pub drain_after_ms: u64,
    /// When a reservation's host is expected to be drained at the latest, counted from
    /// the reservation; `None` is the request's wall limit at use time. Reaching it
    /// changes nothing: a reservation is never given up, and no running work is stopped.
    /// There is no default and no cap.
    pub drain_deadline_ms: Option<u64>,
    /// How long a host stays excluded for a request after a failed prepare.
    pub reserve_backoff_ms: u64,
    /// Deprecated and ignored: a reservation is never given up, so there are no attempts
    /// to count. Still parsed and checked (it may not be zero) so that existing pool
    /// files load unchanged.
    pub max_reserve_attempts: u32,
    /// The time a lease may take to become ready, counted from its commit.
    pub prepare_timeout_ms: u64,
    /// Prepare failures after which a request fails `exclusive-not-ready`.
    pub max_replace: u32,
    /// How long after a boot an unclaimed reservation record is kept.
    pub regain_grace_ms: u64,
}

impl WholeNodeConfig {
    /// The defaults of a dedicated pool of `max_machines` hosts: every host may be
    /// whole, none is kept for ordinary work. A pool with no machine cap (`None`) sets
    /// no `max_whole_node`, so the hosts that joined it bound its whole hosts.
    pub fn dedicated(max_machines: Option<usize>) -> Self {
        Self::with_ceiling(max_machines, 0)
    }

    /// The defaults of a mixed pool that gives up to `max_whole_node` hosts, keeping
    /// one for ordinary work.
    pub fn mixed(max_whole_node: usize) -> Self {
        Self::with_ceiling(Some(max_whole_node), 1)
    }

    fn with_ceiling(max_whole_node: Option<usize>, keep_for_ordinary: usize) -> Self {
        Self {
            max_whole_node,
            max_draining: 1,
            max_whole_node_per_consumer: None,
            keep_for_ordinary,
            allow_last_capable: false,
            drain_after_ms: 0,
            drain_deadline_ms: None,
            reserve_backoff_ms: DEFAULT_RESERVE_BACKOFF_MS,
            max_reserve_attempts: 2,
            prepare_timeout_ms: DEFAULT_PREPARE_TIMEOUT_MS,
            max_replace: 3,
            regain_grace_ms: DEFAULT_REGAIN_GRACE_MS,
        }
    }

    /// The reservation deadline for a request whose wall limit is `max_wall_ms`:
    /// `drain_deadline_ms` when set, else `max_wall_ms`.
    pub fn drain_deadline_ms(&self, max_wall_ms: u64) -> u64 {
        self.drain_deadline_ms.unwrap_or(max_wall_ms)
    }

    /// The most hosts one consumer may have whole at once: `max_whole_node_per_consumer`,
    /// else `max_whole_node`; `None` when neither is set (every capable host).
    pub fn per_consumer_limit(&self) -> Option<usize> {
        self.max_whole_node_per_consumer.or(self.max_whole_node)
    }

    /// The first setting that is zero where zero is meaningless, by key name. A count that
    /// is not set is not zero.
    pub fn zero_key(&self) -> Option<&'static str> {
        let set = |count: Option<usize>| count.map_or(1, |count| count as u64);
        let counts = [
            ("max_whole_node", set(self.max_whole_node)),
            ("max_draining", self.max_draining as u64),
            (
                "max_whole_node_per_consumer",
                set(self.per_consumer_limit()),
            ),
            ("max_reserve_attempts", u64::from(self.max_reserve_attempts)),
            ("max_replace", u64::from(self.max_replace)),
            ("reserve_backoff", self.reserve_backoff_ms),
            ("prepare_timeout", self.prepare_timeout_ms),
            ("regain_grace", self.regain_grace_ms),
            ("drain_deadline", self.drain_deadline_ms(1)),
        ];
        counts
            .into_iter()
            .find(|(_, value)| *value == 0)
            .map(|(key, _)| key)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_set_drain_deadline_is_the_deadline_shorter_or_longer_than_the_wall() {
        // Catches: the deadline cut to the wall limit, or the wall limit taken whatever
        // is set: no count of attempts changes it, and nothing caps it.
        let set = |ms| WholeNodeConfig {
            drain_deadline_ms: Some(ms),
            ..WholeNodeConfig::dedicated(Some(2))
        };
        assert_eq!(set(60).drain_deadline_ms(1_000), 60);
        assert_eq!(set(5_000).drain_deadline_ms(1_000), 5_000);
    }

    #[test]
    fn a_dedicated_pool_with_no_machine_count_sets_no_whole_count() {
        // Catches: an uncapped pool given a count of its own (zero, or some fixed number),
        // which would bound its whole hosts by something other than the hosts that joined.
        let open = WholeNodeConfig::dedicated(None);
        assert_eq!(open.max_whole_node, None);
        assert_eq!(open.keep_for_ordinary, 0);
        assert_eq!(open.per_consumer_limit(), None);
        assert_eq!(open.zero_key(), None);
        let capped = WholeNodeConfig::dedicated(Some(15));
        assert_eq!(capped.max_whole_node, Some(15));
        assert_eq!(capped.per_consumer_limit(), Some(15));
    }

    #[test]
    fn the_per_consumer_limit_is_its_own_then_max_whole_node() {
        // Catches: the consumer's own limit ignored when the pool sets no count, or
        // max_whole_node taken over it.
        let own = WholeNodeConfig {
            max_whole_node_per_consumer: Some(1),
            ..WholeNodeConfig::dedicated(None)
        };
        assert_eq!(own.per_consumer_limit(), Some(1));
        let both = WholeNodeConfig {
            max_whole_node_per_consumer: Some(1),
            ..WholeNodeConfig::dedicated(Some(4))
        };
        assert_eq!(both.per_consumer_limit(), Some(1));
    }

    #[test]
    fn a_set_zero_count_is_named_and_an_unset_one_is_not() {
        // Catches: an unset count read as zero (every uncapped pool refused), and a set
        // zero let through because the field is optional.
        let zero_whole = WholeNodeConfig {
            max_whole_node: Some(0),
            ..WholeNodeConfig::dedicated(None)
        };
        assert_eq!(zero_whole.zero_key(), Some("max_whole_node"));
        let zero_consumer = WholeNodeConfig {
            max_whole_node_per_consumer: Some(0),
            ..WholeNodeConfig::dedicated(None)
        };
        assert_eq!(
            zero_consumer.zero_key(),
            Some("max_whole_node_per_consumer")
        );
        let zero_draining = WholeNodeConfig {
            max_draining: 0,
            ..WholeNodeConfig::dedicated(None)
        };
        assert_eq!(zero_draining.zero_key(), Some("max_draining"));
    }

    #[test]
    fn an_unset_drain_deadline_is_the_wall_limit() {
        // Catches: treating `None` as zero, or as a default of its own.
        let cfg = WholeNodeConfig::dedicated(Some(2));
        assert_eq!(cfg.drain_deadline_ms, None);
        assert_eq!(cfg.drain_deadline_ms(1_000), 1_000);
        assert_eq!(cfg.drain_deadline_ms(u64::MAX), u64::MAX);
    }
}
