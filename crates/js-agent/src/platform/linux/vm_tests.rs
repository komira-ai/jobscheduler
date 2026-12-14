//! The VM backend of the Linux build: its flags, the start check's outcome (the settings the
//! backend runs with, or one warning line and none) and what the hello says of it. The host is
//! a host made of maps ([`crate::vm::check::tests`]); nothing here reads the machine's
//! `/dev/kvm`, `/etc/passwd` or `/sys`.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use clap::Parser as _;
use js_agent_wire::{Hello, Phase, ProtocolRange, WireShape};
use js_caps::{FLAG_SET, VM_MOUNTS};
use js_testkit::dir::TestDir;
use sha2::{Digest as _, Sha256};

use super::{gives_mounts, offer, report_vm};
use crate::cli::Cli;
use crate::vm::check::CgroupPlace;
use crate::vm::check::tests::{DRIVER, Host, STORE, good};
use crate::vm::{
    MAX_CPUS_CAPABILITY, MAX_MEM_GIB_CAPABILITY, Provision, SLOTS_CAPABILITY, VM_IMAGE_CAPABILITY,
    VmSettings,
};

/// The manifest of an image named `guest`, as the image builder writes it.
const IMAGE_MANIFEST: &str = "{\n  \"files\": {},\n  \"name\": \"guest\"\n}\n";

/// A scratch directory holding a `js-vmm` file and a store with a `base` directory, and the
/// settings its paths make.
fn settings(name: &str) -> (TestDir, VmSettings) {
    let dir = TestDir::under(std::env::temp_dir(), name);
    let driver = dir.path().join("js-vmm");
    fs::write(&driver, b"#!/bin/sh\n").unwrap();
    let store = dir.path().join("store");
    fs::create_dir_all(store.join("base")).unwrap();
    let settings = VmSettings::new(Some(&driver), Some(&store))
        .unwrap()
        .unwrap();
    (dir, settings)
}

/// [`good`] with the driver and the store's files moved to where `settings` names them.
fn host_at(settings: &VmSettings) -> Host {
    let mut host = good();
    let mut moves = vec![(PathBuf::from(DRIVER), settings.driver().to_owned())];
    for file in ["bin/manifest.json", "bin/firecracker", "bin/jailer"]
        .into_iter()
        .chain(["base/manifest.json", "base/vmlinux", "base/rootfs.ext4"])
    {
        moves.push((Path::new(STORE).join(file), settings.store().join(file)));
    }
    for (from, to) in moves {
        let bytes = host.files.remove(&from).unwrap();
        host.files.insert(to, bytes);
    }
    host
}

/// The warning the agent logs when the start check fails with `why`.
fn warning(why: &str) -> String {
    format!(
        "js-agent: warning: --vm-driver: no VM is offered, the host failed the start check: \
         {why}\n"
    )
}

fn hello(cpu_millis: u64) -> Hello {
    Hello {
        agent_process: None,
        protocol: ProtocolRange { min: 1, max: 1 },
        host_id: "linux-1".into(),
        pool: "builders".into(),
        agent_version: "0.1.0".into(),
        swap_bytes: None,
        zswap: None,
        compressor: None,
        agent_start_secs: None,
        instance: None,
        shape: WireShape {
            cpu_millis,
            memory_bytes: 32 << 30,
            gpus: 0,
            disk_bytes: 0,
            gpu_class: None,
            max_leases: None,
            accelerator: None,
        },
        capabilities: BTreeMap::new(),
        gpu_devices: Vec::new(),
        labels: BTreeMap::new(),
        phase: Phase::Serving,
        held: Vec::new(),
        identity: None,
    }
}

/// The keys of `hello`'s capabilities that start with `vm.`.
fn vm_keys(hello: &Hello) -> Vec<&str> {
    let keys = hello.capabilities.keys();
    keys.map(String::as_str)
        .filter(|key| key.starts_with("vm."))
        .collect()
}

/// Asserts that a host that passes the start check is offered the backend: the settings come
/// back with the cgroup mount and the `actions` cgroup the check found, nothing is logged, and
/// the hello of a host with 7500 thousandths of CPU and 32 GiB reports `vm.slots` 7,
/// `vm.max_cpus` 7 and `vm.max_mem_gib` 32, the count the worker sizes the runtime with
/// ([`VmSettings::sized_for`]), and exactly one `vm.image` entry,
/// `guest@sha256:<SHA-256 of the manifest's bytes>`, that the hello accepts, and `vm-mounts`
/// as a set flag. Catches a passing
/// host that gets no backend, slots that are not the schedulable whole CPUs, a runtime in
/// another cgroup than the hello's host, and an image reference made of anything but the
/// manifest file's bytes.
#[test]
fn a_host_that_passes_the_check_is_offered_vms_with_a_slot_for_each_whole_cpu() {
    let (_dir, wanted) = settings("vm-offer-pass");
    fs::write(wanted.store().join("base/manifest.json"), IMAGE_MANIFEST).unwrap();
    let host = host_at(&wanted);
    let mut err = Vec::new();
    let offered = offer(Some(wanted.clone()), &host, &mut err).unwrap();
    assert_eq!(String::from_utf8(err).unwrap(), "");
    let found = Provision {
        cgroup_mount: PathBuf::from("/cg"),
        cgroup_parent: "/unit.slice/agent.service/actions".to_owned(),
        cpu_millis: 0,
    };
    assert_eq!(offered, wanted.with_provision(found.clone()));
    let sized = offered.sized_for(7500);
    assert_eq!(
        sized.provision(),
        Some(&Provision {
            cpu_millis: 7500,
            ..found
        })
    );

    let mut hello = hello(7500);
    assert_eq!(report_vm(&mut hello, Some(&sized)), None);
    let got = |key: &str| hello.capabilities.get(key).cloned();
    let image = format!(
        "guest@sha256:{}",
        hex::encode(Sha256::digest(IMAGE_MANIFEST))
    );
    assert_eq!(got(VM_IMAGE_CAPABILITY), Some(image));
    assert_eq!(
        hello
            .capabilities
            .keys()
            .filter(|key| key.as_str() == "vm.image")
            .count(),
        1
    );
    assert_eq!(got(SLOTS_CAPABILITY).as_deref(), Some("7"));
    assert_eq!(got(MAX_CPUS_CAPABILITY).as_deref(), Some("7"));
    assert_eq!(got(MAX_MEM_GIB_CAPABILITY).as_deref(), Some("32"));
    assert_eq!(got(VM_MOUNTS).as_deref(), Some(FLAG_SET));
    assert_eq!(hello.validate(), Ok(()));
}

/// Asserts that a host with the backend off is asked nothing and told nothing: no settings in,
/// none out, no line, and a hello with no `vm.*` key and no `vm-mounts`. Catches a start check that runs, or
/// warns, on a host the operator never asked for VMs.
#[test]
fn a_host_that_asked_for_no_vms_is_not_checked_and_reports_none() {
    struct Never;
    impl crate::vm::check::VmHostFacts for Never {
        fn kvm_api_version(&self) -> Result<i32, String> {
            unreachable!("the check ran with the backend off")
        }
        fn cgroups(&self) -> Result<CgroupPlace, String> {
            unreachable!("the check ran with the backend off")
        }
        fn read(&self, _: &Path) -> std::io::Result<Vec<u8>> {
            unreachable!("the check ran with the backend off")
        }
        fn exists(&self, _: &Path) -> bool {
            unreachable!("the check ran with the backend off")
        }
    }
    let mut err = Vec::new();
    assert_eq!(offer(None, &Never, &mut err), None);
    assert!(err.is_empty());
    let mut hello = hello(8000);
    assert_eq!(report_vm(&mut hello, None), None);
    assert_eq!(vm_keys(&hello), Vec::<&str>::new());
    assert!(!hello.capabilities.contains_key(VM_MOUNTS));
}

/// Asserts that each point of the start check, failed alone on an otherwise good host (no KVM
/// device, another KVM API version, a cgroup that does not offer one of `memory`, `cpu` or
/// `pids`, no driver, no root disk of the guest image, a Firecracker whose hash differs from
/// the manifest's, a missing jailer, an unreadable
/// manifest, no user `jsvm`, and a `firecracker` cgroup at the mount's root), gives no settings
/// and exactly one warning line that names the check and what was found, and that a hello made
/// from that outcome has no `vm.*` key, so the agent offers containers only. Catches a host
/// that reports VMs it cannot run, and a failure that does not say which check it was.
#[test]
fn each_failed_start_check_logs_its_name_and_reports_no_vm_key() {
    let (_dir, wanted) = settings("vm-offer-fail");
    let store = wanted.store().to_owned();
    let bin = store.join("bin");
    let controllers = "/cg/unit.slice/agent.service/cgroup.controllers";
    type Break = fn(&mut Host, &Path);
    let driver = wanted.driver().display().to_string();
    let cases: [(&str, Break, String); 12] = [
        (
            "no-kvm",
            |host, _| host.kvm = Err("/dev/kvm cannot be opened: No such file or directory".into()),
            "kvm: /dev/kvm cannot be opened: No such file or directory".to_owned(),
        ),
        (
            "kvm-version",
            |host, _| host.kvm = Ok(11),
            "kvm: KVM_GET_API_VERSION answered 11, not 12".to_owned(),
        ),
        (
            "no-memory",
            |host, _| {
                host.put(
                    "/cg/unit.slice/agent.service/cgroup.controllers",
                    "cpu pids",
                )
            },
            format!(
                "cgroup: {controllers} does not offer memory: the agent's unit needs Delegate=yes"
            ),
        ),
        (
            "no-cpu",
            |host, _| {
                host.put(
                    "/cg/unit.slice/agent.service/cgroup.controllers",
                    "memory pids",
                )
            },
            format!(
                "cgroup: {controllers} does not offer cpu: the agent's unit needs Delegate=yes"
            ),
        ),
        (
            "no-pids",
            |host, _| {
                host.put(
                    "/cg/unit.slice/agent.service/cgroup.controllers",
                    "cpu memory",
                )
            },
            format!(
                "cgroup: {controllers} does not offer pids: the agent's unit needs Delegate=yes"
            ),
        ),
        (
            "no-driver",
            |host, store| host.remove(&format!("{}/js-vmm", store.parent().unwrap().display())),
            format!(
                "driver: {driver} is missing: --vm-driver names the js-vmm binary, which \
                 js-agent's amd64 package installs"
            ),
        ),
        (
            "no-rootfs",
            |host, store| host.remove(&format!("{}/base/rootfs.ext4", store.display())),
            format!(
                "image: {}/base/rootfs.ext4 is missing: js-agent's amd64 package installs the \
                 guest image there",
                store.display()
            ),
        ),
        (
            "firecracker-hash",
            |host, store| host.put(&format!("{}/bin/firecracker", store.display()), "abd"),
            format!(
                "firecracker: {}/firecracker: its SHA-256 is \
                 a52d159f262b2c6ddb724a61840befc36eb30c88877a4030b65cbe86298449c9, and \
                 manifest.json says ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                bin.display()
            ),
        ),
        (
            "no-jailer",
            |host, store| host.remove(&format!("{}/bin/jailer", store.display())),
            format!("jailer: {}/jailer: not found", bin.display()),
        ),
        (
            "no-manifest",
            |host, store| host.remove(&format!("{}/bin/manifest.json", store.display())),
            format!("manifest: {}/manifest.json: not found", bin.display()),
        ),
        (
            "no-user",
            |host, _| host.put("/etc/passwd", "root:x:0:0::/root:/bin/sh\n"),
            "user: /etc/passwd has no user jsvm".to_owned(),
        ),
        (
            "firecracker-cgroup",
            |host, _| {
                host.present.insert(PathBuf::from("/cg/firecracker"));
            },
            "firecracker-cgroup: /cg/firecracker exists: the jailer would move Firecracker into \
             it; remove it"
                .to_owned(),
        ),
    ];
    for (name, spoil, why) in cases {
        let mut host = host_at(&wanted);
        spoil(&mut host, &store);
        let mut err = Vec::new();
        let offered = offer(Some(wanted.clone()), &host, &mut err);
        assert_eq!(offered, None, "{name}");
        assert_eq!(String::from_utf8(err).unwrap(), warning(&why), "{name}");
        let mut hello = hello(8000);
        assert_eq!(report_vm(&mut hello, offered.as_ref()), None);
        assert_eq!(vm_keys(&hello), Vec::<&str>::new(), "{name}");
    }
}

/// Asserts that a host that passed the check but whose store has no manifest, a manifest that is
/// not JSON, a manifest without a name, or a manifest whose name is not an image name, reports
/// `vm.slots`, `vm.max_cpus` and `vm.max_mem_gib` and no `vm.image`, and that each returns one
/// warning line that names the manifest and why. Catches a host that reports an image it does
/// not hold, and one that drops its VM slots because its image is unreadable.
#[test]
fn a_store_without_a_usable_manifest_reports_the_slots_and_no_image() {
    let (_dir, wanted) = settings("vm-image-bad");
    let path = wanted.store().join("base/manifest.json");
    let at = path.display();
    let cases = [
        (
            None,
            format!("{at}: No such file or directory (os error 2)"),
        ),
        (
            Some("not json"),
            format!("{at}: not an image manifest: expected ident at line 1 column 2"),
        ),
        (
            Some("{}"),
            format!("{at}: not an image manifest: missing field `name` at line 1 column 2"),
        ),
        (
            Some("{\"name\": \"Bad Name\"}"),
            format!(
                "{at}: the name of a guest image must be 1 to 56 bytes of a-z, 0-9, dot, \
                 underscore and dash, starting with a letter or digit"
            ),
        ),
    ];
    for (text, why) in cases {
        match text {
            Some(text) => fs::write(&path, text).unwrap(),
            None => {
                let _ = fs::remove_file(&path);
            }
        }
        let mut hello = hello(4000);
        let warning = report_vm(&mut hello, Some(&wanted)).unwrap();
        assert_eq!(
            warning,
            format!(
                "--vm-store: no guest image is reported, so no VM job is sent \
                 here: {why}"
            )
        );
        assert_eq!(
            vm_keys(&hello),
            ["vm.max_cpus", "vm.max_mem_gib", "vm.slots"]
        );
    }
}

/// Parses `flags` after the server and the pool.
fn cli(flags: &[&str]) -> Cli {
    let words = ["js-agent", "--server", "s", "--pool", "p"];
    Cli::try_parse_from(words.into_iter().chain(flags.iter().copied())).unwrap()
}

/// Asserts the flags: neither is off, both given are parsed on the Linux build, and each is
/// counted among the flags only the crun runtime takes (so `--allow-container-engine` refuses
/// them by name) and among every flag of the set (so `--no-jobs` refuses them); the settings
/// refuse one without the other and a path that is not absolute, naming the flag; and a driver
/// that is not there is not refused by the flags but by the start check, whose warning names
/// it. Catches a VM flag that an engine host or a host that runs no job would take, and an
/// agent that exits at every start of its unit while its VM files are not installed.
#[test]
fn the_vm_flags_are_the_crun_runtimes_and_need_each_other() {
    let off = cli(&[]);
    assert_eq!(off.os.vm.settings(), Ok(None));
    assert!(off.os.vm.given().iter().all(|(_, given)| !given));

    let (dir, wanted) = settings("vm-flags");
    let driver = dir.path().join("js-vmm");
    let store = wanted.store().to_owned();
    let (driver_text, store_text) = (driver.display().to_string(), store.display().to_string());
    let on = cli(&["--vm-driver", &driver_text, "--vm-store", &store_text]);
    assert_eq!(on.os.vm.settings(), Ok(Some(wanted)));
    let vm_only = |list: Vec<(&'static str, bool)>| {
        list.into_iter()
            .filter(|(flag, _)| flag.starts_with("--vm-"))
            .collect::<Vec<_>>()
    };
    let both = vec![("--vm-driver", true), ("--vm-store", true)];
    assert_eq!(vm_only(on.os.crun_flags()), both);
    assert_eq!(vm_only(on.os.given()), both);

    let store_only = cli(&["--vm-store", &store_text]);
    assert_eq!(
        store_only.os.vm.settings(),
        Err("--vm-store: needs --vm-driver".to_owned())
    );
    let driver_only = cli(&["--vm-driver", &driver_text]);
    assert_eq!(
        driver_only.os.vm.settings(),
        Err("--vm-driver: needs --vm-store".to_owned())
    );
    let relative = cli(&["--vm-driver", "js-vmm", "--vm-store", &store_text]);
    assert_eq!(
        relative.os.vm.settings(),
        Err("--vm-driver: must be an absolute path to the js-vmm binary".to_owned())
    );
    let relative = cli(&["--vm-driver", &driver_text, "--vm-store", "vm-store"]);
    assert_eq!(
        relative.os.vm.settings(),
        Err(
            "--vm-store: must be an absolute path to a directory holding the base image `base`"
                .to_owned()
        )
    );
    let missing = cli(&[
        "--vm-driver",
        "/nonexistent/js-vmm",
        "--vm-store",
        "/nonexistent/vm-store",
    ]);
    let settings = missing.os.vm.settings().unwrap().unwrap();
    assert_eq!(settings.driver(), Path::new("/nonexistent/js-vmm"));
    assert_eq!(settings.store(), Path::new("/nonexistent/vm-store"));
    let mut err = Vec::new();
    assert_eq!(offer(Some(settings), &good(), &mut err), None);
    assert_eq!(
        String::from_utf8(err).unwrap(),
        warning(
            "driver: /nonexistent/js-vmm is missing: --vm-driver names the js-vmm binary, which \
             js-agent's amd64 package installs"
        )
    );
}

/// Asserts when a Linux agent gives a provider's tree as a mount: where crun has the calls, and
/// where the VM backend is on even when it does not, and nowhere with neither. Catches a VM
/// agent whose providers are left out of its hello, so that no job with a provider mount is
/// placed on it.
#[test]
fn a_provider_mount_is_given_where_crun_layers_or_the_vm_backend_is_on() {
    let (_dir, vms) = settings("vm-gives-mounts");
    assert!(gives_mounts(true, None));
    assert!(gives_mounts(false, Some(&vms)));
    assert!(gives_mounts(true, Some(&vms)));
    assert!(!gives_mounts(false, None));
}
