//! A mount provider down (`Lifecycle::providers_down`): a mount root beneath which the provider
//! answered a directory has gone (`Runtime::gone_roots`, which the fake answers as the test
//! says), so the heartbeats name the provider and the server places no job that names it here.

use js_agent::lifecycle::{Event, Finding};

use super::fake_providers::{rig, run_one};

const ENOTCONN: &str = "Transport endpoint is not connected (os error 107)";

/// Steps `h` once and returns the findings it gave of `code`, each as its run and message.
fn found(h: &mut super::Harness, code: &str) -> Vec<(Option<String>, String)> {
    let events = h.life.step();
    let findings = events.into_iter().filter_map(|event| match event {
        Event::Finding(Finding {
            run_id,
            code: of,
            message,
        }) if of == code => Some((run_id, message)),
        _ => None,
    });
    findings.collect()
}

/// Asserts the life of a provider down: once `tier` has answered a directory beneath the root
/// `ro`, `ro` gone takes it down with one `provider-down` finding naming the root and what it
/// answered; a later step with `ro` still gone gives no second finding; another root gone, of
/// none of its directories, ends it with one `provider-serves` finding; `ro` gone again takes
/// it down again. Catches a dead mount that never reaches the heartbeat, a provider that is
/// never reported serving again, and a finding repeated at every step.
#[test]
fn a_provider_is_down_while_a_root_of_its_directories_has_gone() {
    let (mut h, providers) = rig("prov-down", |_| {});
    run_one(&mut h, &providers, "j1");
    assert!(h.life.providers_down().is_empty());
    h.fake.roots_gone(&[("ro", ENOTCONN)]);
    let message = format!(
        "the provider tier is down (the mount root ro: {ENOTCONN}): the heartbeats name it, and \
         no job that names it is placed here until a probe of the root answers"
    );
    assert_eq!(found(&mut h, "provider-down"), [(None, message)]);
    assert_eq!(h.life.providers_down(), ["tier"]);
    assert!(found(&mut h, "provider-down").is_empty());
    assert_eq!(h.life.providers_down(), ["tier"]);
    h.fake.roots_gone(&[("data", ENOTCONN)]);
    let serves = "the provider tier serves again: its roots answer".to_owned();
    assert_eq!(found(&mut h, "provider-serves"), [(None, serves)]);
    assert!(h.life.providers_down().is_empty());
    assert!(found(&mut h, "provider-serves").is_empty());
    h.fake.roots_gone(&[
        ("data", ENOTCONN),
        ("ro", "Input/output error (os error 5)"),
    ]);
    assert_eq!(found(&mut h, "provider-down").len(), 1);
    assert_eq!(h.life.providers_down(), ["tier"]);
}

/// Asserts that a provider that has answered no directory is never down, whatever root has
/// gone: the agent cannot tell which root serves it. Catches a provider taken down by a root
/// it does not use.
#[test]
fn a_provider_that_answered_no_directory_is_not_down() {
    let (mut h, _) = rig("prov-down-none", |_| {});
    h.fake.roots_gone(&[("ro", ENOTCONN), ("data", ENOTCONN)]);
    assert!(found(&mut h, "provider-down").is_empty());
    assert!(h.life.providers_down().is_empty());
}
