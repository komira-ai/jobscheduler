//! The Mac driver and the fields of a job's mounts and outputs: it has no inputs disks and
//! copies no output, whatever it is given (no Mac reports `vm-mounts`).

use js_vm_lease::{OutputCopy, OwnerIds, VmMountMode};

use super::*;

/// Asserts a boot with a read-only mount and a put mount shares exactly what a boot with none
/// does (the two shares), and a collect asked to copy outputs reports none and writes nothing
/// into the put directory, while the streams are read as before. Catches a Mac driver that
/// starts to act on the new fields, which its helper and its guest do not know.
#[test]
fn the_mac_driver_ignores_mounts_and_copies_no_output() {
    let r = Rig::new();
    r.driver.clone_base(&r.vm).expect("clone");
    let mounts = [
        VmMount {
            index: 0,
            target: "/work/src".to_owned(),
            no_exec: false,
            mode: VmMountMode::ReadOnly {
                source: r.dir.join("tree"),
            },
        },
        VmMount {
            index: 1,
            target: "/work/.kbf-out".to_owned(),
            no_exec: false,
            mode: VmMountMode::ReadWrite,
        },
    ];
    r.driver
        .boot(&r.vm, Rig::size(), None, &mounts)
        .expect("boot");
    let specs = lock(&r.driver.system.specs).clone();
    let tags: Vec<&str> = specs[0].tagged.iter().map(|t| t.tag.as_str()).collect();
    assert_eq!(tags, [INPUTS_TAG, OUTPUTS_TAG]);

    std::fs::write(r.run().join("outputs").join("stdout"), "done").expect("stdout");
    let put = r.dir.join("put");
    std::fs::create_dir_all(&put).expect("put");
    let copy = OutputCopy {
        index: 1,
        outputs: vec!["pack".to_owned()],
        put_dir: put.clone(),
        owner: OwnerIds { uid: 1, gid: 2 },
    };
    let got = r.driver.collect(&r.vm, 10, Some(&copy)).expect("collect");
    assert_eq!((got.stdout, got.outputs), (b"done".to_vec(), vec![]));
    assert_eq!(std::fs::read_dir(&put).expect("put").count(), 0);
}
