//! Placement of a job that runs in a VM (`spec.vm`): kept apart from `jobs_tests.rs`, which is
//! near its line limit, over the same rig.

use super::*;
use js_jobs::VmJob;
use js_types::VmImage;

/// The reference of an image whose digest is 64 copies of `digit`, under `name`.
fn image(name: &str, digit: char) -> String {
    format!("{name}@sha256:{}", digit.to_string().repeat(64))
}

/// Makes the job run in a VM of the image `reference`.
fn in_vm(reference: &str) -> impl FnOnce(&mut JobSpec) + use<> {
    let image = VmImage::parse(reference).unwrap();
    move |spec: &mut JobSpec| {
        spec.vm = Some(VmJob {
            image,
            outputs: Vec::new(),
        });
    }
}

/// Asserts that a job that runs in a VM is placed on the host that reports VM slots and its
/// image, and never on one that reports none, or 0 slots, or another image's digest, while a
/// container job is still placed on a VM host. Of `a`, which reports no slot, and `b`, which
/// reports 2 slots and the image, the VM job is placed on `b`; with `a` reporting `vm.slots=0`
/// and the image and `b` reporting 2 slots and only another image it stays queued; a container
/// job that only the VM host can take (it names an Xcode build only `a` reports) is placed on `a`. Catches a VM job placed as an action on a host
/// without the VM driver, and a VM host that serves no ordinary job.
#[test]
fn a_vm_job_is_placed_only_on_a_host_that_reports_vm_slots_and_its_image() {
    let wanted = image("base", 'a');
    let rig = Rig::reporting([
        &[("vm.image", &wanted)],
        &[("vm.slots", "2"), ("vm.image", &wanted)],
    ]);
    let id = share_with(&rig, "j", in_vm(&wanted));
    assert_eq!(placed_on(&rig, &id), Some(host("b")));

    let rig = Rig::reporting([
        &[("vm.slots", "0"), ("vm.image", &wanted)],
        &[("vm.slots", "2"), ("vm.image", &image("base", 'b'))],
    ]);
    let id = share_with(&rig, "j", in_vm(&wanted));
    assert_eq!(placed_on(&rig, &id), None);
    assert_eq!(read(&rig, &id).state, JobState::Queued);

    let rig = Rig::reporting([
        &[
            ("vm.slots", "2"),
            ("vm.image", &wanted),
            ("xcode", "16E140"),
        ],
        &[],
    ]);
    let id = share_with(&rig, "plain", |spec| {
        let caps = &mut spec.constraints.capabilities;
        caps.insert("xcode".to_owned(), "16E140".to_owned());
    });
    assert_eq!(placed_on(&rig, &id), Some(host("a")));
}

/// Asserts that an image is matched by its digest and not its name: a host that reports the
/// same digest under another name is chosen, and a host that reports the same name with
/// another digest is not. Catches an image compared as text.
#[test]
fn a_vm_job_matches_the_image_by_digest_under_any_name() {
    let rig = Rig::reporting([
        &[("vm.slots", "1"), ("vm.image", &image("base", 'b'))],
        &[("vm.slots", "1"), ("vm.image", &image("renamed", 'a'))],
    ]);
    let id = share_with(&rig, "j", in_vm(&image("base", 'a')));
    assert_eq!(placed_on(&rig, &id), Some(host("b")));
}

/// Asserts that a job that runs in a VM books its CPUs and memory and one VM slot: on a host
/// with one slot a second VM job stays queued while the first holds it, though the host has
/// cores and memory to spare. Catches a
/// VM job that books no slot, so that two VMs would share a one-slot host.
#[test]
fn a_vm_job_books_a_vm_slot_so_a_second_one_waits() {
    let wanted = image("base", 'a');
    let rig = Rig::reporting([&[("vm.slots", "1"), ("vm.image", &wanted)], &[]]);
    let first = share_with(&rig, "first", in_vm(&wanted));
    let second = share_with(&rig, "second", in_vm(&wanted));
    rig.at(1_000);
    rig.go(&Recorder::default());
    assert_eq!(read(&rig, &first).host, Some(host("a")));
    assert_eq!(read(&rig, &second).host, None);
    assert_eq!(read(&rig, &second).state, JobState::Queued);
}

/// Asserts that a VM job's allocation taken up after a restart (a new placer over the same job
/// tables, whose engine holds none of their allocations) books its VM slot again: on a host
/// with one slot a second VM job queued after the restart stays queued while the first holds
/// it. Catches a recovered VM allocation re-booked as an action with no slot, which would let a
/// second VM onto a host that has no room for it.
#[test]
fn a_vm_job_taken_up_after_a_restart_keeps_its_vm_slot() {
    let wanted = image("base", 'a');
    let reports: [&[(&str, &str)]; 2] = [&[("vm.slots", "1"), ("vm.image", &wanted)], &[]];
    let rig = Rig::reporting(reports);
    let first = share_with(&rig, "first", in_vm(&wanted));
    assert_eq!(placed_on(&rig, &first), Some(host("a")));
    let restarted = Rig {
        tables: rig.tables,
        ..Rig::reporting(reports)
    };
    let second = share_with(&restarted, "second", in_vm(&wanted));
    assert_eq!(placed_on(&restarted, &second), None);
    assert_eq!(read(&restarted, &second).state, JobState::Queued);
    assert_eq!(read(&restarted, &first).host, Some(host("a")));
}
