//! The binding order of a queue of jobs (design section 5.4, "queue order is binding", and
//! section 8, rows 11 and 17): [`walk_in_order`].
//!
//! The walk decides only which entries may be offered which hosts. Whether an entry fits a
//! host, and which host it gets, is the caller's placement (on the lease server, one
//! placement round of the [`crate::Scheduler`] per entry, held to the hosts the walk leaves
//! open to it).

use std::collections::BTreeSet;

/// Walks `queue` front to back over `hosts`, and returns for each entry, in queue order, the
/// host it was placed on, or `None` for an entry that stays queued.
///
/// **Order is binding, through one held host.** Each entry is offered the hosts still open to
/// it: `place` places it on one of them and answers that host, or answers `None` when it fits
/// none of them now. The first entry placed nowhere among those that could use a host (its
/// pool: `can_use`, it fits there when the host has room) holds one host for itself: `hold`
/// names it among the open hosts the entry could use, the one where it is expected to start
/// soonest, and that host is closed to every entry after it, so the work on it drains and the
/// entry gets it (row 11). The rest of its pool stays open to the entries behind it, so a
/// waiting entry does not leave every host it could use idle. An entry placed nowhere that
/// could use a host an earlier entry holds holds nothing: its pool already has a head, and the
/// entry becomes the head on a later walk, once the entries ahead of it are placed. An entry
/// that could use no open host (all of them held, or none fits it at all) holds nothing either.
///
/// So the head of each pool starts as soon as its held host has room for it, whatever queues
/// behind it; a later entry may start before an earlier one only on a host the earlier one
/// does not hold, never by taking the host it waits for. Higher priority, and an earlier queue
/// time (`js_jobs::queue_order`), still go first: the queue's order decides which entry is a
/// pool's head.
///
/// **No mark for a share job (row 17).** The held host lasts one walk: nothing is recorded for
/// the entry, and nothing that runs is stopped for it. Work that does not walk behind it (a
/// lease, which is placed on arrival) can keep a held host from having room for a large share
/// job. Only a whole-host job is marked and drained for.
pub fn walk_in_order<J, H: Ord + Clone>(
    queue: &[J],
    hosts: &BTreeSet<H>,
    can_use: impl Fn(&J, &H) -> bool,
    hold: impl Fn(&J, &BTreeSet<H>) -> Option<H>,
    mut place: impl FnMut(&J, &BTreeSet<H>) -> Option<H>,
) -> Vec<Option<H>> {
    let mut open = hosts.clone();
    let mut held: BTreeSet<H> = BTreeSet::new();
    let mut placed = Vec::with_capacity(queue.len());
    for entry in queue {
        let host = place(entry, &open);
        let headless = !held.iter().any(|host| can_use(entry, host));
        if host.is_none() & headless {
            let usable: BTreeSet<H> = open.iter().filter(|h| can_use(entry, h)).cloned().collect();
            if let Some(chosen) = hold(entry, &usable).filter(|host| usable.contains(host)) {
                open.remove(&chosen);
                held.insert(chosen);
            }
        }
        placed.push(host);
    }
    placed
}

#[cfg(test)]
mod tests {
    use std::collections::{BTreeMap, BTreeSet};

    use super::walk_in_order;

    /// Hosts with room left, entries asking for some, and hosts big enough for each entry
    /// once empty: places an entry on the first open host with room for it.
    struct Hosts {
        room: BTreeMap<&'static str, u32>,
        size: BTreeMap<&'static str, u32>,
    }

    impl Hosts {
        fn new(hosts: &[(&'static str, u32, u32)]) -> Self {
            Self {
                room: hosts.iter().map(|(name, room, _)| (*name, *room)).collect(),
                size: hosts.iter().map(|(name, _, size)| (*name, *size)).collect(),
            }
        }

        fn names(&self) -> BTreeSet<&'static str> {
            self.room.keys().copied().collect()
        }

        /// Walks `asks` and returns where each went. A waiting head holds the host it could
        /// use with the most room left (the first of them by name on a tie).
        fn walk(&mut self, asks: &[u32]) -> Vec<Option<&'static str>> {
            let room = self.room.clone();
            self.walk_holding(asks, |_, usable| {
                let most = usable.iter().map(|host| room[host]).max()?;
                usable.iter().copied().find(|host| room[host] == most)
            })
        }

        /// Walks `asks`, a waiting head holding the host `hold` names.
        fn walk_holding(
            &mut self,
            asks: &[u32],
            hold: impl Fn(&u32, &BTreeSet<&'static str>) -> Option<&'static str>,
        ) -> Vec<Option<&'static str>> {
            let size = self.size.clone();
            let room = &mut self.room;
            walk_in_order(
                asks,
                &room.keys().copied().collect(),
                |ask, host| size[host] >= *ask,
                hold,
                |ask, open| {
                    let host = open.iter().copied().find(|host| room[host] >= *ask)?;
                    *room.get_mut(host).unwrap() -= *ask;
                    Some(host)
                },
            )
        }
    }

    /// Asserts that when a host frees, the front entry that fits it gets it and an entry
    /// behind it that would also fit does not. It catches a walk that lets a later entry
    /// take a host the front one waits for.
    #[test]
    fn the_front_entry_that_fits_a_freed_host_gets_it() {
        let mut hosts = Hosts::new(&[("a", 4, 8)]);
        assert_eq!(hosts.walk(&[6, 2]), [None, None]);
        hosts.room.insert("a", 8);
        assert_eq!(hosts.walk(&[6, 2]), [Some("a"), Some("a")]);
    }

    /// Asserts that a waiting entry holds only a host it could use: an entry behind it still
    /// takes a host the waiting one fits nowhere on, and every host stays open when nothing
    /// waits. It catches a walk that stops at the first entry that waits.
    #[test]
    fn a_waiting_entry_closes_only_the_hosts_it_could_use() {
        let mut hosts = Hosts::new(&[("big", 2, 16), ("small", 4, 4)]);
        assert_eq!(hosts.names(), BTreeSet::from(["big", "small"]));
        assert_eq!(
            hosts.walk(&[12, 2, 2, 1]),
            [None, Some("small"), Some("small"), None]
        );
        let mut empty = Hosts::new(&[]);
        assert_eq!(empty.walk(&[1]), [None]);
        assert_eq!(empty.walk(&[]), Vec::<Option<&str>>::new());
    }

    /// Asserts that a waiting head holds one host, the one `hold` names (here the one with
    /// the most room), and that the entries behind it are placed on the rest of its pool: on two
    /// hosts with 2 free of 8, an entry of 6 holds `a` and an entry of 2 goes to `b`, where the
    /// walk before this rule left both hosts idle. An entry of 2 more, behind the head, finds `b`
    /// full and holds nothing. It catches a head that closes every host it could use, and one
    /// that closes none.
    #[test]
    fn a_waiting_head_holds_one_host_and_the_rest_of_its_pool_stays_open() {
        let mut hosts = Hosts::new(&[("a", 2, 8), ("b", 2, 8)]);
        assert_eq!(hosts.walk(&[6, 2, 2]), [None, Some("b"), None]);
        assert_eq!(hosts.room["a"], 2, "a host the head holds was given away");
        let mut skewed = Hosts::new(&[("a", 1, 8), ("b", 3, 8)]);
        assert_eq!(skewed.walk(&[6, 1, 1]), [None, Some("a"), None]);
        assert_eq!(
            skewed.room["b"], 3,
            "the head held another host than the one named"
        );
    }

    /// Asserts that only the first waiting entry of a pool holds a host: an entry that waits
    /// behind it and could use the held host holds nothing, so a host stays open to the entries
    /// after both; and that the held host goes to the head once it has room, before an entry
    /// behind it that fits there too. It catches every waiting entry holding a host (a queue of
    /// waiting entries would close every host again) and a held host given to a later entry.
    #[test]
    fn only_the_head_of_a_pool_holds_and_it_gets_its_host_first() {
        let mut hosts = Hosts::new(&[("a", 2, 8), ("b", 3, 8)]);
        assert_eq!(hosts.walk(&[6, 7, 2]), [None, None, Some("a")]);
        assert_eq!(
            hosts.room["b"], 3,
            "the head held another host than the one named"
        );
        hosts.room.insert("b", 8);
        assert_eq!(hosts.walk(&[6, 7, 2]), [Some("b"), None, None]);
    }

    /// Asserts that a waiting entry holds nothing when `hold` names no host or a host it cannot
    /// use, or when no open host is left it could use, so the hosts stay open to the entries
    /// behind it. It catches a hold of a host outside the entry's pool, and a walk that holds
    /// a host when the caller named none.
    #[test]
    fn a_head_holds_nothing_when_no_usable_host_is_named() {
        let mut none = Hosts::new(&[("a", 2, 8)]);
        assert_eq!(none.walk_holding(&[6, 2], |_, _| None), [None, Some("a")]);
        let mut outside = Hosts::new(&[("big", 1, 8), ("small", 2, 4)]);
        let named = outside.walk_holding(&[6, 2], |_, _| Some("small"));
        assert_eq!(named, [None, Some("small")]);
        let mut full = Hosts::new(&[("a", 0, 4)]);
        assert_eq!(full.walk(&[6, 1]), [None, None]);
    }
}
