//! The principal class of a start in the calls the client sends (`Source.principal_class`): the
//! `Prepare`, the `Mount` the client sends itself after it, and the `Release` each carry the
//! class their call names, and a call that names none sends none (an agent from before the
//! field).

use js_agent::lifecycle::{ProviderAnswer, ProviderCall};
use js_agent_wire::{MountMode, PrincipalClass};
use js_proto::provider::v1 as pb;
use js_testkit::mount_provider::{Seen, mount_path};

use super::{ATTEMPT, HOST, NAME, mount, rig, settle, source, taken};

/// The source of run `js.r1`, index 0, with the class number `class`.
fn classed(class: i32) -> Option<pb::Source> {
    source("js.r1", 0).map(|source| pb::Source {
        principal_class: class,
        ..source
    })
}

/// Asserts that a `Prepare` of a source from a trusted client, the `Mount` that follows it
/// (which the client sends itself and so names the class of the `Prepare`) and the `Release`
/// of the source reach the provider with the class 1, from an untrusted client with 2, and
/// from a start that named none with 0 (not given), each answered as usual. Catches a class
/// that the wire drops, one that the client's own `Mount` loses, a class on one call of the
/// three only, and trusted and untrusted swapped.
#[test]
fn a_source_names_the_class_of_its_start_in_prepare_mount_and_release() {
    let classes = [
        ("trusted", Some(PrincipalClass::Trusted), 1),
        ("untrusted", Some(PrincipalClass::Untrusted), 2),
        ("none", None, 0),
    ];
    for (name, principal, number) in classes {
        let mut rig = rig(&format!("pc-class-{name}"));
        let prepare = ProviderCall::Prepare {
            run_id: "r1".to_owned(),
            attempt: ATTEMPT,
            index: 0,
            reference: "k".to_owned(),
            mode: MountMode::ReadOnly,
            principal,
        };
        assert_eq!(
            settle(&mut rig.client, NAME, &prepare),
            ProviderAnswer::Done(None)
        );
        assert_eq!(
            taken(&mut rig.client, NAME, &mount("r1", 0)),
            ProviderAnswer::Done(Some(mount_path(HOST, "js.r1", 0)))
        );
        let release = ProviderCall::Release {
            run_id: "r1".to_owned(),
            attempt: ATTEMPT,
            index: 0,
            principal,
        };
        assert_eq!(
            settle(&mut rig.client, NAME, &release),
            ProviderAnswer::Done(None)
        );
        assert_eq!(
            rig.fake.requests(),
            vec![
                Seen::Prepare(pb::PrepareRequest {
                    source: classed(number),
                    r#ref: "k".to_owned(),
                    mode: pb::MountMode::ReadOnly as i32,
                }),
                Seen::Mount(pb::MountRequest {
                    source: classed(number),
                }),
                Seen::Release(pb::ReleaseRequest {
                    source: classed(number),
                }),
            ],
            "{name}"
        );
    }
}
