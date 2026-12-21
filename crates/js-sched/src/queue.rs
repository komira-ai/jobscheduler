//! The order of a queue of jobs, with backfill (design section 5.4, "queue order is binding",
//! and section 8, rows 11 and 17): [`walk_in_order`] over the hosts a [`QueueBackfill`] describes.
//!
//! The walk decides only which entries may be offered which hosts, and which hosts an entry
//! that waits holds. Whether an entry fits a host, which host it gets, the start it expects on
//! a host and when its own use ends are the caller's (on the lease server, the placer's: one
//! placement round of the [`crate::Scheduler`] per entry, held to the hosts the walk offers it,
//! and the hosts' CPU curves).

use std::collections::{BTreeMap, BTreeSet};

/// What [`walk_in_order`] asks of its caller about the entries `J` of a queue and the hosts `H`
/// they may be placed on.
pub trait QueueBackfill<J, H> {
    /// When the entry a host is held for is expected to start there, from now.
    type Start;

    /// Whether `entry` could run on `host` when the host has room: it matches the host's
    /// platform and fits the host's size, whatever runs there now.
    fn can_use(&self, entry: &J, host: &H) -> bool;

    /// Whether `entry` and `other` are the same size: offered the same hosts, each fits
    /// wherever the other fits and their use ends at the same time. An entry the same size as
    /// one that waited before it in the walk would wait too.
    fn same_size(&self, entry: &J, other: &J) -> bool;

    /// Whether `entry` may be offered `host`, held for an entry expected to start there at
    /// `start`: only when placing it there, should it fit, delays no entry held to start at
    /// `start`. The caller answers this with the test that places: on a host it judges with the
    /// held entry's own use counted from `start`, any entry it would fit beside it; on any other
    /// host, an entry all of whose use ends by `start` if it starts now.
    fn takes_held(&self, entry: &J, host: &H, start: &Self::Start) -> bool;

    /// Places `entry` on one of `offered`, the hosts the walk offers it, and answers that
    /// host; `None` when it fits none of them now, as always when `offered` is empty.
    fn place(&mut self, entry: &J, offered: &BTreeSet<H>) -> Option<H>;

    /// The hosts of `open` that `entry`, which waits, holds, each with the start it expects
    /// there; `behind` when a host it could use is held already, for an entry before it. An
    /// entry that can tell its start holds the one host where it is expected to start first,
    /// and only when it is not `behind`: it waits its turn behind the entry that holds. An entry
    /// that can tell no start holds every host of `open` it could use, `behind` or not.
    fn reserve(&mut self, entry: &J, open: &BTreeSet<H>, behind: bool) -> BTreeMap<H, Self::Start>;
}

/// Walks `queue` front to back over `hosts`, and returns for each entry, in queue order, the
/// host it was placed on, or `None` for an entry that stays queued.
///
/// **Backfill.** Each entry is offered every host no entry before it holds, and each held
/// host it may take without delaying the entry held there ([`QueueBackfill::takes_held`]);
/// [`QueueBackfill::place`] places it on one of them or answers `None`. An entry that waits
/// holds hosts for itself ([`QueueBackfill::reserve`]): the host where it is expected to start
/// first, at that start, or every host it could use when it can tell no start. An entry behind
/// it then takes any other host it fits now, and a held host only where the caller says it
/// leaves the start held there whole, so it never delays the held entry there. This is the
/// backfill of batch schedulers (Slurm's `sched/backfill`): one waiting entry no longer closes
/// every host it could use to every entry behind it.
///
/// **Which entries hold.** An entry that can tell its start holds a host only when no host is
/// held yet that it could use ([`QueueBackfill::can_use`]): the first such entry that waits for
/// a set of hosts holds one of them, and an entry behind it that could use one waits its turn,
/// as it waits behind it in the queue. So the entries behind a few large ones that wait still
/// find the hosts those do not hold, however many of them wait. An entry that can tell no start
/// holds every host it could use that no entry before it holds, closed (a start that takes
/// nothing): the order before backfill. Each held host is held for one entry, and the walk holds
/// at most as many hosts as `hosts` has, whatever the queue's length. When a host frees, the
/// front entry that fits it gets it (row 11): a held host takes nothing that would still use it
/// at the start of the entry it is held for.
///
/// **Equal sizes keep their order.** An entry the same size as one that waited before it in
/// the walk ([`QueueBackfill::same_size`]) is offered no host: it would fit nowhere the other
/// did not. So entries of one size are placed in queue order, and a walk tries the hosts for
/// at most one entry of each size that waits.
///
/// **No mark (row 17).** Nothing is marked or kept for an entry that waits beyond this walk,
/// and nothing that runs is stopped for it: the next walk holds again, from the hosts as they
/// are then.
pub fn walk_in_order<J: Clone, H: Ord + Clone, B: QueueBackfill<J, H>>(
    queue: &[J],
    hosts: &BTreeSet<H>,
    walk: &mut B,
) -> Vec<Option<H>> {
    walk_on(queue, &mut Walked::new(hosts), walk)
}

/// Where a walk ([`walk_in_order`]) stands after the entries it walked: the hosts no entry
/// holds, the hosts held with the start each is held for, and the entries that waited, each
/// once for its size. [`walk_on`] walks more entries from it, as if they had been behind the
/// last entry walked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Walked<J, H, S> {
    /// The hosts no entry holds.
    pub open: BTreeSet<H>,
    /// The hosts held, each with the start of the entry it is held for.
    pub held: BTreeMap<H, S>,
    /// The entries that waited and were the same size as no entry that waited before them, in
    /// queue order.
    pub waited: Vec<J>,
}

impl<J, H: Ord + Clone, S> Walked<J, H, S> {
    /// A walk of no entry yet over `hosts`: every host open, none held.
    #[must_use]
    pub fn new(hosts: &BTreeSet<H>) -> Self {
        Self {
            open: hosts.clone(),
            held: BTreeMap::new(),
            waited: Vec::new(),
        }
    }
}

/// [`walk_in_order`] of `queue` from `walked`, where a walk of the entries before them left
/// off, which it brings to where it stands after `queue`: for each entry of `queue`, the host
/// it was placed on, or `None`. The entries of `walked` and of `queue` are judged by `walk`
/// alike, so a walk of a queue in two parts decides as a walk of the whole does.
pub fn walk_on<J: Clone, H: Ord + Clone, B: QueueBackfill<J, H>>(
    queue: &[J],
    walked: &mut Walked<J, H, B::Start>,
    walk: &mut B,
) -> Vec<Option<H>> {
    let mut placed = Vec::with_capacity(queue.len());
    for entry in queue {
        let behind_same = walked
            .waited
            .iter()
            .any(|other| walk.same_size(entry, other));
        let offered = if behind_same {
            BTreeSet::new()
        } else {
            let held = walked.held.iter();
            let ends = held.filter(|(host, start)| walk.takes_held(entry, host, start));
            let mut offered = walked.open.clone();
            offered.extend(ends.map(|(host, _)| host.clone()));
            offered
        };
        let host = walk.place(entry, &offered);
        if host.is_none() {
            if !behind_same {
                walked.waited.push(entry.clone());
            }
            let behind = walked.held.keys().any(|host| walk.can_use(entry, host));
            for (host, start) in walk.reserve(entry, &walked.open, behind) {
                walked.open.remove(&host);
                walked.held.insert(host, start);
            }
        }
        placed.push(host);
    }
    placed
}

#[cfg(test)]
mod tests {
    use std::collections::{BTreeMap, BTreeSet};

    use super::{QueueBackfill, Walked, walk_in_order, walk_on};

    /// An entry: what it asks for, and when its use ends (`None`: not known).
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    struct Ask {
        size: u32,
        ends: Option<u32>,
    }

    /// An entry asking for `size` whose end is not known.
    fn ask(size: u32) -> Ask {
        Ask { size, ends: None }
    }

    /// An entry asking for `size` whose use ends at `ends`.
    fn ending(size: u32, ends: u32) -> Ask {
        Ask {
            size,
            ends: Some(ends),
        }
    }

    /// Hosts with room left, entries asking for some, hosts big enough for each entry once
    /// empty, and when each host frees (`None`: not known): places an entry on the first
    /// offered host with room for it; an entry that waits expects to start, on a host it fits
    /// once empty, when the host frees.
    struct Hosts {
        room: BTreeMap<&'static str, u32>,
        size: BTreeMap<&'static str, u32>,
        frees: BTreeMap<&'static str, Option<u32>>,
        /// The hosts whose room already counts what the entry held there will use from its
        /// start: held, each is offered any entry, which it takes when it has room for it.
        judged: BTreeSet<&'static str>,
        /// Each placement round, as the entry and the hosts it was offered.
        offers: Vec<(Ask, BTreeSet<&'static str>)>,
    }

    impl Hosts {
        fn new(hosts: &[(&'static str, u32, u32)]) -> Self {
            Self {
                room: hosts.iter().map(|(name, room, _)| (*name, *room)).collect(),
                size: hosts.iter().map(|(name, _, size)| (*name, *size)).collect(),
                frees: hosts.iter().map(|(name, _, _)| (*name, None)).collect(),
                judged: BTreeSet::new(),
                offers: Vec::new(),
            }
        }

        /// The same, each host freeing at the time given.
        fn freeing(hosts: &[(&'static str, u32, u32, u32)]) -> Self {
            let mut new = Self::new(&hosts.iter().map(|h| (h.0, h.1, h.2)).collect::<Vec<_>>());
            new.frees = hosts.iter().map(|h| (h.0, Some(h.3))).collect();
            new
        }

        fn names(&self) -> BTreeSet<&'static str> {
            self.room.keys().copied().collect()
        }

        /// Walks `asks` and returns where each went.
        fn walk(&mut self, asks: &[Ask]) -> Vec<Option<&'static str>> {
            let names = self.names();
            walk_in_order(asks, &names, self)
        }
    }

    impl QueueBackfill<Ask, &'static str> for Hosts {
        type Start = u32;

        fn can_use(&self, entry: &Ask, host: &&'static str) -> bool {
            self.size[host] >= entry.size
        }

        fn same_size(&self, entry: &Ask, other: &Ask) -> bool {
            entry == other
        }

        fn takes_held(&self, entry: &Ask, host: &&'static str, start: &u32) -> bool {
            self.judged.contains(host) | entry.ends.is_some_and(|ends| ends <= *start)
        }

        fn place(&mut self, entry: &Ask, offered: &BTreeSet<&'static str>) -> Option<&'static str> {
            self.offers.push((*entry, offered.clone()));
            let host = offered
                .iter()
                .copied()
                .find(|host| self.room[host] >= entry.size)?;
            *self.room.get_mut(host).unwrap() -= entry.size;
            Some(host)
        }

        fn reserve(
            &mut self,
            entry: &Ask,
            open: &BTreeSet<&'static str>,
            behind: bool,
        ) -> BTreeMap<&'static str, u32> {
            let usable: Vec<&'static str> = open
                .iter()
                .copied()
                .filter(|host| self.can_use(entry, host))
                .collect();
            let known = usable
                .iter()
                .filter_map(|host| self.frees[host].map(|at| (at, *host)))
                .min();
            match known {
                Some(_) if behind => BTreeMap::new(),
                Some((at, host)) => BTreeMap::from([(host, at)]),
                None => usable.into_iter().map(|host| (host, 0)).collect(),
            }
        }
    }

    /// Asserts that when a host frees, the front entry that fits it gets it and an entry
    /// behind it that would also fit does not, when no start can be told on the host. It
    /// catches a walk that lets a later entry take a host the front one waits for.
    #[test]
    fn the_front_entry_that_fits_a_freed_host_gets_it() {
        let mut hosts = Hosts::new(&[("a", 4, 8)]);
        assert_eq!(hosts.walk(&[ask(6), ask(2)]), [None, None]);
        hosts.room.insert("a", 8);
        assert_eq!(hosts.walk(&[ask(6), ask(2)]), [Some("a"), Some("a")]);
    }

    /// Asserts that a waiting entry that can tell no start holds only the hosts it could use:
    /// an entry behind it still takes a host the waiting one fits nowhere on, and every host
    /// stays open when nothing waits; and that an entry that can tell no start holds the hosts
    /// it could use even behind another that holds (the small host, closed to the entry of 1
    /// behind both), as the order before backfill did. It catches a walk that stops at the first
    /// entry that waits, and one that opens to later entries a host an entry with no start
    /// waits for.
    #[test]
    fn a_waiting_entry_holds_only_the_hosts_it_could_use() {
        let mut hosts = Hosts::new(&[("big", 2, 16), ("small", 4, 4)]);
        assert_eq!(hosts.names(), BTreeSet::from(["big", "small"]));
        assert_eq!(
            hosts.walk(&[ask(12), ask(2), ask(2), ask(1)]),
            [None, Some("small"), Some("small"), None]
        );
        let mut behind = Hosts::new(&[("big", 2, 16), ("small", 2, 4)]);
        assert_eq!(behind.walk(&[ask(12), ask(3), ask(1)]), [None, None, None]);
        let mut empty = Hosts::new(&[]);
        assert_eq!(empty.walk(&[ask(1)]), [None]);
        assert_eq!(empty.walk(&[]), Vec::<Option<&str>>::new());
    }

    /// Asserts the measured shape: a large entry at the front fits no host now, and the
    /// hosts have room for the small ones behind it. It holds only the host that frees first,
    /// and the small entries are placed at once on the others; one whose use ends by the held
    /// start is placed on the held host too, and one that ends after it, or whose end is not
    /// known, is not. It catches a walk that closes every host the front entry could use to
    /// every entry behind it, and one that lets a later entry use a held host past its start.
    #[test]
    fn small_entries_behind_a_large_one_that_fits_nowhere_take_the_room_it_does_not_hold() {
        let mut hosts = Hosts::freeing(&[("a", 2, 16, 30), ("b", 2, 16, 10), ("c", 2, 16, 20)]);
        let walked = hosts.walk(&[
            ask(12),
            ask(2),
            ask(2),
            ending(1, 10),
            ending(1, 11),
            ask(1),
        ]);
        assert_eq!(walked, [None, Some("a"), Some("c"), Some("b"), None, None]);
        let offered: Vec<BTreeSet<&str>> = hosts.offers.iter().map(|(_, o)| o.clone()).collect();
        assert_eq!(
            offered,
            [
                BTreeSet::from(["a", "b", "c"]),
                BTreeSet::from(["a", "c"]),
                BTreeSet::from(["a", "c"]),
                BTreeSet::from(["a", "b", "c"]),
                BTreeSet::from(["a", "c"]),
                BTreeSet::from(["a", "c"]),
            ]
        );
    }

    /// Asserts that the held start bounds what a held host takes: an entry whose use ends
    /// exactly at the start is offered the host, and one a unit later is not, and that a host
    /// held with no start it can tell (start 0) takes nothing whose end is not 0. It catches an
    /// off-by-one at the start and a held host offered to an entry of unknown end.
    #[test]
    fn a_held_host_takes_only_what_ends_by_its_start() {
        let mut hosts = Hosts::freeing(&[("a", 0, 8, 5)]);
        let walked = hosts.walk(&[ask(4), ending(1, 6), ending(1, 5), ask(1)]);
        assert_eq!(walked, [None, None, None, None]);
        let offered: Vec<usize> = hosts.offers.iter().map(|(_, o)| o.len()).collect();
        assert_eq!(offered, [1, 0, 1, 0]);
        let mut closed = Hosts::new(&[("a", 1, 8)]);
        assert_eq!(
            closed.walk(&[ask(4), ending(1, 1), ending(1, 0)]),
            [None, None, Some("a")]
        );
    }

    /// Asserts that the walk asks about each held host on its own: of two hosts held for two
    /// large entries (host `a` for the entry of 6 at 5, host `b` for the entry of 12 at 7), the
    /// one whose room already counts its held entry's use is offered the small entries behind
    /// them whatever their end, and takes the one it has room for, while the other is offered
    /// only the entry that ends by its start. It catches a walk that asks about a held host
    /// without naming it, and one that offers a held host the caller judges only what ends by
    /// its start.
    #[test]
    fn a_held_host_the_caller_judges_is_offered_whatever_ends_when() {
        let mut hosts = Hosts::freeing(&[("a", 2, 8, 5), ("b", 2, 16, 7)]);
        hosts.judged.insert("a");
        let walked = hosts.walk(&[ask(6), ask(12), ask(2), ending(2, 7), ask(1)]);
        assert_eq!(walked, [None, None, Some("a"), Some("b"), None]);
        let offered: Vec<BTreeSet<&str>> = hosts.offers.iter().map(|(_, o)| o.clone()).collect();
        assert_eq!(
            offered,
            [
                BTreeSet::from(["a", "b"]),
                BTreeSet::from(["a", "b"]),
                BTreeSet::from(["a"]),
                BTreeSet::from(["a", "b"]),
                BTreeSet::from(["a"]),
            ]
        );
    }

    /// Asserts that only the first entry that waits for a set of hosts holds them: a second
    /// large entry that could use the held host holds nothing, so the small entry behind both
    /// still takes the other host; and that an entry that could use none of the held hosts
    /// holds its own (the large entry behind one that holds the small host holds the big one,
    /// so an entry ending after the big host's start is offered nothing). It catches a walk
    /// where every waiting entry holds a host, which closes the hosts again once enough large
    /// entries wait, and one where a later entry never holds a host of its own.
    #[test]
    fn only_the_first_entry_waiting_for_a_host_holds_it() {
        let mut hosts = Hosts::freeing(&[("a", 1, 16, 10), ("b", 1, 16, 20), ("gpu", 1, 4, 5)]);
        let walked = hosts.walk(&[ask(12), ending(11, 50), ask(1)]);
        assert_eq!(walked, [None, None, Some("b")]);
        let offered: Vec<BTreeSet<&str>> = hosts.offers.iter().map(|(_, o)| o.clone()).collect();
        assert_eq!(
            offered,
            [
                BTreeSet::from(["a", "b", "gpu"]),
                BTreeSet::from(["b", "gpu"]),
                BTreeSet::from(["b", "gpu"]),
            ]
        );
        let mut split = Hosts::freeing(&[("big", 0, 16, 10), ("small", 0, 4, 5)]);
        let walked = split.walk(&[ask(3), ask(12), ending(1, 5), ending(1, 11)]);
        assert_eq!(walked, [None, None, None, None]);
        let offered: Vec<BTreeSet<&str>> = split.offers.iter().map(|(_, o)| o.clone()).collect();
        assert_eq!(
            offered,
            [
                BTreeSet::from(["big", "small"]),
                BTreeSet::from(["big"]),
                BTreeSet::from(["big", "small"]),
                BTreeSet::new(),
            ]
        );
    }

    /// Asserts that an entry the same size as one that waited before it is offered no host, so
    /// entries of one size keep their order and a queue of many tries the hosts once; and that
    /// an entry of another size behind them is still offered the hosts it may use. It catches a
    /// walk that offers every entry of a waiting size the hosts again, and one that stops
    /// offering after the first entry that waits.
    #[test]
    fn entries_the_size_of_one_that_waited_wait_without_a_round() {
        let mut hosts = Hosts::freeing(&[("a", 4, 8, 10), ("b", 3, 8, 20)]);
        let walked = hosts.walk(&[ask(6), ask(6), ask(6), ask(5), ask(3)]);
        assert_eq!(walked, [None, None, None, None, Some("b")]);
        let offered: Vec<(u32, usize)> = hosts
            .offers
            .iter()
            .map(|(a, o)| (a.size, o.len()))
            .collect();
        assert_eq!(offered, [(6, 2), (6, 0), (6, 0), (5, 1), (3, 1)]);
    }

    /// Asserts that a walk of a queue in two parts, the second going on from where the first
    /// ended ([`walk_on`]), places every entry where a walk of the whole queue places it and
    /// ends where that walk ends, at every split: a large entry that waits and holds the host
    /// that frees first, entries that fit the hosts it does not hold, one that ends by the held
    /// start, one the same size as one that waited, and one that waits behind a held host. It
    /// catches a second part that forgets the hosts the first held, the entries that waited in
    /// it, or the hosts it left open.
    #[test]
    fn a_walk_in_two_parts_decides_as_a_walk_of_the_whole_queue() {
        let asks = [
            ask(12),
            ending(2, 10),
            ask(2),
            ask(12),
            ending(1, 10),
            ending(3, 40),
            ask(1),
            ask(2),
        ];
        let hosts = || Hosts::freeing(&[("a", 2, 16, 30), ("b", 2, 16, 10), ("c", 3, 4, 20)]);
        let names = hosts().names();
        let mut whole = Walked::new(&names);
        let expected = walk_on(&asks, &mut whole, &mut hosts());
        assert_eq!(walk_in_order(&asks, &names, &mut hosts()), expected);
        assert!(expected.iter().any(Option::is_some), "{expected:?}");
        assert!(expected.iter().any(Option::is_none), "{expected:?}");
        for split in 0..=asks.len() {
            let mut parts = hosts();
            let mut walked = Walked::new(&names);
            let mut placed = walk_on(&asks[..split], &mut walked, &mut parts);
            placed.extend(walk_on(&asks[split..], &mut walked, &mut parts));
            assert_eq!(placed, expected, "split at {split}");
            assert_eq!(walked, whole, "split at {split}");
        }
    }
}
