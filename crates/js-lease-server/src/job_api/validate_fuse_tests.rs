//! The checks of a job that asks for the FUSE device alone (`constraints.fuseDevice`): kept
//! apart from `validate_tests.rs`, which is near its line limit, over the same helpers.

use super::*;

/// A case of a constraint change: its name and what it sets.
type Case = (&'static str, fn(&mut v1::Constraints));

/// Asserts that a job that asks for the FUSE device alone records `fuse-device=true` among its
/// capabilities (where placement reads it, so the job goes only to a host that reports the
/// key) and nothing else of its constraints changes, and that a job that does not ask records
/// no such key. Catches the request dropped on the way to the tables, which would place the
/// job on a host without the device and start it without `fuse_device`, and a key recorded
/// for every job.
#[test]
fn fuse_device_is_recorded_as_its_capability_and_false_records_nothing() {
    let asked = valid(|spec| {
        spec.constraints = Some(constraints(|c| {
            c.os = "linux".to_owned();
            c.fuse_device = true;
        }));
    });
    assert_eq!(
        asked.spec.constraints.capabilities,
        BTreeMap::from([("fuse-device".to_owned(), FLAG_SET.to_owned())])
    );
    assert_eq!(asked.spec.constraints.isolation, Isolation::Contained);
    assert_eq!(asked.spec.constraints.exec, None);
    assert_eq!(asked.wanted.exec, None);
    let plain = valid(|spec| spec.constraints = Some(constraints(|c| c.os = "linux".to_owned())));
    assert!(plain.spec.constraints.capabilities.is_empty());
    let given_container = valid(|spec| {
        spec.constraints = Some(constraints(|c| {
            c.os = "macos".to_owned();
            c.exec = v1::ExecMode::Container.into();
            c.fuse_device = true;
        }));
    });
    assert_eq!(
        given_container
            .spec
            .constraints
            .capabilities
            .get("fuse-device"),
        Some(&FLAG_SET.to_owned())
    );
}

/// Asserts that a job that asks for the FUSE device alone is refused naming
/// `spec.constraints.fuseDevice` when it runs on the host (`isolation` `host`) or natively (its
/// mode is `sandbox-exec`, or it names none and its `os` is `macos`), and that the same job
/// without the request is valid. Catches a host job given a device it already sees the host's
/// own of, and a native Mac job queued for a device no Mac gives.
#[test]
fn fuse_device_is_refused_on_the_host_and_for_a_native_job() {
    let cases: [Case; 3] = [
        ("host", |c| c.isolation = v1::Isolation::Host.into()),
        ("sandbox-exec", |c| {
            c.exec = v1::ExecMode::SandboxExec.into()
        }),
        ("macos", |c| c.os = "macos".to_owned()),
    ];
    for (what, change) in cases {
        let refused = fault(|spec| {
            spec.constraints = Some(constraints(|c| {
                change(c);
                c.fuse_device = true;
            }));
        });
        assert_eq!(
            refused,
            Fault::Field("spec.constraints.fuseDevice"),
            "{what}"
        );
        let without = valid(|spec| spec.constraints = Some(constraints(change)));
        assert!(
            !without
                .spec
                .constraints
                .capabilities
                .contains_key("fuse-device"),
            "{what}"
        );
    }
}
