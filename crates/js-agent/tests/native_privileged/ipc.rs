//! What `ipcs -a` lists of a uid. A row is `<kind> <id> <key> <mode> <owner> <group>
//! <creator> <creator's group> ...` with the kind `q`, `m` or `s`, and owner and creator are
//! an account's name, or the uid's number once no record has it. An object is the uid's when
//! its owner or its creator is the uid, as the agent's retirement judges it. The other
//! columns hold numbers too (ids, sizes, the creating and last process ids), and a process id
//! can equal a slot's uid, so only the owner and creator columns are read.

/// The rows of `listing` (what `ipcs -a` printed) whose owner or creator is `uid`.
pub(super) fn owned_by(listing: &str, uid: u32) -> Vec<&str> {
    let number = uid.to_string();
    listing
        .lines()
        .filter(|line| {
            let fields: Vec<&str> = line.split_whitespace().collect();
            matches!(fields.first(), Some(&("q" | "m" | "s")))
                && [fields.get(4), fields.get(6)]
                    .into_iter()
                    .flatten()
                    .any(|who| *who == number)
        })
        .collect()
}

/// A listing as a Mac printed it: two shared memory segments of `runner`, one that process
/// 4304 made and last used, and a semaphore of `runner`.
const LISTING: &str = "\
IPC status from <running system> as of Tue Dec 22 00:27:24 UTC 2026
T     ID     KEY        MODE       OWNER    GROUP  CREATOR   CGROUP CBYTES  QNUM QBYTES LSPID LRPID   STIME    RTIME    CTIME
Message Queues:

T     ID     KEY        MODE       OWNER    GROUP  CREATOR   CGROUP NATTCH  SEGSZ  CPID  LPID   ATIME    DTIME    CTIME
Shared Memory:
m 589824 0x0037a484 --rw-------   runner    staff   runner    staff      6     56   4304   4304 23:01:05  0:27:05 23:01:05
m  65538 0xf955069d --rw-------   runner    staff   runner    staff      0   4096  70279      0 no-entry no-entry 23:40:17

T     ID     KEY        MODE       OWNER    GROUP  CREATOR   CGROUP NSEMS   OTIME    CTIME
Semaphores:
s 589824 0x0037a485 --ra-------   runner    staff   runner    staff     20  0:19:51 23:01:05
";

/// Asserts that a process id equal to the uid, in the creating and last process columns, is
/// not an object of the uid, and that neither is an id, a size or a count equal to it.
///
/// Catches a check that reads every number of a row as a uid.
#[test]
fn a_process_id_equal_to_the_uid_is_not_its_object() {
    assert_eq!(owned_by(LISTING, 4304), Vec::<&str>::new());
    assert_eq!(owned_by(LISTING, 589_824), Vec::<&str>::new());
    assert_eq!(owned_by(LISTING, 56), Vec::<&str>::new());
    assert_eq!(owned_by(LISTING, 20), Vec::<&str>::new());
}

/// Asserts that an object whose owner is the uid's number is the uid's, and one whose creator
/// is, though it was given to another owner, is the uid's too; each kind of row counts and a
/// header or heading does not.
///
/// Catches a check that misses an object a deleted account left, by owner or by creator.
#[test]
fn an_object_the_uid_owns_or_created_is_its() {
    let owner = "m 65539 0x00000000 --rw-------     4304    staff     4304    staff      0     64   9001      0 no-entry no-entry 0:27:20";
    let creator = "s 65540 0x00000000 --ra-------   runner    staff     4304    staff      1 no-entry 0:27:20";
    let queue = "q 65541 0x00000000 --rw-------     4304    staff     4304    staff      0      0   2048      0      0 no-entry no-entry 0:27:20";
    let listing = format!("{LISTING}{owner}\n{creator}\n{queue}\nT  4304\n");
    assert_eq!(owned_by(&listing, 4304), vec![owner, creator, queue]);
    assert_eq!(owned_by(&listing, 4305), Vec::<&str>::new());
}
