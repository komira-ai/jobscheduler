//! What a `cpu-curve` refusal says filled the host's CPU table at the slot it names: the jobs'
//! charges, what the scheduler books beyond the jobs, and what the reading added there, which sum
//! to what the host counted. Hosts of 88 cores (96 800 m under the default slack), walked at
//! [`NOW_MS`].

use std::time::Duration;

use js_sched::{CurveTerms, Refusal, RefusalKind};
use js_sizing::CURVE_SLOTS;
use js_types::sched::usage::NodeLoad;

use super::super::HostTable;
use super::{LIMIT, NOW_MS, bursts, engine_in, leased, live, mode, reading, teach_bursts, walk};
use crate::curves::CurveSettings;
use crate::engine::jobs::PassMetrics;
use crate::engine::refusals::Refused;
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
/// text that changed. After them the line says what the reading term is made of: the 60 000 m
/// of the three jobs the reading holds (`seen`), the slot-0 charge of the job of `early` (it
/// started inside the reading's window, `unseen`) and a fifth of it (it ran the last 1 s of the
/// window's 5, `overlap`), and the 80 000 m demanded, all busy (`busy=80000m pressure=0m`:
/// no task waited for a CPU).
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

    let said = announced(&refused);
    let expected = "cpu-curve x1 (latest job new-early: counted 85000m + new 22000m > limit \
                    96800m slot=10 charges=82000m booked=2000m reading=1000m seen=60000m unseen=";
    assert!(said.contains(expected), "{said}");
    assert!(said.contains("m busy=80000m pressure=0m)"), "{said}");
    assert_sums(&said);
    // The job of `early` started 1 s ago ran the last 1 s of the reading's 5 s window.
    let (unseen, overlap) = (figure(&said, "unseen="), figure(&said, "overlap="));
    assert!(unseen > 0, "{said}");
    assert_eq!(overlap, unseen / 5, "{said}");
}

/// The one line the pass logs for host `a` of the refusals `refused`.
fn announced(refused: &Refused) -> String {
    let (lines, guard) = capture_targets();
    refused.announce(&Quiet);
    drop(guard);
    let logged = lines.taken();
    let said: Vec<&String> = logged
        .iter()
        .filter(|line| line.contains("a host refused queued jobs in this pass"))
        .collect();
    assert_eq!(said.len(), 1, "{logged:?}");
    said[0].clone()
}

/// Asserts that the terms of the `cpu-curve` refusal `said` names sum to what it counted.
fn assert_sums(said: &str) {
    let (_, segment) = said.split_once("cpu-curve x1 ").unwrap();
    let terms = ["charges=", "booked=", "reading="].map(|key| figure(segment, key));
    assert_eq!(terms.iter().sum::<u64>(), figure(segment, "counted "));
}

/// A reading numbered `seq` of a host that has used `used` millicore-windows since its agent
/// started ([`reading`]), with some task waiting for a CPU for `waited` microseconds in all.
fn pressed(seq: u64, used: u64, waited: u64) -> NodeLoad {
    NodeLoad {
        cpu_pressure_some_total_usec: waited,
        ..reading(seq, used)
    }
}

/// Asserts what a `cpu-curve` refusal says its reading term is made of. Host `a` runs three jobs
/// with no class, each charged its flat number at every slot: one of 40 000 m started a minute
/// ago, which the newest reading holds (it ran the whole window, so `seen` is 40 000 m); one of
/// 10 000 m started 2 s ago, inside that reading's window of 5 s, of which it ran the last 2 s
/// (`unseen` 10 000 m, `overlap` 10 000 x 2 / 5 = 4000 m); and one of 5000 m placed and not
/// started, which no reading holds and which is in neither. Over the window 70 000 m were busy and
/// some task waited for a CPU a fifth of the time: 84 000 m demanded, 14 000 m of it pressure. A
/// job of `late` (idle at slot 0, its burst a minute ahead), which fits beside the charges
/// (55 000 m), is refused at slot 0 by the reading term alone,
/// 44 000 m (the 84 000 m read less the 40 000 m seen): the line reads the old figures first and
/// unchanged, then `seen=40000m unseen=10000m overlap=4000m busy=70000m pressure=14000m`, and
/// charges, booked and reading still sum to what it counted. Catches a figure left out or put
/// among the old ones, a job placed and not started counted as unseen, a seen job counted as
/// unseen, a job inside the window overlapping by its whole charge or by the share it did not
/// run, and busy and pressure swapped or not summing to the demand.
#[test]
fn a_cpu_curve_refusal_says_what_its_reading_is_made_of() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    live(&mut engine, "a", ("covered", 40_000), (None, Some(60_000)));
    live(&mut engine, "a", ("inside", 10_000), (None, Some(2_000)));
    live(&mut engine, "a", ("waiting", 5_000), (None, None));
    engine.heard(&host("a"), Some(&pressed(1, 0, 1_000)), at(NOW_MS - 5_000));
    let read = pressed(2, 70_000, 1_001_000);
    engine.heard(&host("a"), Some(&read), at(NOW_MS));
    teach_bursts(&mut engine, &tables);
    let late = queued_of(&tables, "new-late", "late");
    let (placed, _) = walk(&mut engine, &[late], (&["a"], NOW_MS));
    assert!(placed.is_empty(), "{placed:?}");

    let said = announced(&engine.take_refused());
    assert!(said.contains("cpu-curve x1 (latest job new-late: counted 99000m + new "));
    let expected = "m > limit 96800m slot=0 charges=55000m booked=0m reading=44000m seen=40000m \
                    unseen=10000m overlap=4000m busy=70000m pressure=14000m)";
    assert!(said.contains(expected), "{said}");
    assert_sums(&said);
}

/// A table of 88 cores (96 800 m under the default slack) whose jobs are charged `charges` at
/// every slot, all of them held by the reading and booking a curve, with `booked` beyond the
/// jobs and the reading `above` or `below` their charges.
fn table(charges: u64, booked: u64, (above, below): (u64, u64)) -> HostTable {
    let slots = vec![charges; CURVE_SLOTS];
    HostTable {
        charges: slots.clone(),
        seen: slots.clone(),
        covered: slots,
        booked,
        above,
        below,
        cores: 88_000,
        limit: LIMIT,
    }
}

/// `at` at slot `slot` and nothing at the slots before it.
fn booking_at(slot: usize, at: u64) -> Vec<u64> {
    let mut booking = vec![0; CURVE_SLOTS];
    booking[slot] = at;
    booking
}

/// Asserts the terms of a refusal where each term of the table decides it. With 40 000 m booked
/// beyond the jobs and a reading 10 000 m above their 50 000 m of charges, the table holds the
/// bookings (the larger), and a job of 10 000 m is refused at slot 0 with 90 000 m counted:
/// `charges` 50 000, `booked` 40 000 and `reading` 0. With a reading 20 000 m below 60 000 m of
/// charges it covers, a job of 60 000 m at the 5th slot alone is refused there with 53 200 m
/// counted, the charges lowered by the shortfall faded to that slot (6800 m, 34%): `charges`
/// 53 200, the other two 0; one of 43 600 m there, which brings that slot to the limit exactly,
/// fits and is refused nowhere. Catches the reading's excess counted where the bookings hold the
/// table, charges left at what the jobs book where the reading lowers them, a slot other than the
/// first over, and a refusal of a job that fits.
#[test]
fn each_term_of_the_table_is_named_where_it_decides_the_refusal() {
    let refusal = |counted, new, terms| Refusal {
        kind: RefusalKind::CpuCurve,
        counted,
        new,
        limit: LIMIT,
        measured_cpu_millis: None,
        terms: Some(terms),
    };
    let bookings = table(50_000, 40_000, (10_000, 0));
    let terms = CurveTerms {
        slot: 0,
        charges: 50_000,
        booked: 40_000,
        reading: 0,
    };
    assert_eq!(
        bookings.first_over(&[10_000; CURVE_SLOTS]),
        Some(refusal(90_000, 10_000, terms))
    );

    let short = table(60_000, 0, (0, 20_000));
    let terms = CurveTerms {
        slot: 5,
        charges: 53_200,
        booked: 0,
        reading: 0,
    };
    assert_eq!(
        short.first_over(&booking_at(5, 60_000)),
        Some(refusal(53_200, 60_000, terms))
    );
    assert_eq!(short.first_over(&booking_at(5, 43_600)), None);
}
