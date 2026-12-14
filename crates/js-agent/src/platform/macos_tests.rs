use std::collections::BTreeMap;

use js_agent_wire::{HeldRun, Hello, NetworkCeiling, Phase, ProtocolRange, WireShape};
use js_caps::{EXEC, FLAG_SET};

use super::{
    Ceiling, FullDiskAccess, LOG_UPLOAD_CAPABILITY, MountProviders, UserNames, report_native,
};

/// A hello of a host with no capabilities but its os.
fn hello() -> Hello {
    Hello {
        agent_process: None,
        protocol: ProtocolRange { min: 1, max: 1 },
        host_id: "mac-1".into(),
        pool: "macs".into(),
        agent_version: "0.1.0".into(),
        swap_bytes: None,
        zswap: None,
        compressor: None,
        agent_start_secs: None,
        instance: None,
        shape: WireShape {
            cpu_millis: 1000,
            memory_bytes: 1 << 30,
            gpus: 0,
            disk_bytes: 0,
            gpu_class: None,
            max_leases: None,
            accelerator: None,
        },
        capabilities: BTreeMap::from([("os".to_owned(), "macos".to_owned())]),
        gpu_devices: Vec::new(),
        labels: BTreeMap::new(),
        phase: Phase::Serving,
        held: Vec::<HeldRun>::new(),
        identity: None,
    }
}

/// Asserts that a native agent's hello says it uploads live logs, takes the job-keyed
/// start (`per-job`, `start-fence`, `held-beat`), polls the dispatch route (`dispatch-poll`) and gives mounts (`layered-rootfs`), and still
/// validates. Catches a server never told that a native agent uploads or takes job starts
/// and mounts.
#[test]
fn a_native_agent_reports_log_upload_the_job_keys_and_the_dispatch_poll() {
    let mut native = hello();
    let none = MountProviders::default();
    assert!(
        report_native(
            &mut native,
            true,
            Ceiling::Off,
            FullDiskAccess::Granted,
            &none
        )
        .is_empty()
    );
    let flag = |key: &str| native.capabilities.get(key).cloned();
    assert_eq!(flag(LOG_UPLOAD_CAPABILITY).as_deref(), Some(FLAG_SET));
    assert_eq!(
        flag(js_agent_wire::START_FENCE_CAPABILITY).as_deref(),
        Some(FLAG_SET)
    );
    assert_eq!(
        flag(js_agent_wire::PER_JOB_CAPABILITY).as_deref(),
        Some(FLAG_SET)
    );
    assert_eq!(
        flag(js_agent_wire::HELD_BEAT_CAPABILITY).as_deref(),
        Some(FLAG_SET)
    );
    assert_eq!(
        flag(js_agent_wire::DISPATCH_CAPABILITY).as_deref(),
        Some(FLAG_SET)
    );
    assert_eq!(
        flag(js_agent_wire::LOAD_ADMISSION_CAPABILITY).as_deref(),
        Some(FLAG_SET)
    );
    assert_eq!(flag(js_caps::LAYERED_ROOTFS).as_deref(), Some(FLAG_SET));
    assert!(
        !native
            .capabilities
            .keys()
            .any(|key| key.starts_with("mount-provider.")),
        "{native:?}"
    );
    assert_eq!(native.validate(), Ok(()));
}

/// Asserts that a native agent's hello reports `mount-provider.<name>` for each provider
/// it was given, beside `layered-rootfs`, and still validates. Catches a Mac given
/// tierstore that a server never places a provider's job on.
#[test]
fn a_native_hello_reports_each_provider_it_was_given() {
    let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "native-hello-providers");
    let given = [("tierstore".to_owned(), dir.path().join("provider.sock"))];
    let none = |_: &str| Ok(None);
    let providers =
        MountProviders::from_flags(&given, &[], None, UserNames::Directory(&none)).unwrap();
    let mut native = hello();
    assert!(
        report_native(
            &mut native,
            false,
            Ceiling::Off,
            FullDiskAccess::Granted,
            &providers
        )
        .is_empty()
    );
    let named: Vec<&String> = native
        .capabilities
        .keys()
        .filter(|key| key.starts_with("mount-provider."))
        .collect();
    assert_eq!(named, ["mount-provider.tierstore"]);
    assert_eq!(native.capabilities["mount-provider.tierstore"], FLAG_SET);
    assert_eq!(native.capabilities[js_caps::LAYERED_ROOTFS], FLAG_SET);
    assert_eq!(native.validate(), Ok(()));
}

/// Catches a Mac agent that does not say its ceiling, says `loopback` as a level a job
/// could ask for, or claims ports it does not forward: the hello of a native agent says
/// `sandbox-exec`, and `egress` is `none` for `off` and `loopback`, `allow-list` for `on`
/// and `open` for `open`, never with `egress-ports`; the wire's reader reads each back as
/// written and every hello is valid.
#[test]
fn a_native_agent_advertises_its_ceiling_in_hello() {
    let table = [
        (Ceiling::Off, js_types::JobNetwork::None),
        (Ceiling::Loopback, js_types::JobNetwork::None),
        (Ceiling::On, js_types::JobNetwork::AllowList),
        (Ceiling::Open, js_types::JobNetwork::Open),
    ];
    for (ceiling, level) in table {
        let mut hello = hello();
        let none = MountProviders::default();
        assert!(
            report_native(&mut hello, false, ceiling, FullDiskAccess::Granted, &none).is_empty()
        );
        assert_eq!(hello.capabilities[EXEC], "sandbox-exec", "{ceiling}");
        assert_eq!(hello.capabilities["egress"], level.name(), "{ceiling}");
        assert!(
            !hello.capabilities.contains_key("egress-ports"),
            "{ceiling}"
        );
        let read = NetworkCeiling::from_capabilities(&hello.capabilities).map(|c| c.level);
        assert_eq!(read, Ok(level), "{ceiling}");
        assert_eq!(hello.validate(), Ok(()), "{ceiling}");
    }
}

/// Asserts that a native agent's hello carries the state it found at start as the
/// capability `full-disk-access`, spelled `granted`, `not-granted` or `undetermined`, and
/// still validates. Catches a host listing that shows no grant state, or one that shows
/// a state other than the one the agent refuses jobs by.
#[test]
fn a_native_agent_reports_whether_it_holds_full_disk_access() {
    for (state, text) in [
        (FullDiskAccess::Granted, "granted"),
        (FullDiskAccess::NotGranted, "not-granted"),
        (FullDiskAccess::Undetermined, "undetermined"),
    ] {
        let mut hello = hello();
        assert!(
            report_native(
                &mut hello,
                false,
                Ceiling::Off,
                state,
                &MountProviders::default()
            )
            .is_empty()
        );
        assert_eq!(hello.capabilities[js_caps::FULL_DISK_ACCESS], text);
        assert_eq!(hello.validate(), Ok(()), "{text}");
    }
}
