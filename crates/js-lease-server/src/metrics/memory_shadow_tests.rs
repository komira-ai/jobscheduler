//! The memory shadow's families of `/metrics`: the placements by verdict by the memory sum, and each
//! host's last reading and the largest total of its sum.

use std::collections::BTreeMap;

use js_sched_placer::curves::{HostMemoryShadow, MemoryShadowView};
use js_types::HostId;

use super::render::render;
use super::*;

/// Asserts the memory shadow's families of a scrape that read its view: the placements by
/// verdict by the memory sum (5, 8 and 4, so a swap shows), the milliseconds the sooner
/// ones would have gained (9000), and for each host in host order its last reading and the
/// largest total of its sum, each left out for a host with none, and whether the last walk refused
/// it every queued job for want of swap, 1 for `host-a` and 0 for `host-b` (the last family of the
/// scrape, so a host's line is asserted whole, not by the family after it); that the families of the
/// deleted per-slot projection (its verdicts, its gain, the placements the memory sum admitted and
/// it refused, each host's projection and its checks against the readings) and the remaining
/// maximum's reading checks are not written; and that a scrape with no view writes none
/// of them. Catches a verdict given another's count, a reading or charge written for a host that
/// has none, a host refused for want of swap written as 0 or one not refused as 1, a family of the deleted projection still written, and a family written while the
/// shadow is off.
#[test]
fn a_memory_shadow_view_is_written_as_its_verdicts_and_each_hosts_reading_and_charge() {
    let seen = HostMemoryShadow {
        measured_bytes: Some(5 << 30),
        remaining_bytes: Some(2 << 30),
        judged: None,
        no_swap: true,
    };
    let view = MemoryShadowView {
        remaining_same: 5,
        remaining_sooner: 8,
        remaining_later: 4,
        remaining_sooner_ms: 9_000,
        hosts: BTreeMap::from([
            (HostId::new("host-b").unwrap(), HostMemoryShadow::default()),
            (HostId::new("host-a").unwrap(), seen),
        ]),
    };
    let none = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let text = render(&none, &Recorder::default());
    assert!(!text.contains("js_host_memory_measured_bytes"), "{text}");
    assert!(!text.contains("js_memory_remaining_max"), "{text}");
    assert!(!text.contains("js_host_memory_remaining_max"), "{text}");
    assert!(!text.contains("js_host_memory_no_swap"), "{text}");
    let seen = super::render::Snapshot {
        memory: Some(view),
        ..none
    };
    let text = render(&seen, &Recorder::default());
    let wanted = [
        "# TYPE js_memory_remaining_max_placements_total counter\n\
            js_memory_remaining_max_placements_total{verdict=\"same\"} 5\n\
            js_memory_remaining_max_placements_total{verdict=\"sooner\"} 8\n\
            js_memory_remaining_max_placements_total{verdict=\"later\"} 4\n",
        "# TYPE js_memory_remaining_max_sooner_milliseconds_total counter\n\
            js_memory_remaining_max_sooner_milliseconds_total 9000\n",
        "# TYPE js_host_memory_measured_bytes gauge\n\
            js_host_memory_measured_bytes{host=\"host-a\"} 5368709120\n# HELP",
        "# TYPE js_host_memory_remaining_max_bytes gauge\n\
            js_host_memory_remaining_max_bytes{host=\"host-a\"} 2147483648\n# HELP",
        "# TYPE js_host_memory_no_swap gauge\n\
            js_host_memory_no_swap{host=\"host-a\"} 1\n\
            js_host_memory_no_swap{host=\"host-b\"} 0\n",
    ];
    for part in wanted {
        assert!(text.contains(part), "{part}\n{text}");
    }
    for none in [
        "js_host_memory_measured_bytes{host=\"host-b\"}",
        "js_host_memory_remaining_max_bytes{host=\"host-b\"}",
    ] {
        assert!(!text.contains(none), "{none}\n{text}");
    }
    for gone in [
        "js_memory_curve_placements_total",
        "js_memory_curve_sooner_milliseconds_total",
        "js_memory_curve_on_admitted_shadow_refused_total",
        "js_host_memory_projected_bytes",
        "js_host_memory_projection_checks_total",
        "js_host_memory_projection_low_total",
        "js_host_memory_projection_short_bytes_total",
        "js_host_memory_remaining_max_checks_total",
        "js_host_memory_remaining_max_low_total",
        "js_host_memory_remaining_max_short_bytes_total",
        "js_host_memory_held",
        "js_job_memory_held",
    ] {
        assert!(!text.contains(gone), "{gone}\n{text}");
    }
}
