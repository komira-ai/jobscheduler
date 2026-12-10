//! The open files a start carries (`booked.open_files`): what its allocation is charged of its
//! host's open-file table.

use super::*;

/// Asserts that an allocation charged 16384 open files of its host's table sends the start
/// `booked.open_files` 16384, which its agent limits the job's processes to, and that one
/// charged none (a host that books no open files) sends none, so the start is the one an agent
/// from before the field reads. Catches a charge booked by the store and never told to the
/// host, which would hold the job to its slot's share.
#[test]
fn a_start_carries_the_open_files_its_allocation_is_charged() {
    let (job, mut allocation) = records();
    let share = |open_files| Booked::Shape {
        cpu_millis: 500,
        memory_bytes: 1 << 20,
        disk_bytes: 0,
        accelerators: 0,
        open_files,
    };
    allocation.booked = share(16_384);
    let start = build(&job, &allocation, &allow_list()).unwrap();
    assert_eq!(start.booked.open_files, Some(16_384));
    allocation.booked = share(0);
    let start = build(&job, &allocation, &allow_list()).unwrap();
    assert_eq!(start.booked.open_files, None);
}
