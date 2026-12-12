//! The memory shadow's families of `/metrics`: the placements by verdict, by the per-slot curve
//! and by the remaining maximum, each host's projection against its readings, and each host's and
//! running job's predicted memory against what was later held.

use std::collections::BTreeMap;

use js_sched_placer::curves::{
    HeldCount, HeldPairs, HostMemoryShadow, MemoryHeld, MemoryShadowView,
};
use js_sched_placer::telemetry::RatioHistogram;
use js_types::HostId;

use super::render::render;
use super::*;

/// Asserts the memory shadow's families of a scrape that read its view: the placements by
/// verdict (2, 3 and 1, so a swap shows), the milliseconds the sooner ones would have gained,
/// the placements the memory charge admitted and the shadow refused (7),
/// and for each host in host order its projected memory, its last reading (left out for a host
/// with none), its comparisons, and those too low and by how much; the same for the remaining
/// maximum (verdicts 5, 8 and 4, 9000 ms, the host's charge); that the remaining maximum's
/// reading checks are no longer written; and that a scrape with no view writes none of them.
/// Catches a verdict given another's count, a reading written for a host that has none, and a
/// family written while the shadow is off.
#[test]
fn a_memory_shadow_view_is_written_as_its_verdicts_and_each_hosts_projection() {
    let seen = HostMemoryShadow {
        projected_bytes: 3 << 30,
        measured_bytes: Some(5 << 30),
        checks: 4,
        too_low: 1,
        short_bytes: 1 << 30,
        remaining_bytes: Some(2 << 30),
    };
    let view = MemoryShadowView {
        same: 2,
        sooner: 3,
        later: 1,
        on_admitted_shadow_refused: 7,
        sooner_ms: 45_000,
        remaining_same: 5,
        remaining_sooner: 8,
        remaining_later: 4,
        remaining_sooner_ms: 9_000,
        hosts: BTreeMap::from([
            (HostId::new("host-b").unwrap(), HostMemoryShadow::default()),
            (HostId::new("host-a").unwrap(), seen),
        ]),
        held: MemoryHeld::default(),
    };
    let none = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let text = render(&none, &Recorder::default());
    assert!(!text.contains("js_memory_curve"), "{text}");
    assert!(!text.contains("js_host_memory_projected_bytes"), "{text}");
    assert!(!text.contains("js_memory_remaining_max"), "{text}");
    assert!(!text.contains("js_host_memory_remaining_max"), "{text}");
    assert!(!text.contains("js_host_memory_held"), "{text}");
    assert!(!text.contains("js_job_memory_held"), "{text}");
    let seen = super::render::Snapshot {
        memory: Some(view),
        ..none
    };
    let text = render(&seen, &Recorder::default());
    let wanted = [
        "# TYPE js_memory_curve_placements_total counter\n\
            js_memory_curve_placements_total{verdict=\"same\"} 2\n\
            js_memory_curve_placements_total{verdict=\"sooner\"} 3\n\
            js_memory_curve_placements_total{verdict=\"later\"} 1\n",
        "# TYPE js_memory_curve_sooner_milliseconds_total counter\n\
            js_memory_curve_sooner_milliseconds_total 45000\n",
        "# TYPE js_memory_curve_on_admitted_shadow_refused_total counter\n\
            js_memory_curve_on_admitted_shadow_refused_total 7\n",
        "# TYPE js_host_memory_projected_bytes gauge\n\
            js_host_memory_projected_bytes{host=\"host-a\"} 3221225472\n\
            js_host_memory_projected_bytes{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_measured_bytes gauge\n\
            js_host_memory_measured_bytes{host=\"host-a\"} 5368709120\n# HELP",
        "# TYPE js_host_memory_projection_checks_total counter\n\
            js_host_memory_projection_checks_total{host=\"host-a\"} 4\n\
            js_host_memory_projection_checks_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_projection_low_total counter\n\
            js_host_memory_projection_low_total{host=\"host-a\"} 1\n\
            js_host_memory_projection_low_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_projection_short_bytes_total counter\n\
            js_host_memory_projection_short_bytes_total{host=\"host-a\"} 1073741824\n\
            js_host_memory_projection_short_bytes_total{host=\"host-b\"} 0\n",
        "# TYPE js_memory_remaining_max_placements_total counter\n\
            js_memory_remaining_max_placements_total{verdict=\"same\"} 5\n\
            js_memory_remaining_max_placements_total{verdict=\"sooner\"} 8\n\
            js_memory_remaining_max_placements_total{verdict=\"later\"} 4\n",
        "# TYPE js_memory_remaining_max_sooner_milliseconds_total counter\n\
            js_memory_remaining_max_sooner_milliseconds_total 9000\n",
        "# TYPE js_host_memory_remaining_max_bytes gauge\n\
            js_host_memory_remaining_max_bytes{host=\"host-a\"} 2147483648\n# HELP",
    ];
    for part in wanted {
        assert!(text.contains(part), "{part}\n{text}");
    }
    for gone in [
        "js_host_memory_remaining_max_checks_total",
        "js_host_memory_remaining_max_low_total",
        "js_host_memory_remaining_max_short_bytes_total",
    ] {
        assert!(!text.contains(gone), "{gone}\n{text}");
    }
}

/// Asserts step A's families, whole: a host whose charge at slot 8 by the mean charge met two
/// readings, 1.5 times and 0.5 times its prediction, the first above it by 3 GiB, and one of
/// its jobs whose row today at slot 0 met one report of exactly its prediction, are written as a
/// histogram of held over predicted (cumulative buckets with the bounds of the run histograms, a
/// sum of 2 and a count of 2), the pairs above (1) and the bytes above (3 GiB), labelled by host,
/// slot and charge, every other slot and charge of the host written at 0, in the order hosts,
/// then jobs; each family's help and type first. Catches a bucket that is not cumulative, a
/// count written under another slot or charge, a job's pair written as the host's, and a family
/// with no type.
#[test]
fn the_held_records_are_written_by_host_slot_and_charge() {
    let host = HostId::new("host-a").unwrap();
    let mut over = RatioHistogram::default();
    over.observe(1_500);
    over.observe(500);
    let mut pairs = HeldPairs::default();
    pairs.mean[1] = HeldCount {
        ratio: over,
        above: 1,
        above_bytes: 3 << 30,
    };
    let mut exact = RatioHistogram::default();
    exact.observe(1_000);
    let mut jobs = HeldPairs::default();
    jobs.today[0] = HeldCount {
        ratio: exact,
        above: 0,
        above_bytes: 0,
    };
    let view = MemoryShadowView {
        held: MemoryHeld {
            hosts: BTreeMap::from([(host.clone(), pairs)]),
            jobs: BTreeMap::from([(host, jobs)]),
        },
        ..MemoryShadowView::default()
    };
    let seen = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: Some(view),
    };
    let text = render(&seen, &Recorder::default());
    let labels =
        |slot: &str, charge: &str| format!("host=\"host-a\",slot=\"{slot}\",charge=\"{charge}\"");
    let empty = |name: &str, slot: &str, charge: &str| {
        let labels = labels(slot, charge);
        let mut lines: Vec<String> = [
            "0.25", "0.5", "0.75", "1", "1.25", "1.5", "2", "3", "5", "+Inf",
        ]
        .iter()
        .map(|le| format!("{name}_bucket{{{labels},le=\"{le}\"}} 0\n"))
        .collect();
        lines.push(format!(
            "{name}_sum{{{labels}}} 0\n{name}_count{{{labels}}} 0\n"
        ));
        lines.concat()
    };
    let name = "js_host_memory_held_over_predicted";
    let mean8 = labels("8", "mean");
    let host_mean8 = format!(
        "{name}_bucket{{{mean8},le=\"0.25\"}} 0\n\
         {name}_bucket{{{mean8},le=\"0.5\"}} 1\n\
         {name}_bucket{{{mean8},le=\"0.75\"}} 1\n\
         {name}_bucket{{{mean8},le=\"1\"}} 1\n\
         {name}_bucket{{{mean8},le=\"1.25\"}} 1\n\
         {name}_bucket{{{mean8},le=\"1.5\"}} 2\n\
         {name}_bucket{{{mean8},le=\"2\"}} 2\n\
         {name}_bucket{{{mean8},le=\"3\"}} 2\n\
         {name}_bucket{{{mean8},le=\"5\"}} 2\n\
         {name}_bucket{{{mean8},le=\"+Inf\"}} 2\n\
         {name}_sum{{{mean8}}} 2\n\
         {name}_count{{{mean8}}} 2\n"
    );
    let job = "js_job_memory_held_over_predicted";
    let today0 = labels("0", "today");
    let job_today0 = format!(
        "{job}_bucket{{{today0},le=\"0.25\"}} 0\n\
         {job}_bucket{{{today0},le=\"0.5\"}} 0\n\
         {job}_bucket{{{today0},le=\"0.75\"}} 0\n\
         {job}_bucket{{{today0},le=\"1\"}} 1\n\
         {job}_bucket{{{today0},le=\"1.25\"}} 1\n\
         {job}_bucket{{{today0},le=\"1.5\"}} 1\n\
         {job}_bucket{{{today0},le=\"2\"}} 1\n\
         {job}_bucket{{{today0},le=\"3\"}} 1\n\
         {job}_bucket{{{today0},le=\"5\"}} 1\n\
         {job}_bucket{{{today0},le=\"+Inf\"}} 1\n\
         {job}_sum{{{today0}}} 1\n\
         {job}_count{{{today0}}} 1\n"
    );
    let slots = ["0", "8", "32", "64", "90", "119"];
    let mut held = String::new();
    for (prefix, histogram, at) in [
        ("js_host_memory_held", &host_mean8, ("8", "mean")),
        ("js_job_memory_held", &job_today0, ("0", "today")),
    ] {
        let name = format!("{prefix}_over_predicted");
        held.push_str(&format!("# TYPE {name} histogram\n"));
        for charge in ["today", "mean"] {
            for slot in slots {
                if (slot, charge) == at {
                    held.push_str(histogram);
                } else {
                    held.push_str(&empty(&name, slot, charge));
                }
            }
        }
        for (suffix, value) in [("above_total", "1"), ("above_bytes_total", "3221225472")] {
            let name = format!("{prefix}_{suffix}");
            let mut family = format!("# TYPE {name} counter\n");
            for charge in ["today", "mean"] {
                for slot in slots {
                    let shown =
                        if (slot, charge) == ("8", "mean") && prefix == "js_host_memory_held" {
                            value
                        } else {
                            "0"
                        };
                    family.push_str(&format!("{name}{{{}}} {shown}\n", labels(slot, charge)));
                }
            }
            held.push_str(&family);
        }
    }
    let ours: String = text
        .lines()
        .filter(|line| line.contains("_memory_held") && !line.starts_with("# HELP"))
        .map(|line| format!("{line}\n"))
        .collect();
    assert_eq!(ours, held);
}
