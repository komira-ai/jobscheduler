//! A mount provider whose root is not mounted (`Lifecycle::providers_down`): a Mac's trees root,
//! beneath which every provider of the Mac serves (`Runtime::served_roots`), with no file system
//! on it (`Runtime::gone_roots`, which the fake answers as the test says). The provider is down,
//! with one line when that changes, and a start that names it fails `input-unavailable` at once;
//! once the root is mounted the next start is served, with no restart.

use js_agent::lifecycle::{Event, Finding};
use js_agent_wire::{HeldState, Outcome};

use super::Harness;
use super::fake_providers::{FakeProviders, WAIT_MS, bare, tree, with_layer, with_mount};
use super::per_job::{job_start, listing};

/// What the Mac's runtime says of a trees root with no file system on it.
const UNMOUNTED: &str = "not mounted";

/// The line of the provider `tier` going down while the root `ro` is not mounted.
fn down_line() -> String {
    format!(
        "the provider tier is down (the mount root ro: {UNMOUNTED}): each start that names it \
         fails input-unavailable until the root serves again"
    )
}

/// A harness whose runtime names `ro` as the root its providers serve beneath, with `gone`
/// its roots that cannot serve, given the provider `tier`; and the findings the attach gave.
fn attached(name: &str, gone: &[(&str, &str)]) -> (Harness, FakeProviders, Vec<Finding>) {
    let mut h = bare(name);
    h.fake.serves_beneath(&["ro"]);
    h.fake.roots_gone(gone);
    let providers = FakeProviders::new(&["tier"], &h.log);
    let events = h
        .life
        .attach_providers(Box::new(providers.clone()), WAIT_MS);
    (h, providers, agent_findings(events))
}

/// The findings among `events` that name no run.
fn agent_findings(events: Vec<Event>) -> Vec<Finding> {
    let found = events.into_iter().filter_map(|event| match event {
        Event::Finding(found) if found.run_id.is_none() => Some(found),
        _ => None,
    });
    found.collect()
}

/// The code and message of each of `found`.
fn said(found: &[Finding]) -> Vec<(&str, &str)> {
    let said = found
        .iter()
        .map(|found| (found.code, found.message.as_str()));
    said.collect()
}

/// The message of the finding of `code` of `job_id`.
fn finding(h: &Harness, job_id: &str, code: &str) -> String {
    let found = h.life.findings();
    let found = found
        .iter()
        .find(|finding| finding.run_id.as_deref() == Some(job_id) && finding.code == code);
    found.expect("the finding").message.clone()
}

/// Asserts that a provider whose root is not mounted when the providers are attached is down
/// from the first: one `provider-down` line naming the provider, the root and why, by exact
/// equality, and no second one at the steps after; and that a start that names it, by a layer
/// or by a mount, fails at its admission `input-unavailable` with that reason, with a
/// `start-failed` finding of the same text, nothing asked of the provider and no container
/// made. A start that names no provider is not held to it. Catches an agent that waits out
/// `--mount-provider-wait` for a tree that cannot be served, one that repeats the line at
/// every step, and one that refuses the jobs that need no provider.
#[test]
fn a_provider_whose_mount_is_absent_is_down_and_its_jobs_are_refused_not_ready() {
    let (mut h, providers, found) = attached("prov-unmounted", &[("ro", UNMOUNTED)]);
    let line = down_line();
    assert_eq!(said(&found), [("provider-down", line.as_str())]);
    assert_eq!(h.life.providers_down(), ["tier"]);
    for _ in 0..3 {
        assert!(agent_findings(h.life.step()).is_empty());
    }

    h.apply(vec![
        job_start(with_layer("j1")),
        job_start(with_mount("j2", js_agent_wire::MountMode::ReadOnly)),
    ]);
    let why = format!("the provider tier is down (the mount root ro: {UNMOUNTED})");
    for job in ["j1", "j2"] {
        let result = listing(&h, job).result.expect("a result");
        assert_eq!(result.outcome, Outcome::FailedToStart, "{job}");
        assert_eq!(
            result.detail,
            Some(format!("input-unavailable: {why}")),
            "{job}"
        );
        assert_eq!(finding(&h, job, "start-failed"), why, "{job}");
    }
    assert!(providers.sent("prepare").is_empty(), "nothing asked");
    assert!(h.fake.created().is_empty(), "no container made");

    h.apply(vec![job_start(super::per_job::start("j3"))]);
    for _ in 0..4 {
        h.life.step();
    }
    assert_eq!(
        listing(&h, "j3").state,
        HeldState::Running,
        "no provider named"
    );
}

/// Asserts that once the root of a provider that was down is mounted, the next step gives one
/// `provider-serves` line, by exact equality, the provider is no longer down, and the next
/// start that names it is asked of the provider and runs on the directory it answered, all
/// with no new attach or restart of the agent; and that the root going away again takes the
/// provider down again with one more `provider-down` line, so the start after that fails
/// `input-unavailable`. Catches a provider held down until the agent restarts, and an answer
/// of the root kept from the agent's start.
#[test]
fn a_provider_mount_that_appears_later_serves_the_next_start() {
    let (mut h, providers, found) = attached("prov-mounted-later", &[("ro", UNMOUNTED)]);
    assert_eq!(said(&found).len(), 1);
    h.apply(vec![job_start(with_layer("j1"))]);
    let failed = listing(&h, "j1").result.expect("a result");
    assert_eq!(failed.outcome, Outcome::FailedToStart);

    h.fake.roots_gone(&[]);
    let serves = agent_findings(h.life.step());
    assert_eq!(
        said(&serves),
        [(
            "provider-serves",
            "the provider tier serves again: its roots are there"
        )]
    );
    assert!(h.life.providers_down().is_empty());
    assert!(agent_findings(h.life.step()).is_empty(), "said once");

    let path = tree(&h, "ro", "j2-0");
    providers.mounts_at("tier", "j2", 0, &path);
    h.apply(vec![job_start(with_layer("j2"))]);
    for _ in 0..4 {
        h.life.step();
    }
    assert_eq!(listing(&h, "j2").state, HeldState::Running);
    assert_eq!(
        providers.sent("prepare"),
        ["provider prepare tier j2#0 k1 ReadOnly"]
    );

    h.fake.roots_gone(&[("ro", UNMOUNTED)]);
    let line = down_line();
    assert_eq!(
        said(&agent_findings(h.life.step())),
        [("provider-down", line.as_str())]
    );
    h.apply(vec![job_start(with_layer("j3"))]);
    let failed = listing(&h, "j3").result.expect("a result");
    assert_eq!(failed.outcome, Outcome::FailedToStart);
}

/// Asserts that a root that cannot serve takes down only the providers that serve beneath it:
/// with the runtime naming no root its providers serve beneath (a Linux agent, which learns no
/// root from the flags), a root gone takes no provider down and says nothing; and with `ro`
/// named, a gone root other than `ro` takes none down either. Catches a provider taken down by
/// a root it does not use.
#[test]
fn a_root_no_provider_serves_beneath_takes_no_provider_down() {
    let mut h = bare("prov-unmounted-none");
    h.fake.roots_gone(&[("ro", UNMOUNTED)]);
    let providers = FakeProviders::new(&["tier"], &h.log);
    let events = h.life.attach_providers(Box::new(providers), WAIT_MS);
    assert!(agent_findings(events).is_empty());
    assert!(h.life.providers_down().is_empty());

    let (h, _, found) = attached("prov-unmounted-other", &[("data", UNMOUNTED)]);
    assert!(found.is_empty());
    assert!(h.life.providers_down().is_empty());
}
