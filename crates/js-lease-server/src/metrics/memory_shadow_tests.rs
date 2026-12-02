//! The memory shadow's families of `/metrics`: the placements by verdict, by the per-slot curve
//! and by the remaining maximum, and each host's projection and charge against its readings.

use std::collections::BTreeMap;

use js_sched_placer::curves::{HostMemoryShadow, MemoryShadowView};
use js_types::HostId;

use super::render::render;
use super::*;

/// Asserts the memory shadow's families of a scrape that read its view: the placements by
/// verdict (2, 3 and 1, so a swap shows), the milliseconds the sooner ones would have gained,
/// the placements the memory charge admitted and the shadow refused (7),
/// and for each host in host order its projected memory, its last reading (left out for a host
/// with none), its comparisons, and those too low and by how much; the same for the remaining
/// maximum (verdicts 5, 8 and 4, 9000 ms, the host's charge, checks, low and short); and that a scrape with no view writes none of them. Catches a verdict given another's count, a
/// reading written for a host that has none, and a family written while the shadow is off.
#[test]
fn a_memory_shadow_view_is_written_as_its_verdicts_and_each_hosts_projection() {
    let seen = HostMemoryShadow {
        projected_bytes: 3 << 30,
        measured_bytes: Some(5 << 30),
        checks: 4,
        too_low: 1,
        short_bytes: 1 << 30,
        remaining_bytes: Some(2 << 30),
        remaining_checks: 6,
        remaining_too_low: 2,
        remaining_short_bytes: 1 << 20,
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
        "# TYPE js_host_memory_remaining_max_checks_total counter\n\
            js_host_memory_remaining_max_checks_total{host=\"host-a\"} 6\n\
            js_host_memory_remaining_max_checks_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_remaining_max_low_total counter\n\
            js_host_memory_remaining_max_low_total{host=\"host-a\"} 2\n\
            js_host_memory_remaining_max_low_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_remaining_max_short_bytes_total counter\n\
            js_host_memory_remaining_max_short_bytes_total{host=\"host-a\"} 1048576\n\
            js_host_memory_remaining_max_short_bytes_total{host=\"host-b\"} 0\n",
    ];
    for part in wanted {
        assert!(text.contains(part), "{part}\n{text}");
    }
}
