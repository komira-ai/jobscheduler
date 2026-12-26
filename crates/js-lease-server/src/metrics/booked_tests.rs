//! The per-host booked gauges and the prediction families of `/metrics`, as the renderer writes
//! them for a snapshot: a host the placer books by curve shows its sum now as booked, its flat
//! bookings beside it, and the largest total of its sum with the offset it is first reached at; a
//! host it books flat shows its flat bookings and no sum.

use std::collections::BTreeMap;

use js_sched_placer::curves::{
    CurveView, HostErrors, HostMemoryShadow, MemoryShadowView, RecordDefinition, RecordResource,
    SumView, TermSource,
};
use js_types::HostId;

use super::render::{HostSeen, Snapshot, Split, render};
use super::scrape::bookings;
use super::*;
use crate::agent_api::job_rig::{BOOKED, clocked_rig, placed, spec};
use crate::job_expiry::JobLimits;

const GIB: u64 = 1 << 30;

/// A host of 8 cores and 16 GiB whose booked CPU and memory are `cpu` and `memory`, flat
/// bookings `flat`, and sums `sums`.
fn host(
    name: &str,
    (cpu, memory): (u64, u64),
    flat: (u64, u64),
    sums: (Option<SumView>, Option<SumView>),
) -> HostSeen {
    HostSeen {
        host: HostId::new(name).unwrap(),
        cpu: Split::of(8_000, cpu),
        memory: Split::of(16 * GIB, memory),
        cpu_flat: flat.0,
        memory_flat: flat.1,
        cpu_sum: sums.0,
        memory_sum: sums.1,
        mark: None,
        live: true,
        cpu_pressure_some_usec: None,
        actions_oom_events: None,
        host_swap_used_bytes: None,
        agent_version: None,
        agent_start_secs: None,
        agent_rss_bytes: None,
    }
}

/// The lines of the family `name` of `text`, after its HELP and TYPE lines.
fn lines_of(text: &str, name: &str) -> Vec<String> {
    let kind = format!("# TYPE {name} ");
    let rest = text.split_once(&kind).map_or("", |(_, rest)| rest);
    let mut lines = rest.lines().skip(1);
    let family = lines.by_ref().take_while(|line| !line.starts_with('#'));
    family.map(str::to_owned).collect()
}

/// A snapshot of `hosts` and, when set, a curve view.
fn snapshot(hosts: Vec<HostSeen>, curves: Option<CurveView>) -> Snapshot {
    Snapshot {
        jobs: None,
        hosts,
        curves,
        telemetry: None,
        memory: None,
    }
}

/// Asserts the host gauges of a snapshot of three hosts. `host-a` is booked by curve for CPU
/// and memory: its CPU sum is 3500 m now (its flat bookings add up to 9000 m) and reaches 12250 m
/// 2.5 s ahead; its memory sum is 6 GiB now (flat 7 GiB) and reaches 9 GiB 60 s ahead. `host-b`
/// is booked flat (100 m, 1 GiB), so it has no line of the maximum and its offset. `host-c`'s sum
/// is 9000 m on 8000 m of cores: booked 9000, free 0. Booked and free are the sum's, the flat
/// bookings keep their own families, and the maximum and its offset are written in the order of
/// the hosts. Catches booked read from the flat bookings on a curve host, free that wraps below 0,
/// a flat figure read from the sum, a maximum written for a flat host, and an offset not in
/// seconds.
#[test]
fn a_curve_hosts_booked_is_its_sum_now_with_the_flat_bookings_and_the_maximum_beside_it() {
    let a = host(
        "host-a",
        (3_500, 6 * GIB),
        (9_000, 7 * GIB),
        (
            Some(SumView {
                now: 3_500,
                max: 12_250,
                max_offset_ms: 2_500,
            }),
            Some(SumView {
                now: 6 * GIB,
                max: 9 * GIB,
                max_offset_ms: 60_000,
            }),
        ),
    );
    let b = host("host-b", (100, GIB), (100, GIB), (None, None));
    let sum = |now| SumView {
        now,
        max: now,
        max_offset_ms: 0,
    };
    let c = host("host-c", (9_000, GIB), (0, GIB), (Some(sum(9_000)), None));
    let text = render(&snapshot(vec![a, b, c], None), &Recorder::default());
    let expect = |name: &str, lines: &[&str]| {
        assert_eq!(lines_of(&text, name), lines, "{name}\n{text}");
    };
    expect(
        "js_host_cpu_booked_millicores",
        &[
            "js_host_cpu_booked_millicores{host=\"host-a\"} 3500",
            "js_host_cpu_booked_millicores{host=\"host-b\"} 100",
            "js_host_cpu_booked_millicores{host=\"host-c\"} 9000",
        ],
    );
    expect(
        "js_host_cpu_free_millicores",
        &[
            "js_host_cpu_free_millicores{host=\"host-a\"} 4500",
            "js_host_cpu_free_millicores{host=\"host-b\"} 7900",
            "js_host_cpu_free_millicores{host=\"host-c\"} 0",
        ],
    );
    expect(
        "js_host_memory_booked_bytes",
        &[
            "js_host_memory_booked_bytes{host=\"host-a\"} 6442450944",
            "js_host_memory_booked_bytes{host=\"host-b\"} 1073741824",
            "js_host_memory_booked_bytes{host=\"host-c\"} 1073741824",
        ],
    );
    expect(
        "js_host_cpu_booked_flat_millicores",
        &[
            "js_host_cpu_booked_flat_millicores{host=\"host-a\"} 9000",
            "js_host_cpu_booked_flat_millicores{host=\"host-b\"} 100",
            "js_host_cpu_booked_flat_millicores{host=\"host-c\"} 0",
        ],
    );
    expect(
        "js_host_memory_booked_flat_bytes",
        &[
            "js_host_memory_booked_flat_bytes{host=\"host-a\"} 7516192768",
            "js_host_memory_booked_flat_bytes{host=\"host-b\"} 1073741824",
            "js_host_memory_booked_flat_bytes{host=\"host-c\"} 1073741824",
        ],
    );
    expect(
        "js_host_cpu_booked_max_millicores",
        &[
            "js_host_cpu_booked_max_millicores{host=\"host-a\"} 12250",
            "js_host_cpu_booked_max_millicores{host=\"host-c\"} 9000",
        ],
    );
    expect(
        "js_host_cpu_booked_max_offset_seconds",
        &[
            "js_host_cpu_booked_max_offset_seconds{host=\"host-a\"} 2.5",
            "js_host_cpu_booked_max_offset_seconds{host=\"host-c\"} 0",
        ],
    );
    expect(
        "js_host_memory_booked_max_bytes",
        &["js_host_memory_booked_max_bytes{host=\"host-a\"} 9663676416"],
    );
    expect(
        "js_host_memory_booked_max_offset_seconds",
        &["js_host_memory_booked_max_offset_seconds{host=\"host-a\"} 60"],
    );
}

/// Asserts the prediction families of a curve view that holds one host's records: `host-a`'s CPU at
/// 60 s by the `survivor` definition met two pairs, the readings 500 m above and 200 m below what
/// was predicted (signed sum 300, absolute sum 700), and its memory at 0 s by `ended0` one pair,
/// 2 GiB above. Every other cell of the host is written at 0 under its labels, in the order host,
/// resource, offset and definition, in three families with their types (a gauge for the signed
/// sum, counters for the rest); a host the view does not hold has no line. Catches a figure
/// written under another resource, offset or definition, a sign lost from the signed sum, and a
/// count written as the sum.
#[test]
fn the_prediction_records_are_written_by_host_resource_offset_and_definition() {
    let mut errors = HostErrors::default();
    let cpu_60 = (RecordResource::Cpu, 1, RecordDefinition::Survivor);
    errors.add(cpu_60, (1_500, 1_000));
    errors.add(cpu_60, (800, 1_000));
    let memory_0 = (RecordResource::Memory, 0, RecordDefinition::Ended0);
    errors.add(memory_0, (6 * GIB, 4 * GIB));
    let view = CurveView {
        predictions: BTreeMap::from([(HostId::new("host-a").unwrap(), errors)]),
        ..CurveView::default()
    };
    let text = render(&snapshot(Vec::new(), Some(view)), &Recorder::default());
    let labels = |resource: &str, offset: &str, definition: &str| {
        format!(
            "host=\"host-a\",resource=\"{resource}\",offset_seconds=\"{offset}\",definition=\"{definition}\""
        )
    };
    for (name, kind, set) in [
        (
            "js_host_sum_prediction_error_signed_sum",
            "gauge",
            ["300", "2147483648"],
        ),
        (
            "js_host_sum_prediction_error_abs_sum_total",
            "counter",
            ["700", "2147483648"],
        ),
        ("js_host_sum_predictions_total", "counter", ["2", "1"]),
    ] {
        assert!(text.contains(&format!("# TYPE {name} {kind}\n")), "{text}");
        let mut expected = Vec::new();
        for resource in ["cpu", "memory"] {
            for offset in ["0", "60", "300", "900"] {
                for definition in ["ended0", "survivor"] {
                    let shown = match (resource, offset, definition) {
                        ("cpu", "60", "survivor") => set[0],
                        ("memory", "0", "ended0") => set[1],
                        _ => "0",
                    };
                    let labels = labels(resource, offset, definition);
                    expected.push(format!("{name}{{{labels}}} {shown}"));
                }
            }
        }
        assert_eq!(lines_of(&text, name), expected, "{name}\n{text}");
    }
}

/// Asserts what a scrape reads as booked of a host from the placer's views: `host-a` holds two
/// jobs of 1500 m and 1 GiB (flat 3000 m and 2 GiB) on 8000 m and 16 GiB. With a CPU sum now of
/// 3500 m and a judged memory sum now of 6 GiB in the views, its booked is the sums (3500 m free
/// 4500 m; 6 GiB free 10 GiB), its flat bookings stay 3000 m and 2 GiB and its sums are kept
/// beside. With the CPU sum alone its memory is booked flat; with no view, or a host the views do
/// not name (`host-b`, one job), both are flat and no sum is kept. Catches booked read from the
/// flat bookings on a curve host, a memory sum read from a host the shadow does not judge, a
/// sum taken from another host, and a flat figure overwritten by a sum.
#[test]
fn a_hosts_booked_is_read_from_the_views_sum_now_and_the_allocations_stay_its_flat_bookings() {
    let rig = clocked_rig("metrics_bookings", true, JobLimits::default());
    let jobs = &rig.jobs;
    placed(jobs, "one", "host-a", spec(), BOOKED);
    placed(jobs, "two", "host-a", spec(), BOOKED);
    placed(jobs, "three", "host-b", spec(), BOOKED);
    let live = jobs.live_allocations().unwrap();
    let (a, b) = (
        HostId::new("host-a").unwrap(),
        HostId::new("host-b").unwrap(),
    );
    let sum = |now, max, max_offset_ms| SumView {
        now,
        max,
        max_offset_ms,
    };
    let cpu = sum(3_500, 5_000, 4_000);
    let memory = sum(6 * GIB, 7 * GIB, 8_000);
    let curves = CurveView {
        host_sums: BTreeMap::from([(a.clone(), cpu)]),
        ..CurveView::default()
    };
    let judged = |judged| HostMemoryShadow {
        judged,
        ..HostMemoryShadow::default()
    };
    let shadow = |a_judged| MemoryShadowView {
        hosts: BTreeMap::from([(a.clone(), judged(a_judged)), (b.clone(), judged(None))]),
        ..MemoryShadowView::default()
    };
    let whole = (8_000, 16 * GIB);

    let both = bookings(
        &a,
        whole,
        &live,
        (Some(&curves), Some(&shadow(Some(memory)))),
    );
    assert_eq!(both.cpu, Split::of(8_000, 3_500));
    assert_eq!(both.cpu.free, 4_500);
    assert_eq!(both.memory, Split::of(16 * GIB, 6 * GIB));
    assert_eq!(both.memory.free, 10 * GIB);
    assert_eq!((both.cpu_flat, both.memory_flat), (3_000, 2 * GIB));
    assert_eq!((both.cpu_sum, both.memory_sum), (Some(cpu), Some(memory)));

    let cpu_only = bookings(&a, whole, &live, (Some(&curves), Some(&shadow(None))));
    assert_eq!(cpu_only.cpu, Split::of(8_000, 3_500));
    assert_eq!(cpu_only.memory, Split::of(16 * GIB, 2 * GIB));
    assert_eq!((cpu_only.cpu_sum, cpu_only.memory_sum), (Some(cpu), None));

    let not_named = bookings(
        &b,
        whole,
        &live,
        (Some(&curves), Some(&shadow(Some(memory)))),
    );
    assert_eq!(not_named.cpu, Split::of(8_000, 1_500));
    assert_eq!(not_named.memory, Split::of(16 * GIB, GIB));
    assert_eq!((not_named.cpu_flat, not_named.memory_flat), (1_500, GIB));
    assert_eq!((not_named.cpu_sum, not_named.memory_sum), (None, None));

    let none = bookings(&a, whole, &live, (None, None));
    assert_eq!(none.cpu, Split::of(8_000, 3_000));
    assert_eq!(none.memory, Split::of(16 * GIB, 2 * GIB));
    assert_eq!((none.cpu_sum, none.memory_sum), (None, None));
}

/// Asserts `js_host_cpu_terms_millicores`: for each curve host in host order, a line for each
/// source a job is read from, in the order class, target, kind, flat, named, at 0 and 60 s ahead,
/// each with its own figure; a source no job is read from has no line, and a view with no host
/// writes the family's HELP and TYPE and no line. Catches a source or an offset left out, swapped
/// or given another's figure, and a host's figures written under another host.
#[test]
fn each_curve_hosts_cpu_terms_are_written_by_source_and_offset() {
    let terms = BTreeMap::from([
        (TermSource::Named, [2_000, 1_999]),
        (TermSource::Kind, [87_500, 87_499]),
        (TermSource::Class, [4_000, 1_000]),
        (TermSource::Target, [10_000, 6_000]),
        (TermSource::Flat, [3_000, 2_999]),
    ]);
    let lighter = BTreeMap::from([(TermSource::Kind, [5, 6])]);
    let view = CurveView {
        host_terms: BTreeMap::from([
            (HostId::new("host-b").unwrap(), lighter),
            (HostId::new("host-a").unwrap(), terms),
        ]),
        ..CurveView::default()
    };
    let seen = |curves| Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: Some(curves),
        telemetry: None,
        memory: None,
    };
    let text = render(&seen(view), &Recorder::default());
    let name = "js_host_cpu_terms_millicores";
    let line = |host: &str, source: &str, offset: u64, total: u64| {
        format!(
            "{name}{{host=\"{host}\",source=\"{source}\",offset_seconds=\"{offset}\"}} {total}\n"
        )
    };
    let mut expected = format!("# TYPE {name} gauge\n");
    for (source, now, ahead) in [
        ("class", 4_000, 1_000),
        ("target", 10_000, 6_000),
        ("kind", 87_500, 87_499),
        ("flat", 3_000, 2_999),
        ("named", 2_000, 1_999),
    ] {
        expected.push_str(&line("host-a", source, 0, now));
        expected.push_str(&line("host-a", source, 60, ahead));
    }
    expected.push_str(&line("host-b", "kind", 0, 5));
    expected.push_str(&line("host-b", "kind", 60, 6));
    assert!(text.contains(&expected), "{text}");
    let empty = render(&seen(CurveView::default()), &Recorder::default());
    assert!(empty.contains(&format!("# TYPE {name} gauge\n")), "{empty}");
    assert!(!empty.contains(&format!("{name}{{")), "{empty}");
}
