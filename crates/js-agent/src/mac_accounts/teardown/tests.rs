//! Tests of deleting an account: the order of the steps, what each step's failure holds the
//! account at, and that a held account is tried again and its uid is never chosen meanwhile.

use std::sync::{Arc, Mutex};

use super::*;
use crate::mac_accounts::tests::fake::Print;
use crate::mac_accounts::tests::os::FakeOs;
use crate::mac_accounts::tests::rig::{Rig, me};
use crate::mac_accounts::{Account, AccountError, HOME_ROUNDS, Held, Pool};

/// A rig of four uids with no account kept ready, and the first account, lent.
fn lent(name: &str) -> (Rig, Pool, Account) {
    lent_on(Rig::new(name, 4, 0))
}

/// The first account lent over `rig`.
fn lent_on(rig: Rig) -> (Rig, Pool, Account) {
    let pool = rig.open();
    let account = pool.lend("job-1").unwrap().account;
    rig.fake.take_calls();
    (rig, pool, account)
}

fn held(result: Result<crate::mac_accounts::Retired, Held>) -> Held {
    match result {
        Ok(retired) => panic!("the account was deleted: {retired:?}"),
        Err(held) => held,
    }
}

/// Asserts the order of a deletion of an account with nothing running: the record is looked
/// up by name and by uid, the processes are ended and the domains booted out and the login domain looked at,
/// the crontab and at jobs are removed, that is done once more, the IPC objects go, the
/// record is deleted, and only then is the account shown gone, each item looked at again
/// after the deletion. launchd is never asked to print a user domain, and is asked nothing
/// once the record is deleted. Catches a deletion that prints `user/<uid>` (which makes the
/// domain again) or asks launchd about a uid whose record is gone.
#[test]
fn a_deletion_makes_these_calls_in_this_order() {
    let (rig, pool, account) = lent("order");
    pool.retire(account).unwrap();
    let u = me();
    let round = [
        format!("processes {u}"),
        format!("kill_all {u}"),
        format!("bootout gui/{u}"),
        format!("bootout user/{u}"),
        format!("processes {u}"),
        format!("launchctl_print gui/{u}"),
    ];
    let want = [
        &[
            "in_directory kbf-acct-1".to_owned(),
            format!("uid_in_directory {u}"),
        ][..],
        round.as_slice(),
        round.as_slice(),
        &[
            "command /usr/bin/ipcs -a".to_owned(),
            "delete_account kbf-acct-1".to_owned(),
            "in_directory kbf-acct-1".to_owned(),
            format!("uid_in_directory {u}"),
            "account kbf-acct-1".to_owned(),
            format!("uid_taken {u}"),
            format!("processes {u}"),
            "command /usr/bin/ipcs -a".to_owned(),
        ],
    ]
    .concat();
    assert_eq!(rig.fake.take_calls(), want);
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
}

/// Asserts that an account whose record is no longer there (a crash after the deletion, or a
/// making that never got to the record) is ended without a question to launchd: its process
/// is killed, it is shown gone, and no `bootout` or `launchctl print` names its uid. Catches
/// kill rounds that make a user domain for a uid with no account.
#[test]
fn a_uid_whose_record_is_gone_is_ended_without_asking_launchd() {
    let (rig, pool, account) = lent("no-record");
    rig.fake.state().users.remove("kbf-acct-1");
    rig.fake.add_process(me(), 40, "distnoted");
    let retired = pool.retire(account).unwrap();
    assert_eq!(retired.killed, [40]);
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
    let calls = rig.fake.take_calls();
    assert!(
        calls
            .iter()
            .all(|call| !call.starts_with("bootout") && !call.starts_with("launchctl_print")),
        "{calls:?}"
    );
}

/// Asserts that a record that cannot be looked up before the kill rounds holds the account at
/// `kill`, naming the lookup, with nothing killed and launchd not asked: neither answer can be
/// taken for granted.
#[test]
fn a_record_that_cannot_be_looked_up_before_the_kill_holds_the_account() {
    let (rig, pool, account) = lent("no-lookup");
    rig.fake.fail("in_directory kbf-acct-1");
    let by_name = held(pool.retire(account));
    assert_eq!(by_name.step, Step::Kill);
    assert_eq!(
        by_name.why,
        format!(
            "looking up the record kbf-acct-1 before ending uid {}'s processes: \
             in_directory kbf-acct-1 failed",
            me()
        )
    );
    assert_eq!(rig.fake.take_calls(), ["in_directory kbf-acct-1"]);
    assert_eq!(rig.lines().last().unwrap(), "held kbf-acct-1 kill");

    let (rig, pool, account) = lent_on(rig.next("no-uid-lookup", 4, 0));
    let u = me();
    rig.fake.fail(&format!("uid_in_directory {u}"));
    let by_uid = held(pool.retire(account));
    assert_eq!(by_uid.step, Step::Kill);
    assert_eq!(
        by_uid.why,
        format!(
            "looking up the record kbf-acct-1 before ending uid {u}'s processes: \
             uid_in_directory {u} failed"
        )
    );
    assert_eq!(
        rig.fake.take_calls(),
        [
            "in_directory kbf-acct-1".to_owned(),
            format!("uid_in_directory {u}")
        ]
    );
}

/// Asserts that a record of the account's name that has another uid does not let launchd
/// be asked about the account's uid: the account is ended and shown gone, and no `bootout`
/// or `launchctl print` names either uid. Catches a check of the name alone.
#[test]
fn a_record_of_the_name_with_another_uid_does_not_let_launchd_be_asked() {
    let (rig, pool, account) = lent("other-uid");
    let other = me() + 3;
    rig.fake.state().users.get_mut("kbf-acct-1").unwrap().uid = other;
    pool.retire(account).unwrap();
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
    let calls = rig.fake.take_calls();
    assert!(
        calls
            .iter()
            .all(|call| !call.starts_with("bootout") && !call.starts_with("launchctl_print")),
        "{calls:?}"
    );
}

/// Asserts that the crontab and the at jobs of the account are removed after the first kill
/// and before the second, so a job that fired meanwhile is killed too and none starts after.
#[test]
fn the_crontab_and_at_jobs_go_between_the_kill_rounds() {
    let (rig, pool, account) = lent("schedules");
    let tab = rig.dir.join("at/tabs/kbf-acct-1");
    let job = rig.dir.join("at/jobs/a.job");
    std::fs::write(&tab, "* * * * * x\n").unwrap();
    std::fs::write(&job, "x").unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let looking = Arc::clone(&seen);
    rig.fake.on("kill_all", move || {
        looking.lock().unwrap().push((tab.exists(), job.exists()));
    });
    pool.retire(account).unwrap();
    assert_eq!(*seen.lock().unwrap(), [(true, true), (false, false)]);
}

/// Asserts that a crontab that cannot be removed holds the account at `schedules`, and that
/// the second kill still ran: the removal's failure is judged after, never instead.
#[test]
fn schedules_that_cannot_be_removed_hold_the_account_after_the_second_kill() {
    let (rig, pool, account) = lent("schedules-fail");
    std::fs::remove_dir(rig.dir.join("at/tabs")).unwrap();
    std::fs::write(rig.dir.join("at/tabs"), "").unwrap();
    let held = held(pool.retire(account.clone()));
    assert_eq!(held.step, Step::Schedules);
    assert!(
        held.why.contains("at/tabs: Not a directory"),
        "{}",
        held.why
    );
    let calls = rig.fake.take_calls();
    assert_eq!(
        calls.iter().filter(|c| c.starts_with("kill_all")).count(),
        2
    );
    assert_eq!(rig.lines().last().unwrap(), "held kbf-acct-1 schedules");
    assert_eq!(pool.held(), [account]);
}

/// Asserts that a process that survives every round holds the account at `kill`, naming it,
/// after ten rounds with a pause between each; that the ledger says `held` and the pool lists
/// the account; and that retiring the held account tries every step again, and once the
/// cause is gone it is deleted and recorded `gone`, with each pid reported once.
#[test]
fn a_process_that_survives_holds_the_account_and_a_retry_deletes_it() {
    let (rig, pool, account) = lent("immortal");
    rig.fake.add_process(me(), 40, "daemon");
    rig.fake.state().immortal.insert(me());
    let held = held(pool.retire(account.clone()));
    assert_eq!(held.account, account);
    assert_eq!(held.step, Step::Kill);
    assert_eq!(
        held.why,
        format!(
            "1 processes of uid {} remain after 10 rounds: 40 (daemon)",
            me()
        )
    );
    assert_eq!(
        held.to_string(),
        format!(
            "account kbf-acct-1 (uid {}) is held at kill: 1 processes of uid {} remain after 10 rounds: 40 (daemon)",
            me(),
            me()
        )
    );
    assert_eq!(rig.lines().last().unwrap(), "held kbf-acct-1 kill");
    assert_eq!(pool.held(), std::slice::from_ref(&account));
    let calls = rig.fake.take_calls();
    assert_eq!(
        calls.iter().filter(|c| c.starts_with("kill_all")).count(),
        10
    );
    assert_eq!(rig.fake.state().pauses, 10);
    assert!(
        calls.iter().all(|c| !c.starts_with("delete_account")),
        "nothing was deleted"
    );

    rig.fake.state().immortal.clear();
    let retired = pool.retire(account).unwrap();
    assert_eq!(retired.killed, [40]);
    assert!(pool.held().is_empty());
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
}

/// Asserts that a refusal names at most eight processes and says how many more, and counts
/// every pid that appeared in the kill, including one that started in a later round.
#[test]
fn the_processes_a_refusal_names_are_at_most_eight() {
    let (rig, pool, account) = lent("many");
    for pid in 1..=10 {
        rig.fake.add_process(me(), pid, "p");
    }
    rig.fake.state().immortal.insert(me());
    let held = held(pool.retire(account.clone()));
    assert_eq!(
        held.why,
        format!(
            "10 processes of uid {} remain after 10 rounds: 1 (p), 2 (p), 3 (p), 4 (p), 5 (p), 6 (p), 7 (p), 8 (p), and 2 more",
            me()
        )
    );
    rig.fake.state().immortal.clear();
    rig.fake.add_process(me(), 11, "late");
    let retired = pool.retire(account).unwrap();
    assert_eq!(retired.killed, (1..=11).collect::<Vec<i32>>());
}

/// Asserts that a launchd domain that still prints after ten rounds holds the account at
/// `domains`, naming the domain and why its bootout failed; and that processes and a domain
/// together are a `kill` failure that names both.
#[test]
fn a_domain_that_stays_holds_the_account_at_domains() {
    let (rig, pool, account) = lent("domain");
    let user = format!("gui/{}", me());
    rig.fake.state().print.insert(user.clone(), Print::Stays);
    rig.fake.state().stubborn.insert(user.clone());
    let at_domains = held(pool.retire(account.clone()));
    assert_eq!(at_domains.step, Step::Domains);
    assert_eq!(
        at_domains.why,
        format!(
            "launchd domains of uid {} remain after 10 rounds: {user} (bootout: Boot-out failed: 5: Input/output error)",
            me()
        )
    );
    rig.fake.add_process(me(), 7, "agent");
    rig.fake.state().immortal.insert(me());
    let at_kill = held(pool.retire(account.clone()));
    assert_eq!(at_kill.step, Step::Kill);
    assert!(
        at_kill.why.starts_with(&format!(
            "1 processes of uid {} remain after 10 rounds: 7 (agent); launchd domains",
            me()
        )),
        "{}",
        at_kill.why
    );
    rig.fake.state().stubborn.clear();
    rig.fake.state().immortal.clear();
    pool.retire(account).unwrap();
}

/// Asserts that a kill that cannot be sent and a process table that cannot be read each hold
/// the account at `kill`, with the call's reason.
#[test]
fn a_kill_or_a_listing_that_fails_holds_the_account_at_kill() {
    let (rig, pool, account) = lent("kill-fails");
    let u = me();
    rig.fake.fail("kill_all");
    let held1 = held(pool.retire(account.clone()));
    assert_eq!(held1.step, Step::Kill);
    assert_eq!(
        held1.why,
        format!("killing the processes of uid {u}: kill_all {u} failed")
    );
    rig.fake.heal("kill_all");
    rig.fake.fail(&format!("processes {u}"));
    let held2 = held(pool.retire(account.clone()));
    assert_eq!(held2.step, Step::Kill);
    assert_eq!(
        held2.why,
        format!("listing the processes of uid {u}: processes {u} failed")
    );
    rig.fake.heal(&format!("processes {u}"));
    pool.retire(account).unwrap();
}

/// Asserts that an IPC object that stays holds the account at `ipc`, and is removed by the
/// retry.
#[test]
fn an_ipc_object_that_stays_holds_the_account_at_ipc() {
    let (rig, pool, account) = lent("ipc");
    rig.fake.add_ipc('m', 100, "kbf-acct-1", "kbf-acct-1");
    rig.fake.state().ipcrm_fails = true;
    let held = held(pool.retire(account.clone()));
    assert_eq!(held.step, Step::Ipc);
    assert_eq!(
        held.why,
        format!(
            "IPC objects of uid {} remain after their removal: -m 100",
            me()
        )
    );
    rig.fake.state().ipcrm_fails = false;
    pool.retire(account).unwrap();
    assert!(rig.fake.state().ipc.is_empty());
}

/// Asserts that a shared place that cannot be swept holds the account at `sweep`, naming it.
#[test]
fn a_shared_place_that_cannot_be_swept_holds_the_account_at_sweep() {
    let (rig, pool, account) = lent("sweep");
    std::fs::remove_dir(rig.dir.join("Shared")).unwrap();
    std::fs::write(rig.dir.join("Shared"), "").unwrap();
    let held = held(pool.retire(account));
    assert_eq!(held.step, Step::Sweep);
    assert!(held.why.contains("Shared: Not a directory"), "{}", held.why);
}

/// How many times the directory was asked to delete the record `name`, among `calls`.
fn deletions(calls: &[String], name: &str) -> usize {
    let call = format!("delete_account {name}");
    calls.iter().filter(|made| **made == call).count()
}

/// Asserts that a record that cannot be deleted holds the account at `record` once the
/// directory has been asked [`DELETE_ROUNDS`] times, with a pause between two and none
/// after the last, naming the last refusal; that nothing of the home is removed before it
/// (the deletion goes record, home, folders); and that a record that is not there is no
/// error. Catches a retry that never gives up, or that lets a refusal that lasts (a missing
/// Full Disk Access) delete nothing and still show the account gone.
#[test]
fn a_record_that_cannot_be_deleted_holds_the_account_at_record() {
    let (rig, pool, account) = lent("record");
    rig.fake.fail("delete_account kbf-acct-1");
    let held = held(pool.retire(account.clone()));
    assert_eq!(held.step, Step::Record);
    assert_eq!(
        held.why,
        "deleting the record kbf-acct-1: delete_account kbf-acct-1 failed"
    );
    assert_eq!(
        deletions(&rig.fake.take_calls(), "kbf-acct-1"),
        DELETE_ROUNDS
    );
    assert_eq!(rig.fake.state().pauses, (DELETE_ROUNDS - 1) as u64);
    assert!(
        rig.home(1).is_dir(),
        "the home stays until the record is gone"
    );
    rig.fake.heal("delete_account kbf-acct-1");
    rig.fake.state().users.remove("kbf-acct-1");
    pool.retire(account).unwrap();
    assert!(!rig.home(1).exists());
}

/// Asserts that a record the directory refuses to delete once and deletes when asked again
/// does not hold the account: the retirement asks twice with one pause between, the record
/// and the home are gone, and the uid is free for the next account. Catches one refusal of
/// the directory taken as final, which holds the account and taints the host for good
/// although nothing of the account is left.
#[test]
fn a_record_refused_once_and_deleted_when_asked_again_does_not_hold_the_account() {
    let (rig, pool, account) = lent("record-once");
    rig.fake.fail_times("delete_account kbf-acct-1", 1);
    let retired = pool.retire(account);
    assert!(retired.is_ok(), "{:?}", retired.err());
    assert_eq!(deletions(&rig.fake.take_calls(), "kbf-acct-1"), 2);
    assert_eq!(rig.fake.state().pauses, 1);
    assert!(!rig.fake.state().users.contains_key("kbf-acct-1"));
    assert!(!rig.home(1).exists());
    assert!(pool.held().is_empty());
    assert!(
        rig.log.text().contains(&format!(
            "deleting the record kbf-acct-1 was refused (round 1 of {DELETE_ROUNDS}): \
             delete_account kbf-acct-1 failed; asking again"
        )),
        "{}",
        rig.log.text()
    );
}

/// Asserts one side of the bound of the rounds: a record refused one time fewer than
/// [`DELETE_ROUNDS`] is deleted at the last round. Catches a count that stops a round early.
#[test]
fn a_record_refused_until_the_last_round_is_deleted_at_it() {
    let (rig, pool, account) = lent("record-last");
    let refusals = u32::try_from(DELETE_ROUNDS - 1).unwrap();
    rig.fake.fail_times("delete_account kbf-acct-1", refusals);
    let retired = pool.retire(account);
    assert!(retired.is_ok(), "{:?}", retired.err());
    assert_eq!(
        deletions(&rig.fake.take_calls(), "kbf-acct-1"),
        DELETE_ROUNDS
    );
}

/// Asserts the other side of the bound: a record refused [`DELETE_ROUNDS`] times holds the
/// account at `record` although the directory would take the next ask, naming the last
/// refusal. Catches a count that asks a round too many.
#[test]
fn a_record_refused_every_round_holds_the_account_though_the_next_ask_would_work() {
    let (rig, pool, account) = lent("record-one-more");
    let refusals = u32::try_from(DELETE_ROUNDS).unwrap();
    rig.fake.fail_times("delete_account kbf-acct-1", refusals);
    let held = held(pool.retire(account));
    assert_eq!(held.step, Step::Record);
    assert_eq!(
        held.why,
        "deleting the record kbf-acct-1: delete_account kbf-acct-1 failed"
    );
    assert_eq!(
        deletions(&rig.fake.take_calls(), "kbf-acct-1"),
        DELETE_ROUNDS
    );
}

/// The first account lent over a rig of one uid that removes through `os`.
fn lent_through(name: &str, os: &FakeOs) -> (Rig, Pool, Account) {
    let rig = Rig::new(name, 1, 0);
    let pool = rig.open_with(os);
    let account = pool.lend("job-1").unwrap().account;
    rig.fake.take_calls();
    (rig, pool, account)
}

/// How many times the mount table was read through `os`: once at each round of the home.
fn table_reads(os: &FakeOs) -> usize {
    os.calls()
        .iter()
        .filter(|call| call.starts_with("mounts"))
        .count()
}

/// `errno`'s words, as the system spells them.
fn os_error(errno: i32) -> String {
    std::io::Error::from_raw_os_error(errno).to_string()
}

/// Asserts that a home step refused once with `ENFILE` (the system's file table full for a
/// moment) and taken when tried again does not hold the account: the retirement tries the
/// home twice with one pause between, the home is gone, the ledger records `gone`, nothing
/// is held, the uid is lent again, and the refusal is logged with its round. Catches one
/// moment of a full file table taken as final, which holds the account and taints the host
/// for good although the next try removes everything of it.
#[test]
fn a_home_refused_once_for_a_full_file_table_and_removed_when_tried_again_is_not_held() {
    let os = FakeOs::new();
    let (rig, pool, account) = lent_through("home-once", &os);
    os.refuse_table(libc::ENFILE, 1);
    let retired = pool.retire(account);
    assert!(retired.is_ok(), "{:?}", retired.err());
    assert_eq!(table_reads(&os), 2);
    assert_eq!(rig.fake.state().pauses, 1);
    assert!(!rig.home(1).exists());
    assert!(pool.held().is_empty());
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
    let next = pool.lend("job-2").unwrap().account;
    assert_eq!((next.name.as_str(), next.uid), ("kbf-acct-2", me()));
    assert!(
        rig.log.text().contains(&format!(
            "removing the home of kbf-acct-1 failed (round 1 of {HOME_ROUNDS}): \
             reading the mount table: {}; trying again",
            os_error(libc::ENFILE)
        )),
        "{}",
        rig.log.text()
    );
}

/// Asserts one side of the bound of the home's rounds: a home step refused one time fewer
/// than [`HOME_ROUNDS`] is taken at the last round, with a pause between two rounds and none
/// after the last. Catches a count that stops a round early.
#[test]
fn a_home_refused_until_the_last_round_is_removed_at_it() {
    let os = FakeOs::new();
    let (rig, pool, account) = lent_through("home-last", &os);
    os.refuse_table(libc::ENFILE, HOME_ROUNDS - 1);
    let retired = pool.retire(account);
    assert!(retired.is_ok(), "{:?}", retired.err());
    assert_eq!(table_reads(&os), HOME_ROUNDS);
    assert_eq!(rig.fake.state().pauses, (HOME_ROUNDS - 1) as u64);
    assert!(!rig.home(1).exists());
}

/// Asserts the other side of the bound: a home step refused with `ENFILE` at every one of
/// [`HOME_ROUNDS`] rounds holds the account at `home`, although the next read of the mount
/// table would work, naming the last refusal exactly; the home is kept, the ledger records
/// `held` at `home`, and the account is listed held. Catches a retry that never gives up, or
/// a count that tries a round too many: a host whose home step keeps failing must still be
/// held, and so tainted.
#[test]
fn a_home_refused_at_every_round_holds_the_account_at_home() {
    let os = FakeOs::new();
    let (rig, pool, account) = lent_through("home-every", &os);
    os.refuse_table(libc::ENFILE, HOME_ROUNDS);
    let held = held(pool.retire(account));
    assert_eq!(held.step, Step::Home);
    assert_eq!(
        held.why,
        format!("reading the mount table: {}", os_error(libc::ENFILE))
    );
    assert_eq!(table_reads(&os), HOME_ROUNDS);
    assert_eq!(rig.fake.state().pauses, (HOME_ROUNDS - 1) as u64);
    assert!(rig.home(1).is_dir(), "the home is kept");
    assert_eq!(rig.lines().last().unwrap(), "held kbf-acct-1 home");
    assert_eq!(pool.held().len(), 1);
}

/// Asserts that a refusal that lasts and is not a moment of a full table (`EPERM`, as a
/// missing grant answers) is tried [`HOME_ROUNDS`] times as any other, then holds the
/// account at `home`, naming it exactly: the rounds do not tell a passing refusal from a
/// lasting one, and a lasting one still holds the account. Catches a lasting refusal let
/// through as removed.
#[test]
fn a_home_refused_for_good_holds_the_account_at_home_after_every_round() {
    let os = FakeOs::new();
    let (rig, pool, account) = lent_through("home-eperm", &os);
    os.refuse_table(libc::EPERM, 2 * HOME_ROUNDS);
    let held = held(pool.retire(account));
    assert_eq!(held.step, Step::Home);
    assert_eq!(
        held.why,
        format!("reading the mount table: {}", os_error(libc::EPERM))
    );
    assert_eq!(table_reads(&os), HOME_ROUNDS);
    assert!(rig.home(1).is_dir(), "the home is kept");
    assert_eq!(rig.lines().last().unwrap(), "held kbf-acct-1 home");
}

/// Asserts that a home that cannot be removed holds the account at `home`.
#[test]
fn a_home_that_cannot_be_removed_holds_the_account_at_home() {
    let (rig, pool, account) = lent("home");
    std::fs::remove_dir_all(rig.dir.join("Users")).unwrap();
    std::fs::write(rig.dir.join("Users"), "").unwrap();
    let held = held(pool.retire(account));
    assert_eq!(held.step, Step::Home);
    assert!(held.why.contains("Users: Not a directory"), "{}", held.why);
}

/// Asserts that after the job every per-user folder of the uid is emptied and kept, in
/// whichever shard it is: the folder and its top-level directories stay (the system protects
/// them from removal), everything below them and any non-directory at the top level goes,
/// and the proof says so; and that the other places of the folders' directory are not touched.
#[test]
fn the_per_user_folders_are_emptied_and_kept_after_the_job() {
    let (rig, pool, account) = lent("folder");
    let first = rig.folder("ab", "hash");
    let second = rig.folder("cd", "older");
    for hash in [&first, &second] {
        std::fs::create_dir_all(hash.join("T/inner")).unwrap();
        std::fs::write(hash.join("T/inner/f"), "x").unwrap();
        std::fs::write(hash.join("0/file"), "x").unwrap();
        std::fs::write(hash.join("stray"), "x").unwrap();
    }
    std::fs::write(rig.dir.join("folders/ab/file"), "x").unwrap();
    let retired = pool.retire(account).unwrap();
    assert!(retired.gone.folders);
    for hash in [&first, &second] {
        let mut names: Vec<String> = std::fs::read_dir(hash)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        names.sort();
        assert_eq!(names, ["0", "C", "T", "X"], "{}", hash.display());
        for top in ["0", "C", "T", "X"] {
            assert_eq!(std::fs::read_dir(hash.join(top)).unwrap().count(), 0);
        }
    }
    assert!(rig.dir.join("folders/ab/file").is_file());
}

/// Asserts that folders that cannot be searched, and an entry in a folder that cannot be
/// emptied, hold the account at `folder`, naming the path and why; that the record and the
/// home are gone by then (the deletion goes record, home, folders), the uid is chosen by no
/// one meanwhile, and a retirement tries again and shows the account gone.
#[test]
fn a_per_user_folder_that_cannot_be_searched_or_emptied_holds_the_account_at_folder() {
    let (rig, pool, account) = lent_on(Rig::new("folder-held", 1, 0));
    let folders = rig.dir.join("folders");
    let hash = rig.folder("ab", "hash");
    std::fs::rename(&folders, rig.dir.join("folders-kept")).unwrap();
    std::fs::write(&folders, "").unwrap();
    let searching = held(pool.retire(account.clone()));
    assert_eq!(searching.step, Step::Folder);
    assert!(
        searching.why.contains("folders: Not a directory"),
        "{}",
        searching.why
    );
    std::fs::remove_file(&folders).unwrap();
    std::fs::rename(rig.dir.join("folders-kept"), &folders).unwrap();

    let os = FakeOs::new();
    os.flag_for_good("frozen");
    std::fs::write(hash.join("T/frozen"), "x").unwrap();
    std::fs::write(hash.join("T/loose"), "x").unwrap();
    let mut pool = pool;
    pool.os = Box::new(os.clone());
    let emptying = held(pool.retire(account.clone()));
    assert_eq!(emptying.step, Step::Folder);
    assert_eq!(
        emptying.why,
        format!(
            "{}: the flags cannot be cleared",
            hash.join("T/frozen").display()
        )
    );
    assert_eq!(rig.lines().last().unwrap(), "held kbf-acct-1 folder");
    assert!(!rig.home(1).exists(), "the home went before the folders");
    assert!(rig.fake.state().users.is_empty());
    assert!(!hash.join("T/loose").exists(), "what could go went");
    assert!(hash.join("T/frozen").exists());
    let Err(AccountError::NoFreeUid { reasons, .. }) = pool.lend("job-2") else {
        panic!("the held uid was lent");
    };
    assert_eq!(reasons, [format!("{}: held by kbf-acct-1", me())]);

    pool.os = Box::new(crate::mac_accounts::tree::System);
    pool.retire(account).unwrap();
    assert!(!hash.join("T/frozen").exists());
    assert!(hash.join("T").is_dir(), "the folder is kept");
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
}

/// Asserts that a held account's uid is chosen by no one until a retirement shows it gone:
/// with one uid in the range, a loan is refused naming the account that holds it, and after
/// the retirement the uid is used again by a new account under a new number.
#[test]
fn a_held_uid_is_chosen_by_no_one_until_the_account_is_shown_gone() {
    let rig = Rig::new("held-uid", 1, 0);
    let pool = rig.open();
    let account = pool.lend("job-1").unwrap().account;
    rig.fake.add_process(me(), 40, "daemon");
    rig.fake.state().immortal.insert(me());
    held(pool.retire(account.clone()));
    let Err(AccountError::NoFreeUid { reasons, .. }) = pool.lend("job-2") else {
        panic!("the held uid was lent");
    };
    assert_eq!(reasons, [format!("{}: held by kbf-acct-1", me())]);
    rig.fake.state().immortal.clear();
    pool.retire(account).unwrap();
    let next = pool.lend("job-2").unwrap().account;
    assert_eq!((next.name.as_str(), next.uid), ("kbf-acct-2", me()));
}

/// Asserts that a ledger that cannot record the end of a deletion is the failure, at
/// `ledger`: after a deletion that worked (the account is gone, the ledger does not know,
/// and the next open deletes it again), and after one that failed (naming both).
#[test]
fn a_ledger_that_cannot_record_the_end_is_the_failure() {
    let (rig, pool, account) = lent("ledger");
    pool.ledger().fail_writes(&rig.dir.join("state/accounts"));
    let held1 = held(pool.retire(account.clone()));
    assert_eq!(held1.step, Step::Ledger);
    assert!(held1.why.starts_with("recording gone: "), "{}", held1.why);
    assert!(!rig.home(1).exists(), "the account itself was deleted");

    let (rig, pool, account) = lent_on(rig.next("ledger-held", 4, 0));
    rig.fake.add_process(me(), 40, "daemon");
    rig.fake.state().immortal.insert(me());
    pool.ledger().fail_writes(&rig.dir.join("state/accounts"));
    let held2 = held(pool.retire(account));
    assert_eq!(held2.step, Step::Ledger);
    assert!(
        held2.why.starts_with("recording held at kill: "),
        "{}",
        held2.why
    );
    assert!(held2.why.contains("; 1 processes of uid"), "{}", held2.why);
}
