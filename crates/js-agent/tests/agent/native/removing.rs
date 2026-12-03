//! The removal of a run off the lifecycle's worker (`Runtime::removing`): it is under way on
//! the removal's own thread, answers the worker once the runtime's wake has rung, and gives a
//! run whose account could not be retired back to the runtime for a later removal. The waits
//! on a channel here are hang guards, not times the tests expect.

use std::path::Path;
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use js_agent::lifecycle::{Removal, RunHandle, Runtime as _, Wake};
use js_agent::native::{Journal, Unmounter};

use super::{Rig, native};

/// How long a test waits for the removal's thread before it fails as hung.
const GUARD: Duration = Duration::from_secs(120);

/// A rig whose runtime rings the returned channel whenever a removal answered, with its run
/// `r1` started and ended, and the run's handle and the name of the account it ran as.
fn ended(mut rig: Rig) -> (Rig, Receiver<()>, RunHandle, String) {
    let (rang, rings) = mpsc::channel();
    rig.rt.set_wake(Wake::new(move || {
        let _ = rang.send(());
    }));
    let spec = rig.spec("r1", native("/usr/bin/true", &[]));
    let id = rig.rt.create_and_start(&spec).unwrap();
    let account = rig.launcher.last().var("USER").unwrap().to_owned();
    rig.settle(&id);
    (rig, rings, id, account)
}

/// The leases of `rig`'s journal that are not done.
fn live(rig: &Rig) -> Vec<String> {
    Journal::new(&rig.dir.path("native-leases")).live().unwrap()
}

/// Asserts that the removal of an ended run is under way off the caller's thread: the first
/// ask answers pending while the removal's thread is inside it (held there by the unmounter),
/// a removal on the caller's thread then fails and changes nothing, and the lease stays live;
/// once the thread is let go it rings the wake, and the next ask answers done, with the lease
/// done and the account's record deleted. Catches a removal made on the worker (the first ask
/// answers done), one whose run a second removal takes apart beside it, and one whose answer
/// rings nobody.
#[test]
fn a_removal_is_made_on_its_own_thread_and_answered_after_its_ring() {
    let (entered, inside) = mpsc::channel();
    let (release, held) = mpsc::channel::<()>();
    let held = Mutex::new(held);
    let unmounter: Unmounter = Arc::new(move |_: &Path| {
        let _ = entered.send(());
        let held = held.lock().unwrap_or_else(PoisonError::into_inner);
        let _ = held.recv_timeout(GUARD);
        Ok(())
    });
    let (mut rig, rings, id, account) = ended(Rig::new("removing-thread").unmounting(unmounter));

    assert_eq!(rig.rt.removing(&id), Removal::Pending);
    inside
        .recv_timeout(GUARD)
        .expect("the removal's thread is inside the removal");
    let refused = rig.rt.remove(&id).unwrap_err();
    assert_eq!(refused.0, "remove 7.0: its removal is under way");
    assert_eq!(rig.rt.removing(&id), Removal::Pending);
    assert_eq!(live(&rig), ["7.0"]);
    assert!(rig.accounts.records().contains(&account));

    release.send(()).unwrap();
    rings.recv_timeout(GUARD).expect("the removal rang");
    assert_eq!(rig.rt.removing(&id), Removal::Done(Ok(())));
    assert_eq!(live(&rig), Vec::<String>::new());
    assert!(!rig.accounts.records().contains(&account));
    assert_eq!(
        rig.rt.last_retired().map(|(name, _)| name.clone()),
        Some(account)
    );
}

/// Asserts that a removal whose account cannot be retired answers a failure after its ring
/// and gives the run back: the lease stays live and the record stays; once the record can be
/// deleted, a second removal is under way again and retires the account. Catches a run lost
/// with a failed removal off the worker (the second removal would find no run and mark the
/// lease done with the account never retired).
#[test]
fn a_removal_whose_account_is_held_gives_the_run_back_for_the_next() {
    let (mut rig, rings, id, account) = ended(Rig::new("removing-held"));
    rig.accounts.keep_record(&account);

    assert_eq!(rig.rt.removing(&id), Removal::Pending);
    rings.recv_timeout(GUARD).expect("the removal rang");
    let failed = rig.rt.removing(&id);
    assert!(matches!(failed, Removal::Done(Err(_))), "{failed:?}");
    assert_eq!(live(&rig), ["7.0"]);
    assert!(rig.accounts.records().contains(&account));

    rig.accounts.free_record(&account);
    assert_eq!(rig.rt.removing(&id), Removal::Pending);
    rings.recv_timeout(GUARD).expect("the second removal rang");
    assert_eq!(rig.rt.removing(&id), Removal::Done(Ok(())));
    assert_eq!(live(&rig), Vec::<String>::new());
    assert!(!rig.accounts.records().contains(&account));
}

/// Asserts that a removal whose thread ends without an answer (it panicked, here in the
/// unmounter) answers that failure after its ring, and that every later removal of the run,
/// off the worker or on the caller's thread, fails without marking its lease done, so the
/// next process's pool retires the account the lost run held. Catches a lost run whose next
/// removal finds no run and marks the lease done with its account never retired.
#[test]
fn a_removal_whose_thread_lost_the_run_never_marks_its_lease_done() {
    let unmounter: Unmounter = Arc::new(|_: &Path| panic!("an unmounter that panics"));
    let (mut rig, rings, id, account) = ended(Rig::new("removing-lost").unmounting(unmounter));

    assert_eq!(rig.rt.removing(&id), Removal::Pending);
    rings.recv_timeout(GUARD).expect("the lost removal rang");
    let Removal::Done(Err(lost)) = rig.rt.removing(&id) else {
        panic!("the lost removal answers a failure");
    };
    assert_eq!(lost.0, "remove 7.0: the removal ended without an answer");
    let again = "remove 7.0: its removal ended without an answer, and the run is lost";
    let Removal::Done(Err(later)) = rig.rt.removing(&id) else {
        panic!("a later removal answers a failure");
    };
    assert_eq!(later.0, again);
    assert_eq!(rig.rt.remove(&id).unwrap_err().0, again);
    assert_eq!(live(&rig), ["7.0"]);
    assert!(rig.accounts.records().contains(&account));
}
