//! The mount providers a host's agent reports down ([`OpenHost::providers_down`]): the walk keeps
//! a share job that names one of them off that host, and places there a job that names none of
//! them.

use std::collections::{BTreeMap, BTreeSet};

use js_caps::mount_provider_key;
use js_jobs::JobRecord;
use js_types::{HostId, Resources, Shape};

use super::OpenHost;
use crate::engine::rig::{Tables, at, candidate, engine_over, host};

/// Where a walk at 1 s over the open hosts `open` places a share job that names the providers
/// `names`, when `a` reports `down` down and `b` none (both hosts report `cache` and
/// `tierstore`): the host, or `None` with whether some open host could run it.
fn placed_naming(names: &[&str], down: &[&str], open: &[&str]) -> Result<HostId, bool> {
    let tables = Tables::new();
    let mut job: JobRecord = tables.share("provided");
    let caps = &mut job.spec.constraints.capabilities;
    for name in names {
        caps.insert(mount_provider_key(name), "true".to_owned());
    }
    let reporting = |name: &str| {
        let mut made = candidate(name, &[]);
        let mut caps = made.shape.capabilities().clone();
        for provider in ["cache", "tierstore"] {
            caps.insert(mount_provider_key(provider), "true".to_owned());
        }
        let resources = Resources::new(8000, 16 << 30, 0, None).unwrap();
        made.shape = Shape::new(resources, caps);
        made
    };
    let mut e = engine_over(&[reporting("a"), reporting("b")]);
    let down_on = |name: &str| -> BTreeSet<String> {
        let names = down.iter().filter(|_| name == "a");
        names.map(|provider| (*provider).to_owned()).collect()
    };
    let open: BTreeMap<HostId, OpenHost> = open
        .iter()
        .map(|name| {
            let offer = OpenHost {
                providers_down: down_on(name),
                ..OpenHost::default()
            };
            (host(name), offer)
        })
        .collect();
    let (decided, waiting) = e.walk_jobs(&[job], &open, at(1_000));
    match (decided.first(), waiting.first()) {
        (Some(placed), None) => Ok(placed.1.clone()),
        (None, Some((_, capable))) => Err(*capable),
        other => panic!("one job walked, one answer: {other:?}"),
    }
}

/// Catches a report of a provider down that the walk does not read, so every job that names it
/// is placed where its start fails `input-unavailable`. A job that names `tierstore` is not
/// placed on `a`, which reports it down: with `a` the only open host it waits as a job no open
/// host can run; with `b` open too it is placed on `b`. With a job of two providers, one of them
/// down is enough.
#[test]
fn a_job_naming_a_provider_down_on_a_host_is_placed_elsewhere() {
    assert_eq!(
        placed_naming(&["tierstore"], &["tierstore"], &["a"]),
        Err(false)
    );
    assert_eq!(
        placed_naming(&["tierstore"], &["tierstore"], &["a", "b"]),
        Ok(host("b"))
    );
    let both = ["cache", "tierstore"];
    assert_eq!(placed_naming(&both, &["tierstore"], &["a"]), Err(false));
}

/// Catches a report that closes the whole host, or that bars a job for a provider it does not
/// name. With `tierstore` down on `a`, the only open host, a job that names no provider and a
/// job that names only `cache` are placed on `a`, and so is a job naming `tierstore` once `a`
/// reports nothing down.
#[test]
fn a_provider_down_bars_only_the_jobs_that_name_it() {
    assert_eq!(placed_naming(&[], &["tierstore"], &["a"]), Ok(host("a")));
    assert_eq!(
        placed_naming(&["cache"], &["tierstore"], &["a"]),
        Ok(host("a"))
    );
    assert_eq!(placed_naming(&["tierstore"], &[], &["a"]), Ok(host("a")));
}
