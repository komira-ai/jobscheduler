//! A provider that restarted while a start waited on it (`providing`): it lost every source
//! it held, as tierstore does at each of its releases, and answers their `Mount` "the source
//! is not prepared here" (`UNAVAILABLE`). The start asks it from the start again: after a
//! `Mount` answered unavailable, the source's next ask (once its wait is over, `pace`) sends
//! its `Prepare` again, and the `Mount` follows once that is taken. The providers here keep
//! the sources they take and lose them when the test restarts them (`fake_providers`); the
//! agent's own restart is `providers_restart`'s.
//!
//! A provider that follows the provider contract to the letter answers the `Mount` of a source
//! it does not hold as prepared `FAILED_PRECONDITION` instead: the first such answer of a
//! source is asked from the start the same way, and only the next fails the start
//! `provider-failed`.

use std::collections::{BTreeMap, BTreeSet};

use js_agent::lifecycle::{Event, ProviderAnswer};
use js_agent_wire::{HeldState, JobMount, JobStartSpec, Layer, MountMode, MountSource, Outcome};

use super::fake_providers::{
    FakeProviders, WAIT_MS, bare, mount, not_prepared, prepare, provided_mount, rig, tree,
    with_layer, with_layer_and_mount,
};
use super::per_job::{job_start, listing};
use super::{Harness, names};

/// The step period of the tests that step on the clock, in milliseconds.
const TICK_MS: u64 = 100;

/// Steps `h` four times and returns every event they gave, as `names` has them.
fn steps(h: &mut Harness) -> Vec<String> {
    (0..4).flat_map(|_| names(&h.life.step())).collect()
}

/// Steps `h` every [`TICK_MS`] for `ms` milliseconds.
fn tick_for(h: &mut Harness, ms: u64) {
    for _ in 0..ms / TICK_MS {
        h.clock.advance(TICK_MS);
        h.life.step();
    }
}

/// The `Prepare` and `Mount` calls the providers were sent, in order.
fn asked(h: &Harness) -> Vec<String> {
    h.log
        .borrow()
        .iter()
        .filter(|line| line.starts_with("provider prepare ") || line.starts_with("provider mount "))
        .cloned()
        .collect()
}

/// The message of the last finding of `code` of `job_id`.
fn finding(h: &Harness, job_id: &str, code: &str) -> String {
    let found = h.life.findings();
    let found = found
        .iter()
        .rev()
        .find(|finding| finding.run_id.as_deref() == Some(job_id) && finding.code == code);
    found.expect("the finding").message.clone()
}

/// The `Prepare` of the source of `j1`, a start of `with_layer`.
fn prepare_j1() -> js_agent::lifecycle::ProviderCall {
    prepare("j1", 0, "k1", MountMode::ReadOnly)
}

/// What a provider that is down answers.
fn down() -> ProviderAnswer {
    ProviderAnswer::Unavailable("socket missing".to_owned())
}

/// The `Prepare` the start of `with_layer` sends for its source, as logged.
const PREPARE: &str = "provider prepare tier j1#0 k1 ReadOnly";

/// The `Mount` of that source, as logged.
const MOUNT: &str = "provider mount tier j1#0";

/// A rig whose provider keeps the sources it takes, has taken the source of `j1` (a start of
/// `with_layer`, admitted at 0 on the test's clock) with its first `Mount` still out, and
/// then restarts: it has lost the source, and answers the directory `t1` of the root `ro`
/// once the source is taken again. The first step is taken: the `Mount` is answered "the
/// source is not prepared here", and the message of the `provider-backoff` line that step
/// gave is returned too.
fn restarted(name: &str) -> (Harness, FakeProviders, String) {
    restarted_answering(name, not_prepared())
}

/// [`restarted`], the provider answering a `Mount` of a source it lost `lost`.
fn restarted_answering(name: &str, lost: ProviderAnswer) -> (Harness, FakeProviders, String) {
    let (mut h, providers) = rig(name, |providers| {
        providers.keep_sources();
        providers.answer_lost(lost);
    });
    providers.then("tier", &mount("j1", 0), ProviderAnswer::Pending);
    providers.mounts_at("tier", "j1", 0, &tree(&h, "ro", "t1"));
    h.apply(vec![job_start(with_layer("j1"))]);
    assert_eq!(asked(&h), [PREPARE, MOUNT]);
    providers.restart();
    let events = h.life.step();
    assert_eq!(names(&events), ["finding j1 provider-backoff"]);
    let line = events
        .into_iter()
        .find_map(|event| match event {
            Event::Finding(found) => Some(found.message),
            _ => None,
        })
        .expect("the backoff line");
    (h, providers, line)
}

/// Asserts that a start whose provider restarted between the source's `Prepare` and its
/// `Mount` (the `Mount` still out, then answered "the source is not prepared here") says so
/// in its `provider-backoff` line, sends the source's `Prepare` again once the first wait is
/// over (1 s at most) and the `Mount` right after it, and runs on the directory the provider
/// then answers, 1 s after its admission. Catches a source never asked from the start again
/// after its provider lost it, which waits out `--mount-provider-wait` and fails
/// `input-unavailable` asking only `Mount`.
#[test]
fn a_provider_that_restarted_between_prepare_and_mount_is_asked_to_prepare_again() {
    let (mut h, _providers, line) = restarted("lost-mid");
    assert!(
        line.starts_with(
            "the provider tier did not serve the Mount of source 0 (1 in a row): the source is \
             not prepared here; asked again in "
        ),
        "{line}"
    );
    assert_eq!(
        asked(&h),
        [PREPARE, MOUNT],
        "nothing before the wait is over"
    );
    assert_eq!(listing(&h, "j1").state, HeldState::Starting);
    h.clock.advance(1_000);
    assert_eq!(steps(&mut h), ["started j1"]);
    assert_eq!(asked(&h), [PREPARE, MOUNT, PREPARE, MOUNT]);
    let looked_up = h.fake.looked_up("j1").expect("looked up");
    assert_eq!(
        looked_up.layers,
        [Layer::HostPath {
            path: tree(&h, "ro", "t1")
        }]
    );
    assert_eq!(listing(&h, "j1").state, HeldState::Running);
}

/// Asserts that a provider still down after its restart (two `Prepare`s answered
/// unavailable, "socket missing") is sent `Prepare` again after each wait and no `Mount`
/// until it takes the source again, the waits growing (two `Prepare`s in the first 3 s, the
/// third later), and that the start then runs well within its wait. Catches a `Mount` sent to
/// a provider that has not taken the source back, which can only answer "not prepared here",
/// and a source given up after a `Prepare` sent again failed.
#[test]
fn a_provider_still_down_after_its_restart_is_asked_to_prepare_until_it_takes_the_source() {
    let (mut h, providers, _) = restarted("lost-down");
    providers.then("tier", &prepare_j1(), down());
    providers.then("tier", &prepare_j1(), down());
    tick_for(&mut h, 3_000);
    assert_eq!(
        asked(&h),
        [PREPARE, MOUNT, PREPARE, PREPARE],
        "no Mount while the Prepare is not taken"
    );
    assert_eq!(listing(&h, "j1").state, HeldState::Starting);
    tick_for(&mut h, 5_000);
    assert_eq!(
        asked(&h),
        [PREPARE, MOUNT, PREPARE, PREPARE, PREPARE, MOUNT]
    );
    assert_eq!(listing(&h, "j1").state, HeldState::Running);
}

/// Asserts that a provider that restarted and never takes the source again fails the start
/// `input-unavailable: provider-wait` once `--mount-provider-wait` has passed since its admission and not a
/// moment before, naming the last reason it gave (its `Prepare`'s), and that the source is
/// released. Catches a start held for ever by a provider that came back without the source,
/// and a failure that names the old `Mount` answer and not why the source is not taken.
#[test]
fn a_provider_that_never_takes_the_source_back_fails_the_start_at_the_wait() {
    let (mut h, providers, _) = restarted("lost-never");
    providers.always("tier", &prepare_j1(), down());
    tick_for(&mut h, WAIT_MS - TICK_MS);
    assert_eq!(listing(&h, "j1").state, HeldState::Starting);
    assert_eq!(
        providers.sent("mount").len(),
        1,
        "no Mount after the restart"
    );
    tick_for(&mut h, TICK_MS);
    let result = listing(&h, "j1").result.expect("a result");
    assert_eq!(result.outcome, Outcome::FailedToStart);
    assert_eq!(
        result.detail.as_deref(),
        Some("input-unavailable: provider-wait: socket missing")
    );
    assert_eq!(
        finding(&h, "j1", "start-failed"),
        "the provider tier did not mount source 0 within 30 s: socket missing"
    );
    assert_eq!(providers.sent("release"), ["provider release tier j1#0"]);
}

/// Asserts that a provider that restarted and then refuses the source's `Prepare` fails the
/// start `provider-refused` at the step that sends it, with its reason, and releases the
/// source. Catches a refusal of the `Prepare` sent again that is waited out as if the
/// provider were down.
#[test]
fn a_prepare_refused_after_the_restart_fails_the_start_provider_refused() {
    let (mut h, providers, _) = restarted("lost-refused");
    let refused = ProviderAnswer::Refused("no such tree".to_owned());
    providers.always("tier", &prepare_j1(), refused);
    h.clock.advance(1_000);
    h.life.step();
    let result = listing(&h, "j1").result.expect("a result");
    assert_eq!(result.outcome, Outcome::FailedToStart);
    assert_eq!(
        result.detail.as_deref(),
        Some("provider-refused: no such tree")
    );
    assert_eq!(
        finding(&h, "j1", "start-failed"),
        "the provider tier refused source 0: no such tree"
    );
    steps(&mut h);
    assert_eq!(providers.sent("release"), ["provider release tier j1#0"]);
    assert!(h.fake.created().is_empty());
}

/// Asserts that a step whose `Mount` is still out sends nothing, that a `Mount` answered with
/// no directory is asked again after its wait with no `Prepare`, and that a `Mount` answered
/// unavailable by a provider that did not restart ("not ready": it still holds the source)
/// has the next ask send the source's `Prepare` too, which it takes as before, and that the
/// start runs on the `Mount` after it. Catches a `Prepare` sent again while the `Mount` is
/// out, or for an answer that does not say the source may be lost.
#[test]
fn only_a_mount_answered_unavailable_is_followed_by_a_prepare() {
    let (mut h, providers) = rig("lost-not-ready", FakeProviders::keep_sources);
    let asked_mount = mount("j1", 0);
    providers.then("tier", &asked_mount, ProviderAnswer::Pending);
    providers.then("tier", &asked_mount, ProviderAnswer::Pending);
    providers.then("tier", &asked_mount, ProviderAnswer::Done(None));
    let not_ready = ProviderAnswer::Unavailable("not ready".to_owned());
    providers.then("tier", &asked_mount, not_ready);
    providers.mounts_at("tier", "j1", 0, &tree(&h, "ro", "t1"));
    h.apply(vec![job_start(with_layer("j1"))]);
    h.life.step();
    assert_eq!(asked(&h), [PREPARE, MOUNT], "a Mount out: nothing sent");
    h.life.step();
    assert_eq!(asked(&h), [PREPARE, MOUNT], "no directory: no Prepare");
    h.clock.advance(1_000);
    h.life.step();
    assert_eq!(
        asked(&h),
        [PREPARE, MOUNT, MOUNT],
        "no directory: the Mount alone again"
    );
    h.clock.advance(2_000);
    assert_eq!(steps(&mut h), ["started j1"]);
    assert_eq!(asked(&h), [PREPARE, MOUNT, MOUNT, PREPARE, MOUNT]);
}

/// What a provider that follows the contract answers a `Mount` of a source it does not hold as
/// prepared: `FAILED_PRECONDITION`, which the agent's client hands over as failed.
fn not_held() -> ProviderAnswer {
    ProviderAnswer::Failed("the source was not prepared".to_owned())
}

/// Asserts that a provider that restarted between the source's `Prepare` and its `Mount` and
/// answers the `Mount` of the source it lost `FAILED_PRECONDITION` (as the provider contract
/// names a source it does not hold as prepared) does not fail the start: the step says so in a
/// `provider-backoff` line, the source's `Prepare` is sent again once the first wait is over
/// and the `Mount` right after it, and the job runs on the directory the provider then
/// answers. Catches a start failed `provider-failed` at the restart, which a rollout of the
/// provider makes of every start between `Prepare` and `Mount` on every host at once.
#[test]
fn a_lost_source_answered_failed_precondition_is_asked_to_prepare_again() {
    let (mut h, _providers, line) = restarted_answering("lost-failed", not_held());
    assert!(
        line.starts_with(
            "the provider tier did not serve the Mount of source 0 (1 in a row): the source was \
             not prepared; asked again in "
        ),
        "{line}"
    );
    assert_eq!(listing(&h, "j1").state, HeldState::Starting);
    assert_eq!(
        asked(&h),
        [PREPARE, MOUNT],
        "nothing before the wait is over"
    );
    h.clock.advance(1_000);
    assert_eq!(steps(&mut h), ["started j1"]);
    assert_eq!(asked(&h), [PREPARE, MOUNT, PREPARE, MOUNT]);
    assert_eq!(listing(&h, "j1").state, HeldState::Running);
}

/// Asserts that a source is asked from the start after a `FAILED_PRECONDITION` `Mount` once
/// per start: its `Mount` answered `FAILED_PRECONDITION`, then (after the `Prepare` sent
/// again) unavailable, then (after the next `Prepare`) `FAILED_PRECONDITION` again fails the
/// start `provider-failed` with the provider's reason at that step, the source is released,
/// and no container is made. Catches a bound that an unavailable answer in between sets back,
/// which would ask a provider that will never serve the source until the wait runs out.
#[test]
fn a_second_failed_precondition_mount_fails_the_start_whatever_came_between() {
    let (mut h, providers) = rig("lost-failed-twice", |_| {});
    let asked_mount = mount("j1", 0);
    providers.then("tier", &asked_mount, not_held());
    let not_ready = ProviderAnswer::Unavailable("not ready".to_owned());
    providers.then("tier", &asked_mount, not_ready);
    providers.always("tier", &asked_mount, not_held());
    h.apply(vec![job_start(with_layer("j1"))]);
    h.clock.advance(1_000);
    h.life.step();
    assert_eq!(asked(&h), [PREPARE, MOUNT, PREPARE, MOUNT]);
    assert_eq!(
        listing(&h, "j1").state,
        HeldState::Starting,
        "unavailable waits"
    );
    h.clock.advance(2_000);
    h.life.step();
    assert_eq!(asked(&h), [PREPARE, MOUNT, PREPARE, MOUNT, PREPARE, MOUNT]);
    let result = listing(&h, "j1").result.expect("a result");
    assert_eq!(result.outcome, Outcome::FailedToStart);
    assert_eq!(
        result.detail.as_deref(),
        Some("provider-failed: the source was not prepared")
    );
    assert_eq!(
        finding(&h, "j1", "start-failed"),
        "the provider tier cannot serve source 0 now: the source was not prepared"
    );
    steps(&mut h);
    assert_eq!(providers.sent("release"), ["provider release tier j1#0"]);
    assert!(h.fake.created().is_empty());
}

/// A start of `job_id` whose layer is `k1` of the provider `tier` (source 0) and which mounts
/// `k3` of the provider `cas` read-only at `/opt/data` (source 1).
fn with_layer_and_cas_mount(job_id: &str) -> JobStartSpec {
    let on_cas = JobMount {
        source: MountSource::Provider {
            provider: "cas".to_owned(),
            reference: "k3".to_owned(),
        },
        ..provided_mount("k3", "/opt/data", MountMode::ReadOnly)
    };
    JobStartSpec {
        vm_outputs: Vec::new(),
        mounts: vec![on_cas],
        ..with_layer(job_id)
    }
}

/// The source a provider call's log line names, as `<provider> <run>#<index>`.
fn source_of(line: &str) -> String {
    line.split(' ')
        .skip(2)
        .take(2)
        .collect::<Vec<_>>()
        .join(" ")
}

/// Asserts that two providers that restart together while three starts wait on them (five
/// sources: two of `tier` for `j1`, one of `tier` and one of `cas` for `j2`, one of `tier`
/// for `j3`, every first `Mount` still out) lose no start: the step after the restart gives
/// one `provider-backoff` line for each start, every source then sends its `Prepare` and
/// `Mount` again once (no source more than twice each, none forgotten), every call of a
/// source names the attempt its first `Prepare` named, the three starts have three attempts,
/// and every job runs within 4 s of the restart, whichever provider each source is on (the
/// unavailable answers shut the gate of `tier`, so its starts go one at a time, a turn
/// apart, until it has served a run of `Mount`s). The
/// providers are answered as tierstore answers ("the source is not prepared here") in one
/// pass and as the contract has it (`FAILED_PRECONDITION`) in the other. Catches a restart
/// that fails or forgets a start when several wait at once, a source of a second provider or
/// a second source of a start left out, and a `Prepare` sent again under another attempt than
/// the source's, which a provider that reads attempts takes for another start.
#[test]
fn a_restart_under_several_starts_and_providers_loses_no_start() {
    for (n, lost) in [not_prepared(), not_held()].into_iter().enumerate() {
        let mut h = bare(&format!("lost-many-{n}"));
        let providers = FakeProviders::new(&["cas", "tier"], &h.log);
        providers.keep_sources();
        providers.answer_lost(lost);
        let sources = [
            ("tier", "j1", 0),
            ("tier", "j1", 1),
            ("tier", "j2", 0),
            ("cas", "j2", 1),
            ("tier", "j3", 0),
        ];
        for (provider, run, index) in sources {
            providers.then(provider, &mount(run, index), ProviderAnswer::Pending);
            let path = tree(&h, "ro", &format!("{run}-{index}"));
            providers.mounts_at(provider, run, index, &path);
        }
        h.life
            .attach_providers(Box::new(providers.clone()), WAIT_MS);
        h.apply(vec![
            job_start(with_layer_and_mount("j1")),
            job_start(with_layer_and_cas_mount("j2")),
            job_start(with_layer("j3")),
        ]);
        assert_eq!(
            providers.sent("mount").len(),
            5,
            "{n}: every first Mount out"
        );
        providers.restart();
        let backoffs: BTreeSet<String> = names(&h.life.step()).into_iter().collect();
        let want: BTreeSet<String> = ["j1", "j2", "j3"]
            .map(|run| format!("finding {run} provider-backoff"))
            .into();
        assert_eq!(backoffs, want, "{n}");
        h.clock.advance(1_000);
        for _ in 0..30 {
            h.life.step();
            h.clock.advance(100);
        }
        for run in ["j1", "j2", "j3"] {
            assert_eq!(listing(&h, run).state, HeldState::Running, "{n}: {run}");
        }
        let mut calls: BTreeMap<String, (usize, usize, BTreeSet<u64>)> = BTreeMap::new();
        for (kind, line, attempts) in ["prepare", "mount"].into_iter().flat_map(|kind| {
            providers
                .attempts(kind)
                .into_iter()
                .map(move |(line, attempts)| (kind, line, attempts))
        }) {
            let entry = calls.entry(source_of(&line)).or_default();
            match kind {
                "prepare" => entry.0 += 1,
                _ => entry.1 += 1,
            }
            entry.2.extend(attempts);
        }
        let named: Vec<String> = sources
            .iter()
            .map(|(provider, run, index)| format!("{provider} {run}#{index}"))
            .collect();
        assert_eq!(
            calls.keys().cloned().collect::<BTreeSet<_>>(),
            named.iter().cloned().collect::<BTreeSet<_>>(),
            "{n}"
        );
        let mut by_run: BTreeMap<String, u64> = BTreeMap::new();
        for (source, (prepares, mounts, attempts)) in &calls {
            assert_eq!((*prepares, *mounts), (2, 2), "{n}: {source}");
            assert_eq!(attempts.len(), 1, "{n}: {source} named {attempts:?}");
            let attempt = *attempts.first().expect("an attempt");
            let run = source.split(['#', ' ']).nth(1).expect("a run").to_owned();
            assert_eq!(
                *by_run.entry(run).or_insert(attempt),
                attempt,
                "{n}: {source}"
            );
        }
        let distinct: BTreeSet<u64> = by_run.values().copied().collect();
        assert_eq!(distinct.len(), 3, "{n}: {by_run:?}");
    }
}
