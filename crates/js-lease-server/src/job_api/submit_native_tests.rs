//! `SubmitJob` of a job that asks for Unix sockets or for mounts (`JobSpec.native`), over both
//! transports through the mounted handler: which jobs may ask, what the answer shows, what the
//! tables record, and what a resubmit that leaves the options out is.

use super::*;

/// The job `id` as a Mac job (`os` macos, no mode) asking for the options `native`.
fn mac(id: &str, unix_sockets: bool, local_mounts: bool) -> v1::JobSpec {
    v1::JobSpec {
        constraints: Some(v1::Constraints {
            os: "macos".to_owned(),
            ..v1::Constraints::default()
        }),
        native: Some(v1::NativeOptions {
            unix_sockets,
            local_mounts,
        }),
        ..wire(id)
    }
}

/// The capabilities a job records for the options it asked for.
fn recorded(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect()
}

/// Asserts that a Mac job (os macos, no mode) asking for Unix sockets, for mounts and for both
/// is answered over gRPC and over JSON with the options it asked for, and recorded with the
/// capability `unix-sockets`, `local-mounts` or both, each `true`, and no other, one row each.
/// Catches an option the handler drops on its way into the record or out of it, one recorded
/// under another key, and one recorded that was not asked for.
#[tokio::test]
async fn a_mac_job_asking_for_native_options_is_answered_and_recorded_as_capabilities() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let cases = [
        (true, false, recorded(&[("unix-sockets", "true")])),
        (false, true, recorded(&[("local-mounts", "true")])),
        (
            true,
            true,
            recorded(&[("local-mounts", "true"), ("unix-sockets", "true")]),
        ),
    ];
    let mut made = 0;
    for (unix_sockets, local_mounts, capabilities) in cases {
        for via in Via::BOTH {
            let named = format!("native-{made}");
            made += 1;
            let spec = mac(&named, unix_sockets, local_mounts);
            let job = writes.submit(via, &spec).await.unwrap();
            let shown = job.spec.unwrap().native;
            let asked = v1::NativeOptions {
                unix_sockets,
                local_mounts,
            };
            assert_eq!(shown, Some(asked), "{via:?} {named}");
            let stored = writes.jobs.get_job(&id(&named)).unwrap().unwrap();
            let os = stored.spec.constraints.os.as_deref();
            assert_eq!(os, Some("macos"), "{via:?} {named}");
            let held = &stored.spec.constraints.capabilities;
            assert_eq!(held, &capabilities, "{named}");
        }
    }
    assert_eq!(rows(&writes.jobs), 6);
}

/// Asserts that a job that names `sandbox-exec` and no operating system (as an older client
/// asks for a native run) may ask for either option, that a Mac job that sets the field with
/// neither option on is recorded without a capability and answered with no `native`, and
/// that a job with no `native` at all is answered with none. Catches a native job refused
/// for the mode it names instead of the system, and an empty options message turned into a
/// capability.
#[tokio::test]
async fn the_mode_or_the_system_makes_a_job_native_and_an_empty_message_asks_for_nothing() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let by_mode = v1::JobSpec {
        constraints: Some(v1::Constraints {
            exec: v1::ExecMode::SandboxExec.into(),
            ..v1::Constraints::default()
        }),
        ..mac("by-mode", true, true)
    };
    let job = writes.submit(Via::Grpc, &by_mode).await.unwrap();
    assert_eq!(job.spec.unwrap().native, by_mode.native);
    let stored = writes.jobs.get_job(&id("by-mode")).unwrap().unwrap();
    let both = recorded(&[("local-mounts", "true"), ("unix-sockets", "true")]);
    assert_eq!(stored.spec.constraints.capabilities, both);

    for (named, spec) in [
        ("empty", mac("empty", false, false)),
        ("absent", wire("absent")),
    ] {
        let job = writes.submit(Via::Json, &spec).await.unwrap();
        assert_eq!(job.spec.unwrap().native, None, "{named}");
        let stored = writes.jobs.get_job(&id(named)).unwrap().unwrap();
        let held = &stored.spec.constraints.capabilities;
        assert_eq!(held, &recorded(&[]), "{named}");
    }
}

/// Asserts that a job that does not run natively and asks for either option is refused over
/// both transports naming `spec.native`, and that nothing is recorded: a Linux job, a Mac job
/// that names `container`, a job that names no system and no mode, a Mac job with a layer
/// (which runs in a container), and a job with no image (a root of layers alone). Catches an
/// option accepted for a job that runs in a container, where nothing would give it, or for a
/// job whose host cannot be told from its fields.
#[tokio::test]
async fn a_job_that_does_not_run_natively_cannot_ask_for_native_options() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let with = |os: &str, exec: v1::ExecMode| v1::JobSpec {
        constraints: Some(v1::Constraints {
            os: os.to_owned(),
            exec: exec.into(),
            ..v1::Constraints::default()
        }),
        ..mac("refused", true, false)
    };
    let layer = v1::Layer {
        source: Some(v1::layer::Source::HostPath("/srv/trees/sdk".to_owned())),
    };
    let cases = [
        ("linux", with("linux", v1::ExecMode::Unspecified)),
        ("container", with("macos", v1::ExecMode::Container)),
        ("no system", with("", v1::ExecMode::Unspecified)),
        (
            "layers",
            v1::JobSpec {
                layers: vec![layer.clone()],
                ..with("macos", v1::ExecMode::Unspecified)
            },
        ),
        (
            "no image",
            v1::JobSpec {
                image: String::new(),
                command: "/bin/run".to_owned(),
                layers: vec![layer],
                ..with("macos", v1::ExecMode::Unspecified)
            },
        ),
    ];
    for (what, spec) in cases {
        let status = writes.submit_grpc(&spec).await.unwrap_err();
        assert_eq!(status.code(), Code::InvalidArgument, "{what}");
        assert_eq!(status.message(), "field: spec.native", "{what}");
        let (http, body) = writes.submit(Via::Json, &spec).await.unwrap_err();
        assert_eq!(
            (http, body["field"].clone()),
            (StatusCode::BAD_REQUEST, json!("spec.native")),
            "{what}"
        );
    }
    let only_mounts = v1::JobSpec {
        native: Some(v1::NativeOptions {
            unix_sockets: false,
            local_mounts: true,
        }),
        ..with("linux", v1::ExecMode::Unspecified)
    };
    let status = writes.submit_grpc(&only_mounts).await.unwrap_err();
    assert_eq!(status.message(), "field: spec.native");
    assert_eq!(rows(&writes.jobs), 0);
}

/// Asserts that a job that does not run natively and sets the field with neither option on is
/// accepted and recorded as any other job, and that the same id resubmitted without the
/// options, or with the other one, is refused `job-id-conflict` over both transports and
/// leaves the stored job as it was. Catches an options message that is refused when it asks
/// for nothing, and the options left out of the comparison of a resubmit, which would answer
/// a job with fewer options than it was asked for.
#[tokio::test]
async fn a_resubmit_that_differs_in_the_options_is_a_conflict() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let linux = v1::JobSpec {
        constraints: Some(v1::Constraints {
            os: "linux".to_owned(),
            ..v1::Constraints::default()
        }),
        ..mac("empty-linux", false, false)
    };
    let job = writes.submit(Via::Grpc, &linux).await.unwrap();
    assert_eq!(job.id, "empty-linux");

    writes
        .submit(Via::Grpc, &mac("same", true, false))
        .await
        .unwrap();
    let before = writes.jobs.get_job(&id("same")).unwrap();
    let others = [
        v1::JobSpec {
            native: None,
            ..mac("same", true, false)
        },
        mac("same", false, false),
        mac("same", false, true),
        mac("same", true, true),
    ];
    for other in others {
        for via in Via::BOTH {
            let answer = writes.submit(via, &other).await.unwrap_err();
            assert_eq!(
                answer,
                refusal(RefusalCode::JobIdConflict),
                "{via:?} {other:?}"
            );
        }
    }
    assert_eq!(writes.jobs.get_job(&id("same")).unwrap(), before);
    let again = writes
        .submit(Via::Json, &mac("same", true, false))
        .await
        .unwrap();
    assert_eq!(again.id, "same");
    assert_eq!(rows(&writes.jobs), 2);
}
