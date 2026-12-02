//! The user a job runs as, by its slot ([`ActionUser`]): the host ids it is, and the user a
//! lease's bundle names, read back for a run an earlier process started. The runtime is
//! `/usr/bin/true`, so nothing runs.

use super::tests::{config, scratch, start};
use super::*;
use crate::container::{ActionUser, ContainerSpec, Isolation};

/// Catches the jobs of two slots given one host id (the files one hands over would be the
/// other's), or a slot's host id outside the job user's range: the job of slot `n` is
/// subordinate id `1000 + n` of the uid range and of the gid range.
#[test]
fn the_job_of_each_slot_is_its_own_host_id_of_the_job_users_range() {
    let dir = scratch("user-host-ids");
    let oci = start(&config(&dir, true), &dir.join("s")).expect("starts");
    let of = |slot| oci.container_ids(ActionUser::of_slot(slot).expect("a slot"));
    assert_eq!(of(0), (101_000, 201_000));
    assert_eq!(of(1), (101_001, 201_001));
    assert_eq!(of(4095), (105_095, 205_095));
}

/// Catches a bundle's user read back as another slot's, or a bundle that names no slot's
/// user taken for one: a contained job's bundle names its slot's id, read back as that
/// slot's user; a host container's (root), a bundle that is not there, one that is not JSON
/// and a uid past 32 bits name none.
#[tokio::test]
async fn the_user_a_bundle_runs_its_job_as_is_read_back_from_it() {
    let dir = scratch("user-bundle");
    let oci = start(&config(&dir, true), &dir.join("s")).expect("starts");
    let seven = ActionUser::of_slot(7).expect("slot 7");
    let contained = ContainerSpec {
        dir: dir.join("contained"),
        user: seven,
        ..crate::container::tests::spec()
    };
    oci.create(&contained).await.expect("bundle");
    assert_eq!(oci.bundle_user(&contained.dir), Some(seven));

    let host = ContainerSpec {
        isolation: Isolation::Host,
        dir: dir.join("host"),
        exec_root: dir.join("host/run").to_string_lossy().into_owned(),
        mounts: Vec::new(),
        user: seven,
        ..crate::container::tests::spec()
    };
    oci.create(&host).await.expect("host bundle");
    assert_eq!(oci.bundle_user(&host.dir), None, "root is no slot's user");

    assert_eq!(oci.bundle_user(&dir.join("none")), None, "no bundle");
    let written = |name: &str, text: &str| {
        let bundle = dir.join(name).join("bundle");
        std::fs::create_dir_all(&bundle).expect("bundle dir");
        std::fs::write(bundle.join("config.json"), text).expect("config");
        dir.join(name)
    };
    let garbled = written("garbled", "{\"process\":");
    assert_eq!(oci.bundle_user(&garbled), None, "not JSON");
    let wide = written("wide", r#"{"process":{"user":{"uid":4294968296,"gid":0}}}"#);
    assert_eq!(oci.bundle_user(&wide), None, "a uid past 32 bits");
    let earlier = written("earlier", r#"{"process":{"user":{"uid":1000,"gid":1000}}}"#);
    assert_eq!(
        oci.bundle_user(&earlier),
        Some(ActionUser::default()),
        "a release that ran every job as slot 0's id"
    );
}
