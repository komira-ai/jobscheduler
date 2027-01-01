//! What admission asks a host for a submitted job, walked key by key against what placement
//! asks: every capability the job records, each ruling out a host that does not report it,
//! at admission and at placement alike.

use js_sched::admission_ever::{Admission, HostState, HostView, Path, can_ever_serve};
use js_sched_placer::engine::jobs::job_capabilities;
use js_sched_placer::map;
use js_types::{Capabilities, HostId, Shape};

use super::*;

/// Jobs that between them record every kind of capability a job can ask a host for but an
/// accelerator's (a host's accelerator is its shape's, not a report key), a guest image's (the
/// VM tests walk it) and an ISA level's (placement reads a host's level from its
/// `cpu.features` alone, which a shape, one value per key, does not list, so no host of a
/// shape meets an `isaLevel` at placement, nor, asking as placement does, at admission): a
/// Linux job with the FUSE device, a provider's layer (so `layered-rootfs`, a
/// `mount-provider.<name>` and `exec=container`), a least OS version and an Xcode build; and a
/// native macOS job with Unix sockets and mounts.
fn asking_all() -> Vec<v1::JobSpec> {
    let linux = v1::JobSpec {
        constraints: Some(v1::Constraints {
            os: "linux".to_owned(),
            arch: "x86_64".to_owned(),
            os_version: "26".to_owned(),
            xcode: "16C5032a".to_owned(),
            fuse_device: true,
            ..v1::Constraints::default()
        }),
        layers: vec![provider_layer("cache", "base")],
        ..wire("linux")
    };
    let native = v1::JobSpec {
        constraints: Some(v1::Constraints {
            os: "macos".to_owned(),
            arch: "arm64".to_owned(),
            ..v1::Constraints::default()
        }),
        native: Some(v1::NativeOptions {
            unix_sockets: true,
            local_mounts: true,
        }),
        ..wire("native")
    };
    vec![linux, native]
}

/// A serving host of eight cores and 16 GiB that reports `facts`.
fn reporting(facts: &Capabilities) -> HostView {
    HostView {
        id: HostId::new("host-1").unwrap(),
        state: HostState::Serving,
        draining: false,
        total: Resources::new(8000, 16 << 30, 0, None).unwrap(),
        facts: facts.clone(),
    }
}

/// Asserts, for each job of [`asking_all`], that what admission asks a host for is the
/// placer's own reading of the job it records (`job_capabilities` of the recorded spec), that
/// it holds the keys the job asked for, and that a host reporting all of them is admitted and
/// matched by placement, while a host that reports all but one, for each key in turn, is
/// neither: refused by admission and matched by no placement. Catches a capability a job
/// records that admission does not ask for, which queues a job no host can ever run, and one
/// admission asks for that placement does not.
#[test]
fn admission_asks_a_host_for_every_capability_placement_asks() {
    let asked = [
        (
            "linux",
            &[
                "arch",
                "exec",
                "fuse-device",
                "layered-rootfs",
                "mount-provider.cache",
                "os",
                "os_version",
                "xcode",
            ][..],
        ),
        (
            "native",
            &["arch", "local-mounts", "os", "unix-sockets"][..],
        ),
    ];
    for (spec, (id, keys)) in asking_all().iter().zip(asked) {
        let valid = checked(spec).unwrap();
        let recorded = job_capabilities(&valid.spec);
        assert_eq!(valid.wanted.capabilities, recorded, "{id}");
        for key in keys {
            assert!(recorded.contains_key(*key), "{id}: {key}");
        }
        let needs = map::needs_of(&recorded, &valid.wanted.resources).unwrap();
        let judged = |facts: &Capabilities| {
            let shape = Shape::new(
                Resources::new(8000, 16 << 30, 0, None).unwrap(),
                facts.clone(),
            );
            let placed = map::host(&shape).is_ok_and(|(_, caps)| needs.matches(&caps));
            let admitted = can_ever_serve(&valid.wanted, &[reporting(facts)], &[]);
            (admitted, placed)
        };
        let admitted = Admission::Accept(Path::CapableHost);
        assert_eq!(judged(&recorded), (admitted, true), "{id}");
        for key in recorded.keys() {
            let mut lacking = recorded.clone();
            lacking.remove(key);
            assert_eq!(judged(&lacking), (Admission::Refuse, false), "{id}: {key}");
        }
    }
}
