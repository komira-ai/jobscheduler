//! The start streak's rules on their own ([`super`]): what a listing's starts and refusals do to
//! a host's streak, when a pass may offer the host, how the wait between probes grows, and what
//! is logged and counted of each change.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::StartStreak;
use js_state::StoreTime;
use js_types::HostId;

use super::StartSign::{Refused, Started};
use super::*;
use crate::metrics::Recorder;

/// The store's clock `secs` seconds from its origin.
fn at(secs: u64) -> StoreTime {
    StoreTime::from_duration(Duration::from_secs(secs))
}

/// A streak of `failed` refusals and `probes` refused probes, with its next probe at `next`
/// seconds when given.
fn streak(failed: u32, probes: u32, next: Option<u64>) -> StartStreak {
    StartStreak {
        failed,
        probes,
        next_probe: next.map(at),
    }
}

/// Catches a host held back before its bound or never held back: each refusal below
/// [`HELD_BACK_AFTER`] only counts, and the one that reaches it sets the first probe
/// [`FIRST_PROBE`] after it.
#[test]
fn the_refusal_that_reaches_the_bound_holds_the_host_back() {
    let below = after(StartStreak::default(), &[Refused, Refused], at(100));
    assert_eq!(below, streak(2, 0, None));
    assert_eq!(admit(&below, at(100)), Admit::Open);
    let held = after(below, &[Refused], at(110));
    assert_eq!(held, streak(3, 0, Some(140)));
    assert_eq!(admit(&held, at(110)), Admit::HeldBack);
    // Three refusals in one listing hold it back alike.
    let one_listing = after(
        StartStreak::default(),
        &[Refused, Refused, Refused],
        at(110),
    );
    assert_eq!(one_listing, held);
}

/// Catches a start that does not clear the streak, or one that clears what came after it in
/// the same listing: the listing's signs are taken in order.
#[test]
fn a_start_clears_the_streak_in_listing_order() {
    let held = streak(5, 2, Some(500));
    assert_eq!(after(held, &[Started], at(400)), StartStreak::default());
    assert_eq!(
        after(held, &[Refused, Started], at(600)),
        StartStreak::default()
    );
    assert_eq!(
        after(held, &[Started, Refused], at(400)),
        streak(1, 0, None)
    );
    assert_eq!(after(held, &[], at(600)), held, "no sign changes nothing");
}

/// Catches a refusal of a job placed before the host was held back that moves the probe time:
/// a refusal before the probe time only counts.
#[test]
fn a_refusal_before_the_probe_time_moves_nothing() {
    let held = streak(3, 0, Some(140));
    assert_eq!(
        after(held, &[Refused, Refused], at(139)),
        streak(5, 0, Some(140))
    );
}

/// Catches a probe refused that does not hold the host back longer, a wait that does not grow,
/// and one that grows past [`LONGEST_PROBE`]: each probe refused at or after the probe time sets
/// the next one 30 s, 60 s, 120 s, 240 s, then 300 s (and no more) after its refusal.
#[test]
fn each_probe_refused_doubles_the_wait_to_the_longest() {
    let mut now = 140;
    let mut held = streak(3, 0, Some(now));
    for (probes, waited) in [(1, 60), (2, 120), (3, 240), (4, 300), (5, 300), (6, 300)] {
        held = after(held, &[Refused], at(now));
        assert_eq!(held, streak(3 + probes, probes, Some(now + waited)));
        assert_eq!(admit(&held, at(now + waited - 1)), Admit::HeldBack);
        assert_eq!(admit(&held, at(now + waited)), Admit::Probe);
        now += waited + 5;
    }
    // Two refusals in one listing at the probe time are one probe: the second is before the
    // probe time the first set.
    let two = after(streak(3, 0, Some(140)), &[Refused, Refused], at(150));
    assert_eq!(two, streak(5, 1, Some(210)));
}

/// Catches a wait that overflows or passes [`LONGEST_PROBE`] after many probes.
#[test]
fn the_wait_is_doubled_and_held_to_the_longest() {
    assert_eq!(wait(0), FIRST_PROBE);
    assert_eq!(wait(3), Duration::from_secs(240));
    assert_eq!(wait(4), LONGEST_PROBE);
    assert_eq!(wait(u32::MAX), LONGEST_PROBE);
}

/// Catches a host below the bound held back, and a held-back host with no probe time (a row
/// this build never writes) never offered again.
#[test]
fn a_pass_offers_by_the_streak() {
    assert_eq!(admit(&StartStreak::default(), at(0)), Admit::Open);
    assert_eq!(admit(&streak(2, 0, Some(900)), at(0)), Admit::Open);
    assert_eq!(admit(&streak(3, 0, Some(900)), at(899)), Admit::HeldBack);
    assert_eq!(admit(&streak(3, 0, Some(900)), at(900)), Admit::Probe);
    assert_eq!(admit(&streak(3, 0, None), at(0)), Admit::Probe);
}

/// What [`tell`] counted for each change of `changes`, on one host.
fn told(changes: &[(StartStreak, StartStreak)]) -> BTreeMap<(String, &'static str), u64> {
    let recorder = Recorder::default();
    let host = HostId::new("host-a").unwrap();
    for (before, after) in changes {
        tell(&host, (before, after), at(100), &recorder);
    }
    recorder.start_streaks()
}

/// Catches a change of the streak an operator is not told of, and one told that is no change:
/// the host held back, a probe refused and the host taking placements again are each counted
/// once; a refusal below the bound and one before the probe time are not.
#[test]
fn each_change_is_counted_and_nothing_else() {
    let key = |change| ("host-a".to_owned(), change);
    let counted = told(&[
        (streak(1, 0, None), streak(2, 0, None)),
        (streak(2, 0, None), streak(3, 0, Some(130))),
        (streak(3, 0, Some(130)), streak(4, 0, Some(130))),
        (streak(4, 0, Some(130)), streak(5, 1, Some(160))),
        (streak(5, 1, Some(160)), StartStreak::default()),
        (StartStreak::default(), StartStreak::default()),
    ]);
    let expected = BTreeMap::from([
        (key("held-back"), 1),
        (key("probe-refused"), 1),
        (key("recovered"), 1),
    ]);
    assert_eq!(counted, expected);
}

/// Catches a refusal counted against its host that is not the host's, and one of the host's not
/// counted: a refusal with no code or with a code the server does not know is the host's; a
/// refusal for the job's own fault, a start refused for capacity, the refusals that send a job
/// back to the queue by design (as the agent lists them, and as the end of a job they sent back
/// too often names them) and an end of a job that ran are not.
#[test]
fn only_a_start_the_host_refused_for_its_own_cause_counts() {
    use crate::job_retry::host_refused;
    use js_jobs::{JobEnd, JobId, StartFailure};

    let job = JobId::parse("job-1").unwrap();
    let refused = |detail: &str| JobEnd::Refused {
        failure: StartFailure::AgentRefused,
        detail: detail.to_owned(),
    };
    assert!(host_refused(
        &JobEnd::FailedToStart(StartFailure::AgentRefused),
        &job
    ));
    for detail in [
        "vm-unavailable",
        "start-failed: the host path /srv/a (root put): No such file or directory",
        "input-unavailable: the host path /srv/a (root put): No such file or directory",
    ] {
        assert!(host_refused(&refused(detail), &job), "{detail}");
    }
    assert!(!host_refused(
        &JobEnd::FailedToStart(StartFailure::NoCapacity),
        &job
    ));
    for detail in [
        "invalid-job: the job names no program",
        "host-held",
        "no-capacity",
        "no-capacity: host-a, host-b",
        "bundle-pending",
        "input-unavailable: provider-wait",
        "input-unavailable: provider-wait: host-a",
    ] {
        assert!(!host_refused(&refused(detail), &job), "{detail}");
    }
    assert!(!host_refused(&JobEnd::Lost, &job));
}
