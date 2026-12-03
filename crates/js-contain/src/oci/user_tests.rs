//! The user a job runs as, by its slot ([`ActionUser`]): the host ids it is. The runtime is
//! `/usr/bin/true`, so nothing runs.

use super::tests::{config, scratch, start};
use crate::container::ActionUser;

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
