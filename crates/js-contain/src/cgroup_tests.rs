//! Tests of the lease cgroup's policy files, its removal, and the swap watch, against a plain
//! directory standing in for cgroupfs.

use super::*;

/// A fresh directory beside the test binary (inside the target directory).
fn scratch(name: &str) -> crate::test_dir::TestDir {
    crate::unit_dir(&format!("cgroup-{name}"))
}

/// A booking of `cpu_millis` and `memory_bytes`, and no GPU.
fn booked(cpu_millis: u64, memory_bytes: u64) -> Resources {
    Resources::new(cpu_millis, memory_bytes, 0, None).expect("a booking without GPUs")
}

fn busy() -> io::Error {
    io::Error::from(io::ErrorKind::ResourceBusy)
}

/// Catches a busy cgroup (a process still exiting) failing the clean at once, and a
/// retry that does not kill the tree first: two busy passes, then success.
#[test]
fn a_busy_cgroup_is_killed_and_retried() {
    let dir = scratch("busy-then-gone");
    let mut calls = 0;
    let mut remove = |d: &Path| {
        calls += 1;
        // The kill is written before every retry.
        assert_eq!(d.join("cgroup.kill").exists(), calls > 1);
        if calls < 3 { Err(busy()) } else { Ok(()) }
    };
    retry_busy(&dir, 5, Duration::ZERO, &mut remove).expect("removed");
    assert_eq!(calls, 3);
}

/// Catches a retry loop that never gives up on a cgroup that stays busy, and an
/// error that is not EBUSY retried instead of returned with the cgroup named.
#[test]
fn retries_end_and_other_errors_are_returned_at_once() {
    let dir = scratch("always-busy");
    let mut calls = 0;
    let mut remove = |_: &Path| {
        calls += 1;
        Err(busy())
    };
    let err = retry_busy(&dir, 4, Duration::ZERO, &mut remove).expect_err("busy");
    assert_eq!((calls, err.kind()), (4, io::ErrorKind::ResourceBusy));
    assert!(err.to_string().contains("always-busy"), "{err}");

    let mut calls = 0;
    let mut remove = |_: &Path| {
        calls += 1;
        Err(io::Error::from(io::ErrorKind::PermissionDenied))
    };
    let err = retry_busy(&dir, 4, Duration::ZERO, &mut remove).expect_err("denied");
    assert_eq!((calls, err.kind()), (1, io::ErrorKind::PermissionDenied));
}

/// Catches child cgroups left behind (removal must go deepest first), a cgroup
/// already gone failing the clean, and a cgroup that will not go read as removed.
/// On cgroupfs the interface files vanish with their cgroup; on a plain directory a
/// file stays, so it stands in for a cgroup `rmdir` refuses.
#[test]
fn removal_goes_deepest_first_and_reports_what_stays() {
    let dir = scratch("deepest-first");
    std::fs::create_dir_all(dir.join("a/b/c")).expect("mkdir");
    std::fs::create_dir_all(dir.join("d")).expect("mkdir");
    remove_once(&dir).expect("removed");
    assert!(!dir.exists());
    remove_once(&dir).expect("already gone is fine");

    let dir = scratch("stays");
    std::fs::write(dir.join("memory.events"), "").expect("plant a file");
    let err = remove_once(&dir).expect_err("not empty");
    assert_eq!(err.kind(), io::ErrorKind::DirectoryNotEmpty);
}

/// Catches a listing error other than "already gone" read as success, which would
/// report a lease cgroup removed while it is still there.
#[test]
fn a_listing_error_is_returned() {
    let dir = scratch("not-a-dir");
    let file = dir.join("cgroup");
    std::fs::write(&file, "").expect("plant a file");
    let err = remove_once(&file).expect_err("ENOTDIR");
    assert_eq!(err.kind(), io::ErrorKind::NotADirectory);
}

/// Catches a cgroup that vanishes between its listing and its `rmdir` (the
/// runtime removing its own cgroup meanwhile) failing the clean. `<dir>/sub/..` lists
/// `<dir>`, whose pass removes `sub`; the `rmdir` of `<dir>/sub/..` then finds no
/// `sub` to walk through (ENOENT), as if the cgroup had gone.
#[test]
fn a_cgroup_gone_before_its_rmdir_is_fine() {
    let dir = scratch("gone-before-rmdir");
    std::fs::create_dir_all(dir.join("sub/leaf")).expect("mkdir");
    remove_once(&dir.join("sub/..")).expect("gone is fine");
    assert!(!dir.join("sub").exists());
}

/// Catches a cap that drifts from the native driver's limit (the "cap = booking"
/// catches: no buffer above the booking), and a zero booking read as "512 MiB for
/// everything".
#[test]
fn memory_max_is_one_and_a_half_times_plus_headroom() {
    assert_eq!(memory_max(1 << 30), Some((3 << 29) + (512 << 20)));
    assert_eq!(memory_max(0), None);
    assert_eq!(memory_max(u64::MAX), Some(u64::MAX));
}

/// Catches a cgroup made without its hard cap or its OOM group, and a swap limit
/// or soft limit written (the policy leaves swap allowed and sets no
/// `memory.high`). A plain directory stands in for cgroupfs: `create` writes the
/// files it sets and no others.
#[test]
fn create_writes_the_cap_and_the_oom_group_and_no_swap_limit() {
    let root = scratch("create");
    let lease = LeaseCgroup::at(&root, "/actions", "lease-1-1");
    std::fs::create_dir(root.join("actions")).expect("mkdir");
    lease.create(&booked(2000, 1 << 30), None).expect("created");
    let read = |f: &str| std::fs::read_to_string(lease.dir().join(f)).ok();
    assert_eq!(
        read("memory.max"),
        Some(((3u64 << 29) + (512 << 20)).to_string())
    );
    assert_eq!(read("memory.oom.group").as_deref(), Some("1"));
    assert_eq!(read("cpu.weight").as_deref(), Some("200"));
    assert_eq!(read("memory.swap.max"), None);
    assert_eq!(read("memory.high"), None);

    let unbooked = LeaseCgroup::at(&root, "/actions", "lease-1-2");
    unbooked
        .create(&Resources::default(), None)
        .expect("created");
    let read = |f: &str| std::fs::read_to_string(unbooked.dir().join(f)).ok();
    assert_eq!(read("memory.max"), None);
    assert_eq!(read("memory.oom.group").as_deref(), Some("1"));
}

/// Catches a pinned lease cgroup without its node's CPUs and memory node, without
/// `cpuset` handed to the container's cgroup, and an unpinned one that changed: the
/// subtree list and the files written stay what they were.
#[test]
fn a_pinned_cgroup_gets_the_nodes_cpus_and_memory_and_an_unpinned_one_none() {
    use crate::numa::Placer;
    let root = scratch("pinned");
    std::fs::create_dir(root.join("actions")).expect("mkdir");
    let placer = Placer::new(vec![
        (0, "0-1,4".parse().expect("cpus")),
        (1, "2-3,5".parse().expect("cpus")),
    ])
    .expect("nodes");
    let first = placer.place(1000);
    let second = placer.place(1000);
    let read = |lease: &LeaseCgroup, f: &str| std::fs::read_to_string(lease.dir().join(f)).ok();

    let one = LeaseCgroup::at(&root, "/actions", "lease-1-1");
    one.create(&booked(1000, 1 << 30), Some(&first))
        .expect("created");
    assert_eq!(read(&one, "cpuset.cpus").as_deref(), Some("0-1,4"));
    assert_eq!(read(&one, "cpuset.mems").as_deref(), Some("0"));
    assert_eq!(
        read(&one, "cgroup.subtree_control").as_deref(),
        Some("+cpu +memory +pids +cpuset")
    );
    assert_eq!(read(&one, "cpu.weight").as_deref(), Some("100"));

    let two = LeaseCgroup::at(&root, "/actions", "lease-1-2");
    two.create(&booked(1000, 1 << 30), Some(&second))
        .expect("created");
    assert_eq!(read(&two, "cpuset.cpus").as_deref(), Some("2-3,5"));
    assert_eq!(read(&two, "cpuset.mems").as_deref(), Some("1"));

    let none = LeaseCgroup::at(&root, "/actions", "lease-1-3");
    none.create(&booked(1000, 1 << 30), None).expect("created");
    assert_eq!(read(&none, "cpuset.cpus"), None);
    assert_eq!(read(&none, "cpuset.mems"), None);
    assert_eq!(
        read(&none, "cgroup.subtree_control").as_deref(),
        Some("+cpu +memory +pids")
    );
}

fn events(max: u64, oom: u64, oom_kill: u64) -> MemoryEvents {
    MemoryEvents { max, oom, oom_kill }
}

/// Catches a kill classified by anything but the lease's own counters: a lease
/// that hit its own cap and was killed for it is `OwnCap`; one killed while its
/// own cap never made the OOM killer run is `BusyNode`, even after it touched the
/// cap once and reclaim resolved it (`max` without `oom`); no kill is `None`.
#[test]
fn a_kill_is_the_leases_only_when_its_own_cap_ran_the_oom_killer() {
    assert_eq!(classify(events(3, 1, 2)), Some(OomKill::OwnCap));
    assert_eq!(classify(events(0, 0, 1)), Some(OomKill::BusyNode));
    assert_eq!(classify(events(5, 0, 1)), Some(OomKill::BusyNode));
    // `oom` without `max` is a count the kernel does not give (the OOM killer runs
    // for a limit only once usage reached it); it is not read as the lease's own.
    assert_eq!(classify(events(0, 1, 1)), Some(OomKill::BusyNode));
    assert_eq!(classify(events(5, 1, 0)), None);
    assert_eq!(classify(events(0, 0, 0)), None);
}

/// Catches a counter read from the wrong line (`oom` from `oom_kill` or
/// `oom_group_kill`, which share its prefix) and a missing count read as zero. The
/// second text puts `oom_kill` and `oom_group_kill` before `oom`, so a key matched as
/// a bare prefix finds `oom_kill`'s line first and fails to parse `oom`; the
/// kernel's own order (the first text) would hide that.
#[test]
fn memory_events_are_parsed_by_whole_key() {
    let text = "low 0\nhigh 9\nmax 4\noom 2\noom_kill 7\noom_group_kill 1\n";
    assert_eq!(MemoryEvents::parse(text).expect("parsed"), events(4, 2, 7));
    let text = "oom_group_kill 1\noom_kill 7\nmax 4\noom 2\n";
    assert_eq!(MemoryEvents::parse(text).expect("parsed"), events(4, 2, 7));
    let text = "oom_kill 7\noom_group_kill 1\nmax 4\n";
    let err = MemoryEvents::parse(text).expect_err("no oom line");
    assert!(err.to_string().contains("no oom count"), "{err}");
    let err = MemoryEvents::parse("max 1\noom 1\noom_kill many\n").expect_err("garbled");
    assert!(err.to_string().contains("no oom_kill count"), "{err}");
}

/// Catches a threshold that drops the floor (a small booking killed for a few cold
/// pages) or the share of the booking (a large one killed at 512 MiB of swap), and
/// a share that overflows for a huge booking.
#[test]
fn the_swap_threshold_is_the_floor_or_a_share_of_the_booking() {
    let policy = SwapKill::DEFAULT;
    assert_eq!(policy.threshold(0), 512 << 20);
    assert_eq!(policy.threshold(1 << 30), 512 << 20);
    assert_eq!(policy.threshold(2 << 30), 512 << 20);
    assert_eq!(policy.threshold(8 << 30), 2 << 30);
    assert_eq!(policy.threshold(u64::MAX), u64::MAX / 4);
    let flat = SwapKill {
        floor_bytes: 7,
        percent: 0,
        every: Duration::ZERO,
    };
    assert_eq!(flat.threshold(1 << 40), 7);
}

const MIB: u64 = 1 << 20;

/// The index of the sample, fed in order to the watch of a new lease, at which it
/// kills the lease: each sample is (`memory.events` `max`, `memory.swap.current`).
fn killed_at(samples: &[(u64, u64)], threshold: u64) -> Option<usize> {
    let mut watch = SwapWatch::new(threshold);
    samples.iter().position(|&(max, swap)| {
        watch.kills(Pressure {
            max,
            current: 0,
            swap,
        })
    })
}

/// Catches the false positive seen on the container-runtime test job (a lease killed as out of memory
/// for swap the host put there): the absolute-swap rule. Host reclaim moved
/// 143265792 bytes of the lease to swap below its cap (`max` 0), a few pages were
/// read back (143233024), then the lease pressed its cap (`max` 156 to 7205) and
/// pushed 32 KiB back out. The lease pushed 32 KiB into swap itself, far below the
/// 8 MiB threshold; the old rule counted all 143 MB and killed it.
#[test]
fn a_lease_the_host_swapped_is_not_killed_for_a_few_pages_at_its_cap() {
    let mut samples = vec![(0, 143_265_792); 17];
    samples.push((0, 143_233_024));
    for max in [
        156, 565, 1184, 1986, 2838, 3650, 4268, 4829, 5411, 6043, 6628, 7205,
    ] {
        samples.push((max, 143_233_024));
    }
    samples.push((7800, 143_265_792));
    assert_eq!(killed_at(&samples, 8 * MIB), None);
    let mut watch = SwapWatch::new(8 * MIB);
    for &(max, swap) in &samples {
        watch.kills(Pressure {
            max,
            current: 0,
            swap,
        });
    }
    assert_eq!(watch.own(), 32 << 10, "what the lease pushed itself");
}

/// Catches a rule that never kills (or kills too late, or at the threshold rather
/// than past it): a lease at 0 swap pressing its cap pushes 3 MiB more into swap at
/// each sample. At exactly the 8 MiB threshold it lives; one byte past, it dies.
#[test]
fn a_lease_pressing_its_cap_into_swap_is_killed_past_the_threshold() {
    let samples = [(10, 3 * MIB), (20, 6 * MIB), (30, 9 * MIB)];
    assert_eq!(killed_at(&samples, 8 * MIB), Some(2));
    let samples = [(10, 4 * MIB), (20, 8 * MIB), (30, 8 * MIB + 1)];
    assert_eq!(killed_at(&samples, 8 * MIB), Some(2));
    assert_eq!(killed_at(&samples[..2], 8 * MIB), None);
}

/// Catches host swap ignored for good (a lease the host swapped never killed, even
/// when it then pushes past the threshold itself at its cap) and the host's share
/// taken wrong: from the first sample (143265792) rather than after the pages read
/// back (143233024), the lease's own share at the last sample would be 32 KiB
/// short of the threshold and it would live.
#[test]
fn a_lease_the_host_swapped_is_killed_for_what_it_pushes_itself_past_the_threshold() {
    let host = 143_233_024;
    let samples = [
        (0, 143_265_792),
        (0, host),
        (100, host + 4 * MIB),
        (200, host + 8 * MIB),
        (300, host + 8 * MIB + 1),
    ];
    assert_eq!(killed_at(&samples, 8 * MIB), Some(4));
    assert_eq!(killed_at(&samples[..4], 8 * MIB), None);
}

/// Catches a share reset when the lease's `max` events pause (a lease pressing its
/// cap into swap in bursts never killed), and swap the host moves during the pause
/// counted as the lease's. The lease pushes 5 MiB at its cap, pauses (`max` flat)
/// while the host moves 100 MiB more of it to swap, then pushes 4 MiB more at its
/// cap: 9 MiB is its own, past 8 MiB. With only 1 MiB more, 6 MiB is its own.
#[test]
fn pushes_at_the_cap_add_up_across_a_pause_and_host_swap_in_the_pause_does_not() {
    let samples = [
        (10, 5 * MIB),
        (10, 5 * MIB),
        (10, 105 * MIB),
        (20, 109 * MIB),
    ];
    assert_eq!(killed_at(&samples, 8 * MIB), Some(3));
    let samples = [(10, 5 * MIB), (10, 105 * MIB), (20, 106 * MIB)];
    assert_eq!(killed_at(&samples, 8 * MIB), None);
}

/// Catches a fall in swap taken from the host's share first: pages read back at the
/// cap and pushed out again would then add up as the lease's own until it was
/// killed. The host moved 100 MiB of the lease to swap; at its cap the lease pushes
/// 6 MiB out, reads 4 MiB back, pushes it out again, and so on. Its own share never
/// passes 6 MiB.
#[test]
fn pages_read_back_and_pushed_out_again_at_the_cap_do_not_add_up() {
    let mut samples = vec![(0, 100 * MIB)];
    for i in 1..=20 {
        let swap = if i % 2 == 1 { 106 * MIB } else { 102 * MIB };
        samples.push((i * 10, swap));
    }
    assert_eq!(killed_at(&samples, 8 * MIB), None);
}

/// Catches a kill on swap alone (the "ignores max events" catches: host pressure
/// moves a lease below its cap, or one that hit its cap once before, into swap) and
/// on `max` events alone (a lease at its cap that reclaim keeps in RAM, or whose
/// swap is flat at the threshold).
#[test]
fn swap_without_max_events_or_max_events_without_swap_kill_nothing() {
    assert_eq!(killed_at(&[(0, 1 << 40)], 8 * MIB), None);
    assert_eq!(
        killed_at(&[(3, 0), (3, 1 << 40), (3, 1 << 41)], 8 * MIB),
        None
    );
    assert_eq!(killed_at(&[(9, 0), (99, 0), (999, 0)], 8 * MIB), None);
    assert_eq!(
        killed_at(&[(10, 8 * MIB), (20, 8 * MIB), (30, 8 * MIB)], 8 * MIB),
        None
    );
}

/// Catches a sample that cannot be read taken as zero (a missing or garbled
/// `memory.current` or `memory.swap.current` must fail the sample, which the watch
/// then skips), and a whole sample read from the wrong files.
#[test]
fn a_pressure_sample_reads_its_three_files_or_fails() {
    let root = scratch("pressure");
    let lease = LeaseCgroup::at(&root, "/", "lease-1-1");
    std::fs::create_dir(lease.dir()).expect("mkdir");
    let put = |f: &str, v: &str| std::fs::write(lease.dir().join(f), v).expect("write");
    put("memory.events", "max 3\noom 0\noom_kill 0\n");
    let err = lease.pressure().expect_err("no memory.current");
    assert_eq!(err.kind(), io::ErrorKind::NotFound);
    assert!(err.to_string().contains("read memory.current"), "{err}");
    put("memory.current", "4096\n");
    put("memory.swap.current", "lots\n");
    let err = lease.pressure().expect_err("garbled");
    assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    assert!(err.to_string().contains("memory.swap.current"), "{err}");
    put("memory.swap.current", "8192\n");
    assert_eq!(
        lease.pressure().expect("read"),
        Pressure {
            max: 3,
            current: 4096,
            swap: 8192
        }
    );
}

/// Catches CPU booked as a hard cap's units, or a weight outside the kernel's range.
#[test]
fn cpu_weight_is_a_hundred_per_core_within_range() {
    assert_eq!(cpu_weight(1000), Some(100));
    assert_eq!(cpu_weight(2500), Some(250));
    assert_eq!(cpu_weight(1), Some(1));
    assert_eq!(cpu_weight(u64::MAX), Some(10_000));
    assert_eq!(cpu_weight(0), None);
}

/// A pinned placer for the VM tests: one node.
fn one_pin() -> crate::numa::Pin {
    let placer = crate::numa::Placer::new(vec![(0, "0-1".parse().expect("cpus"))]).expect("nodes");
    placer.place(1000)
}

/// Catches a memory limit on a VM lease (B14: the VM's memory is booked by the schedulable
/// share, never limited per lease), a VM lease without its OOM group or its CPU weight, and a
/// VMM started in a non-leaf cgroup: the lease makes the `vmm` child, `vmm_dir` names it, and
/// the lease hands the controllers down as every lease does.
#[test]
fn a_vm_lease_has_no_memory_limit_an_oom_group_a_weight_and_a_vmm_child() {
    let root = scratch("vm-create");
    std::fs::create_dir(root.join("actions")).expect("mkdir");
    let lease = LeaseCgroup::at(&root, "/actions", "vm-run-1");
    lease
        .create_with(&booked(2000, 1 << 30), None, LeasePolicy::Vm)
        .expect("created");
    let read = |f: &str| std::fs::read_to_string(lease.dir().join(f)).ok();
    assert_eq!(read("memory.oom.group").as_deref(), Some("1"));
    assert_eq!(read("cpu.weight").as_deref(), Some("200"));
    assert_eq!(
        read("cgroup.subtree_control").as_deref(),
        Some("+cpu +memory +pids")
    );
    assert_eq!(read("memory.max"), None);
    assert_eq!(read("memory.high"), None);
    assert_eq!(read("memory.swap.max"), None);
    assert_eq!(lease.vmm_dir(), lease.dir().join("vmm"));
    assert_eq!(VMM_CHILD, "vmm");
    assert!(lease.vmm_dir().is_dir());
}

/// Catches the `vmm` child made for a lease that is not a VM's: the other two policies make no
/// child cgroup.
#[test]
fn only_a_vm_lease_makes_the_vmm_child() {
    let root = scratch("vm-only");
    std::fs::create_dir(root.join("actions")).expect("mkdir");
    for (leaf, policy) in [
        ("a", LeasePolicy::BuildHost),
        ("b", LeasePolicy::TrackedMemory),
    ] {
        let lease = LeaseCgroup::at(&root, "/actions", leaf);
        lease
            .create_with(&booked(1000, 1 << 30), None, policy)
            .expect("created");
        assert!(!lease.vmm_dir().exists(), "{policy:?}");
    }
}

/// Catches a pinned VM lease losing its cpuset (the pin is kept as for any lease) and the
/// `vmm` child missing from it.
#[test]
fn a_pinned_vm_lease_keeps_its_cpuset_and_gets_the_vmm_child() {
    let root = scratch("vm-pinned");
    std::fs::create_dir(root.join("actions")).expect("mkdir");
    let lease = LeaseCgroup::at(&root, "/actions", "vm-run-2");
    lease
        .create_with(&booked(1000, 1 << 30), Some(&one_pin()), LeasePolicy::Vm)
        .expect("created");
    let read = |f: &str| std::fs::read_to_string(lease.dir().join(f)).ok();
    assert_eq!(read("cpuset.cpus").as_deref(), Some("0-1"));
    assert_eq!(read("memory.max"), None);
    assert!(lease.vmm_dir().is_dir());
}

/// Catches `remove` of a VM lease leaving the `vmm` child (and so the lease) behind.
#[test]
fn removing_a_vm_lease_removes_the_vmm_child_too() {
    let root = scratch("vm-remove");
    std::fs::create_dir(root.join("actions")).expect("mkdir");
    let lease = LeaseCgroup::at(&root, "/actions", "vm-run-4");
    lease
        .create_with(&Resources::default(), None, LeasePolicy::Vm)
        .expect("created");
    // On cgroupfs the interface files vanish with their cgroup; here they are cleared first.
    for dir in [lease.vmm_dir(), lease.dir().to_path_buf()] {
        for entry in std::fs::read_dir(&dir).expect("list") {
            let path = entry.expect("entry").path();
            if path.is_file() {
                std::fs::remove_file(path).expect("rm");
            }
        }
    }
    lease.remove().expect("removed");
    assert!(!lease.dir().exists());
}
