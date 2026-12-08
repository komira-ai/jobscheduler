//! The VM backend's settings and the capabilities it reports, checked apart from the agent that
//! takes them, so these run on every build.

use std::fs;

use js_agent::vm::{
    MAX_CPUS_CAPABILITY, MAX_MEM_GIB_CAPABILITY, Provision, SLOTS_CAPABILITY, VM_SLOTS, VmSettings,
    report, schedulable_slots,
};

use crate::support::{Scratch, hello};

/// Asserts what the VM settings refuse, naming the flag: one of the two paths without the
/// other, a driver that is not an absolute path to a file, and a store that is not an absolute
/// path to a directory holding the base image `base`; that neither path turns the backend off;
/// and that both, right, turn it on. Catches a backend turned on half-configured, which would
/// fail at the first VM start instead of at the agent's.
#[test]
fn the_vm_settings_refuse_a_half_or_wrong_configuration() {
    let dir = Scratch::new("vm-settings");
    let driver = dir.write("js-vmm", "#!/bin/sh\n", 0o755);
    let store = dir.path("vm-store");
    fs::create_dir_all(&store).unwrap();
    let refused = |driver: Option<&std::path::Path>, store: Option<&std::path::Path>| {
        VmSettings::new(driver, store).unwrap_err()
    };
    assert!(VmSettings::new(None, None).unwrap().is_none());
    assert_eq!(refused(None, Some(&store)), "--vm-store: needs --vm-driver");
    assert_eq!(
        refused(Some(&driver), None),
        "--vm-driver: needs --vm-store"
    );
    let driver_text = "--vm-driver: must be an absolute path to the js-vmm binary";
    assert_eq!(
        refused(Some(std::path::Path::new("js-vmm")), Some(&store)),
        driver_text
    );
    assert_eq!(refused(Some(&store), Some(&store)), driver_text);
    let store_text =
        "--vm-store: must be an absolute path to a directory holding the base image `base`";
    assert_eq!(refused(Some(&driver), Some(&store)), store_text);
    assert_eq!(
        refused(Some(&driver), Some(std::path::Path::new("vm-store"))),
        store_text
    );
    fs::create_dir(store.join("base")).unwrap();
    assert!(
        VmSettings::new(Some(&driver), Some(&store))
            .unwrap()
            .is_some()
    );
}

/// Asserts the capabilities the VM backend puts into the hello: `vm.slots` is the number of
/// VMs at once the caller gives (a Mac's fixed two), and `vm.max_cpus` and `vm.max_mem_gib` are
/// the whole CPUs and GiB the host offers its jobs; the hello still validates. Catches a server
/// told the backend can give one VM more than the host offers in all, and a slot count that is
/// not the one passed.
#[test]
fn the_vm_capabilities_are_the_slots_and_the_hosts_offer() {
    let mut hello = hello("mac-1");
    hello.shape.cpu_millis = 10_500;
    hello.shape.memory_bytes = (16 << 30) + 1;
    report(&mut hello, VM_SLOTS);
    let got = |key: &str| hello.capabilities.get(key).cloned();
    assert_eq!(got(SLOTS_CAPABILITY), Some(VM_SLOTS.to_string()));
    assert_eq!(got(MAX_CPUS_CAPABILITY).as_deref(), Some("10"));
    assert_eq!(got(MAX_MEM_GIB_CAPABILITY).as_deref(), Some("16"));
    assert_eq!(hello.validate(), Ok(()));
}

/// Asserts the slots of a Linux host: one for each schedulable whole CPU (7500 thousandths
/// are 7), at least one for a host that offers any CPU (500 is 1), none for a host that offers
/// none; and that a hello given the count reports it as `vm.slots` beside the whole CPUs and
/// GiB of the shape. Catches a host that books more VMs than whole CPUs, one that rounds a
/// half CPU down to no VM at all, and a hello whose slots are not the count the runtime has.
#[test]
fn a_linux_host_has_a_slot_for_each_schedulable_whole_cpu() {
    assert_eq!(schedulable_slots(0), 0);
    assert_eq!(schedulable_slots(500), 1);
    assert_eq!(schedulable_slots(1000), 1);
    assert_eq!(schedulable_slots(7500), 7);
    assert_eq!(schedulable_slots(64_000), 64);
    let mut hello = hello("linux-1");
    hello.shape.cpu_millis = 7500;
    hello.shape.memory_bytes = 32 << 30;
    report(&mut hello, schedulable_slots(7500));
    let got = |key: &str| hello.capabilities.get(key).cloned();
    assert_eq!(got(SLOTS_CAPABILITY).as_deref(), Some("7"));
    assert_eq!(got(MAX_CPUS_CAPABILITY).as_deref(), Some("7"));
    assert_eq!(got(MAX_MEM_GIB_CAPABILITY).as_deref(), Some("32"));
    assert_eq!(hello.validate(), Ok(()));
}

/// Asserts that settings carry the host's provision only when it is given, and that the CPUs
/// are added to a provision and ignored by settings without one (a Mac's). Catches a Mac
/// whose VM runtime would be handed cgroups, and a Linux runtime sized by no CPUs.
#[test]
fn settings_take_a_provision_and_its_cpus_only_on_a_linux_host() {
    let dir = Scratch::new("vm-provision");
    let driver = dir.write("js-vmm", "#!/bin/sh\n", 0o755);
    let store = dir.path("vm-store");
    fs::create_dir_all(store.join("base")).unwrap();
    let plain = VmSettings::new(Some(&driver), Some(&store))
        .unwrap()
        .unwrap();
    assert_eq!(plain.provision(), None);
    assert_eq!(plain.store(), store);
    assert_eq!(plain.clone().sized_for(8000), plain);
    let provision = Provision {
        cgroup_mount: "/sys/fs/cgroup".into(),
        cgroup_parent: "/js.slice/agent.service/actions".to_owned(),
        cpu_millis: 0,
    };
    let linux = plain.with_provision(provision.clone()).sized_for(8000);
    assert_eq!(
        linux.provision(),
        Some(&Provision {
            cpu_millis: 8000,
            ..provision
        })
    );
}

/// Asserts that the machine's own VM driver is made over settings that pass their checks, on
/// the two platforms that run VMs, without starting anything: the helper is started at the
/// first VM, not here. Catches a machine that refuses VMs on a platform that runs them.
#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn the_system_machine_makes_a_driver_on_macos_and_linux() {
    use js_agent::{Machine as _, System};

    let dir = Scratch::new("vm-system");
    let driver = dir.write("js-vmm", "#!/bin/sh\n", 0o755);
    let store = dir.path("vm-store");
    fs::create_dir_all(store.join("base")).unwrap();
    let settings = VmSettings::new(Some(&driver), Some(&store))
        .unwrap()
        .unwrap();
    assert!(System::new().vm_driver(&settings).is_ok());
}
