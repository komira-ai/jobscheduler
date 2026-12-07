//! What a `cpu-curve` refusal says filled the host's CPU table at the slot it names: the jobs'
//! charges, what the scheduler books beyond the jobs, and what the reading added there, which sum
//! to what the host counted. Hosts of 88 cores (96 800 m under the default slack), walked at
//! [`NOW_MS`].

use std::time::Duration;

use js_sched::RefusalKind;

use super::{LIMIT, NOW_MS, bursts, leased, mode, reading, walk};
use crate::curves::CurveSettings;
use crate::engine::jobs::PassMetrics;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{capture_targets, queued_of};

/// Metrics that keep nothing.
struct Quiet;

impl PassMetrics for Quiet {
    fn job_placed(&self, _: Duration) {}

    fn store_write_failed(&self) {}
}

/// The number that follows `key` in `text`; panics when there is none.
fn figure(text: &str, key: &str) -> u64 {
    let (_, after) = text
        .split_once(key)
        .unwrap_or_else(|| panic!("{key} in {text}"));
    let digits: String = after.chars().take_while(char::is_ascii_digit).collect();
    digits
        .parse()
        .unwrap_or_else(|_| panic!("a number after {key} in {text}"))
}

/// Asserts that a `cpu-curve` refusal names the first slot over and the three terms of the
/// host's table there, which sum to what it counted. Host `a` runs three jobs of 20 000 m with no
/// class (started a minute ago, so the newest reading holds them) and a job of `early` a second
/// old (its burst of 22 cores comes at the 10th slot), has a lease of 2000 m that no live job
/// accounts for (booked beyond the jobs, at every slot), and a reading of 80 000 m busy, 20 000 m
/// above the 60 000 m of jobs it holds (faded to 3000 m at the 10th slot, 15%). A job of `early`
/// fits up to the 9th slot and not at the 10th, where its burst meets the other's: the line the
/// pass logs reads `counted 85000m + new 22000m > limit 96800m slot=10 charges=82000m
/// booked=2000m reading=1000m`, the old text first and unchanged, and 82 000 + 2000 + 1000 is
/// the 85 000 counted: the reading adds only what it shows beyond the bookings, since the table
/// takes the larger of the two. Catches a refusal that does not say what filled the table, a
/// slot other than the one the count was read at, a term counted twice or left out, and old
/// text that changed.
#[test]
fn cpu_curve_refusal_names_its_slot_and_terms() {
    let tables = Tables::new();
    let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
    leased(&mut engine, "a", ("lease", 2_000));
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 80_000)), at(NOW_MS));
    let early = queued_of(&tables, "new-early", "early");
    let (placed, _) = walk(&mut engine, &[early], (&["a"], NOW_MS));
    assert!(placed.is_empty(), "{placed:?}");

    let refused = engine.take_refused();
    let (job, latest) = refused.latest(&host("a"), RefusalKind::CpuCurve).unwrap();
    assert_eq!(job.to_string(), "new-early");
    assert_eq!(
        (latest.counted, latest.new, latest.limit),
        (85_000, 22_000, LIMIT)
    );

    let (lines, guard) = capture_targets();
    refused.announce(&Quiet);
    drop(guard);
    let logged = lines.taken();
    let said: Vec<&String> = logged
        .iter()
        .filter(|line| line.contains("a host refused queued jobs in this pass"))
        .collect();
    assert_eq!(said.len(), 1, "{logged:?}");
    let expected = "cpu-curve x1 (latest job new-early: counted 85000m + new 22000m > limit \
                    96800m slot=10 charges=82000m booked=2000m reading=1000m)";
    let (_, segment) = said[0].split_once("cpu-curve x1 ").unwrap();
    assert!(said[0].contains(expected), "{}", said[0]);
    let terms = ["charges=", "booked=", "reading="].map(|key| figure(segment, key));
    assert_eq!(terms.iter().sum::<u64>(), figure(segment, "counted "));
}
