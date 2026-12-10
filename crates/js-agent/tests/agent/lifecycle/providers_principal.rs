//! The principal class of a start (`JobStartSpec::principal`, which the server sets from the
//! client's `trusted`) as the providers of its sources are told it: in every `Prepare`, `Mount`
//! and `Release` of each source, and, after a restart, in the `Release` of a source whose run
//! the agent no longer holds, which the record of the run's sources carries.

use std::fs;

use js_agent::lifecycle::ProviderAnswer;
use js_agent_wire::{HeldState, JobStartSpec, PrincipalClass};

use super::fake_providers::{FakeProviders, WAIT_MS, mount, rig, tree, with_layer};
use super::per_job::{job_start, listing};
use super::{Harness, names};

/// Steps `h` six times and returns every event they gave, as `names` has them.
fn steps(h: &mut Harness) -> Vec<String> {
    (0..6).flat_map(|_| names(&h.life.step())).collect()
}

/// A start of `job_id` whose one layer is a source of the provider `tier`, from a client of
/// class `principal`.
fn of_class(job_id: &str, principal: Option<PrincipalClass>) -> JobStartSpec {
    JobStartSpec {
        vm_outputs: Vec::new(),
        principal,
        ..with_layer(job_id)
    }
}

/// Starts `job_id` from a client of class `principal`, the provider answering its source's
/// directory, and steps until the job runs.
fn run_of_class(
    h: &mut Harness,
    providers: &FakeProviders,
    job_id: &str,
    principal: Option<PrincipalClass>,
) {
    let path = tree(h, "ro", &format!("{job_id}-0"));
    providers.mounts_at("tier", job_id, 0, &path);
    h.apply(vec![job_start(of_class(job_id, principal))]);
    for _ in 0..4 {
        h.life.step();
    }
    assert_eq!(listing(h, job_id).state, HeldState::Running);
}

/// Asserts that a start whose client the server marked trusted, one whose client it marked
/// untrusted and one that named no class (a server from before the field) each have the class
/// they named (none for the last) in the one `Prepare`, the one `Mount` and the one `Release`
/// of their source, the release asked after the job ended. Catches a class dropped on the way
/// to a provider call, one that reaches `Prepare` but not `Mount` or `Release`, and an
/// unclassed start that is given a class.
#[test]
fn every_call_of_a_source_names_the_class_of_its_start() {
    let classes = [
        ("trusted", Some(PrincipalClass::Trusted)),
        ("untrusted", Some(PrincipalClass::Untrusted)),
        ("none", None),
    ];
    for (name, principal) in classes {
        let (mut h, providers) = rig(&format!("prov-class-{name}"), |_| {});
        run_of_class(&mut h, &providers, "j1", principal);
        h.fake.exit("j1", 0);
        steps(&mut h);
        for kind in ["prepare", "mount", "release"] {
            assert_eq!(providers.principals(kind), [principal], "{name}: {kind}");
        }
    }
}

/// Asserts that the record of a run's sources names the class of its start next to each source
/// (and nothing for a start that named none, so the file is what an agent from before the field
/// wrote), and that after a restart the sources of runs the agent no longer holds are released
/// with the class their record names: untrusted for the start that was untrusted, none for the
/// one that named none and for a record written before the field, trusted for one that names
/// it. Catches a release after a restart that names no class for a source that was prepared
/// with one, and a record that cannot be read once it has the field.
#[test]
fn a_release_after_a_restart_names_the_class_in_the_record() {
    let (mut h, providers) = rig("prov-class-record", |_| {});
    let down = ProviderAnswer::Unavailable("not ready".to_owned());
    for (job_id, principal) in [("j1", Some(PrincipalClass::Untrusted)), ("j2", None)] {
        providers.always("tier", &mount(job_id, 0), down.clone());
        h.apply(vec![job_start(of_class(job_id, principal))]);
    }
    let dir = h.dir.path("state/providers");
    assert_eq!(
        fs::read_to_string(dir.join("j1.json")).unwrap(),
        r#"{"attempt":1,"sources":[{"provider":"tier","index":0,"principal":"untrusted"}]}"#
    );
    assert_eq!(
        fs::read_to_string(dir.join("j2.json")).unwrap(),
        r#"{"attempt":2,"sources":[{"provider":"tier","index":0}]}"#
    );
    let trusted =
        r#"{"attempt":5,"sources":[{"provider":"tier","index":0,"principal":"trusted"}]}"#;
    fs::write(dir.join("j3.json"), trusted).unwrap();

    let adopted = h.restart().expect("the runtime lists its containers");
    assert!(names(&adopted).is_empty());
    h.life
        .attach_providers(Box::new(providers.clone()), WAIT_MS);
    assert_eq!(
        providers.sent("release"),
        [
            "provider release tier j1#0",
            "provider release tier j2#0",
            "provider release tier j3#0"
        ]
    );
    assert_eq!(
        providers.principals("release"),
        [
            Some(PrincipalClass::Untrusted),
            None,
            Some(PrincipalClass::Trusted)
        ]
    );
}
