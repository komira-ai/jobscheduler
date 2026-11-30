//! Tests of the unmounts before a home is removed: which mount points are the home's, the
//! order they go in, what is never unmounted, and what a refusal holds the account at.
//! The mount table and the unmounts are [`FakeOs`]'s; the homes are real directories.

use std::io;
use std::path::{Path, PathBuf};

use crate::mac_accounts::tests::os::FakeOs;
use crate::mac_accounts::tests::rig::Rig;
use crate::mac_accounts::{Account, Held, Pool, Retired, Step};

/// Where `xcodebuild` mounted the Metal toolchain in komira-ai/kbf#178, below a native job's
/// `CFFIXED_USER_HOME` (`exec/.home`).
const TOOLCHAIN: &str = "exec/.home/Library/Developer/DVTDownloads/MetalToolchain/mounts/m";

/// A pool over a rig of one uid that removes through `os`, its first account lent, and
/// that account's home, resolved.
fn lent(name: &str, os: &FakeOs) -> (Rig, Pool, Account, PathBuf) {
    let rig = Rig::new(name, 1, 0);
    let pool = rig.open_with(os);
    let account = pool.lend("job-1").unwrap().account;
    // As the mount table spells it: the test's directory may be below a link (`/var`).
    let home = std::fs::canonicalize(rig.home(1)).unwrap();
    (rig, pool, account, home)
}

/// Makes the directory `inner` of `home` and lists a filesystem mounted on it.
fn mount_dir(os: &FakeOs, home: &Path, inner: &str) -> PathBuf {
    let point = home.join(inner);
    std::fs::create_dir_all(&point).unwrap();
    os.mount(&point);
    point
}

fn held(result: Result<Retired, Held>) -> Held {
    match result {
        Ok(retired) => panic!("the account was deleted: {retired:?}"),
        Err(held) => held,
    }
}

/// The unmounts `os` was asked for, in order.
fn unmounts(os: &FakeOs) -> Vec<String> {
    os.calls()
        .into_iter()
        .filter_map(|call| call.strip_prefix("unmount ").map(str::to_owned))
        .collect()
}

/// `errno`'s words, as the system spells them.
fn os_error(errno: i32) -> String {
    io::Error::from_raw_os_error(errno).to_string()
}

/// Asserts that a retirement unmounts every filesystem mounted in the account's home, the
/// toolchain's included, the deepest first and the home itself last, and then removes the
/// home and shows the account gone; and that it leaves mounted what is not in the home: a
/// sibling home whose name starts with this one's, a path that only steps up out of the
/// home, and a mount elsewhere. Catches a removal that meets the toolchain's mount and holds
/// the account at `home` for good, an unmount of a parent before what is mounted in it, and
/// a match of the home by string prefix.
#[test]
fn a_retirement_unmounts_every_filesystem_in_the_home_deepest_first_then_removes_it() {
    let os = FakeOs::new();
    let (rig, pool, account, home) = lent("mounts-order", &os);
    let toolchain = mount_dir(&os, &home, TOOLCHAIN);
    let exec = mount_dir(&os, &home, "exec");
    os.mount(&home);
    let sibling = home.with_file_name("kbf-acct-10").join("m");
    let stepping_up = home.join("../elsewhere");
    let elsewhere = rig.dir.join("Volumes/other");
    for point in [&sibling, &stepping_up, &elsewhere] {
        os.mount(point);
    }

    let retired = pool.retire(account).unwrap();

    assert!(retired.gone.home);
    assert!(!home.exists());
    let names = |points: &[&PathBuf]| -> Vec<String> {
        points.iter().map(|p| p.display().to_string()).collect()
    };
    assert_eq!(unmounts(&os), names(&[&toolchain, &exec, &home]));
    assert_eq!(os.mounted(), [sibling, stepping_up, elsewhere]);
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
}

/// Asserts that a filesystem mounted over another at the same mount point (listed twice)
/// is unmounted twice, and the home then goes. Catches a list made unique, which leaves
/// the lower filesystem mounted and the account held.
#[test]
fn a_filesystem_mounted_over_another_is_unmounted_twice() {
    let os = FakeOs::new();
    let (_rig, pool, account, home) = lent("mounts-stacked", &os);
    let point = mount_dir(&os, &home, TOOLCHAIN);
    os.mount(&point);

    pool.retire(account).unwrap();

    let at = point.display().to_string();
    assert_eq!(unmounts(&os), [at.clone(), at]);
    assert!(os.mounted().is_empty());
    assert!(!home.exists());
}

/// Asserts that an unmount the system refuses holds the account at `home`, naming the mount
/// point and the refusal exactly, after every other filesystem of the home was unmounted
/// (a refusal does not stop the others); that the home is not removed meanwhile (the
/// removal comes after the unmounts); and that the next retirement, once the unmount is
/// taken, unmounts it and shows the account gone.
#[test]
fn a_refused_unmount_holds_the_account_at_home_and_the_next_retirement_takes_it() {
    let os = FakeOs::new();
    let (rig, mut pool, account, home) = lent("mounts-busy", &os);
    let busy = mount_dir(&os, &home, TOOLCHAIN);
    let other = mount_dir(&os, &home, "exec/.tmp/image");
    os.keep_busy(&busy);

    let first = held(pool.retire(account.clone()));

    assert_eq!(first.step, Step::Home);
    let refused = format!("unmounting {}: {}", busy.display(), os_error(libc::EBUSY));
    assert_eq!(first.why, refused);
    assert_eq!(os.mounted(), std::slice::from_ref(&busy));
    assert!(busy.is_dir(), "the home was not removed");
    assert!(other.is_dir(), "unmounted, and kept with the home");
    assert_eq!(rig.lines().last().unwrap(), "held kbf-acct-1 home");

    let freed = FakeOs::new();
    freed.mount(&busy);
    pool.os = Box::new(freed.clone());
    pool.retire(account).unwrap();
    assert_eq!(unmounts(&freed), [busy.display().to_string()]);
    assert!(!home.exists());
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
}

/// Asserts that a mount point reached through a link, or one that is not a directory, or
/// one that is not there, is never unmounted: the account is held at `home` naming each with
/// the reason, the link's target and what it holds are untouched, and the home is kept.
/// Catches an unmount through a link a job left in its home, which would reach a filesystem
/// outside the home (root unmounts by path, and `unmount` follows every link but the last).
#[test]
fn a_mount_point_through_a_link_a_file_or_nothing_is_not_unmounted() {
    let os = FakeOs::new();
    let (rig, pool, account, home) = lent("mounts-links", &os);
    let outside = rig.dir.join("Volumes");
    std::fs::create_dir_all(outside.join("Data")).unwrap();
    std::fs::create_dir_all(home.join("exec")).unwrap();
    std::os::unix::fs::symlink(&outside, home.join("exec/link")).unwrap();
    std::fs::write(home.join("exec/file"), "x").unwrap();
    let through_link = home.join("exec/link/Data");
    let at_file = home.join("exec/file");
    let missing = home.join("exec/gone");
    for point in [&through_link, &at_file, &missing] {
        os.mount(point);
    }

    let held = held(pool.retire(account));

    assert_eq!(held.step, Step::Home);
    let not_dir = |at: &Path| {
        format!(
            "{} is not a directory (a link is never followed)",
            at.display()
        )
    };
    let want = [
        format!(
            "unmounting {}: {}",
            through_link.display(),
            not_dir(&home.join("exec/link"))
        ),
        format!("unmounting {}: {}", at_file.display(), not_dir(&at_file)),
        format!(
            "unmounting {}: {}",
            missing.display(),
            os_error(libc::ENOENT)
        ),
    ];
    assert_eq!(held.why, want.join("; "));
    assert!(unmounts(&os).is_empty(), "{:?}", os.calls());
    assert!(outside.join("Data").is_dir());
    assert!(home.join("exec").is_dir(), "the home was kept");
}

/// Asserts that a home that is itself a link is refused before the mount table is read:
/// the account is held at `home` naming the link, and nothing below the link's target is
/// unmounted. Catches a home resolved through the link to a directory outside it.
#[test]
fn a_home_that_is_a_link_is_held_and_nothing_below_its_target_is_unmounted() {
    let os = FakeOs::new();
    let (rig, pool, account, home) = lent("mounts-home-link", &os);
    let target = std::fs::canonicalize(&rig.dir).unwrap().join("elsewhere");
    let point = mount_dir(&os, &target, "m");
    std::fs::remove_dir(&home).unwrap();
    std::os::unix::fs::symlink(&target, &home).unwrap();

    let held = held(pool.retire(account));

    assert_eq!(held.step, Step::Home);
    // The home is named as the account records it, not resolved: on macOS the test's
    // directory is below `/var`, a link the resolved `home` spells as `/private/var`.
    assert_eq!(
        held.why,
        format!(
            "{} is a link: nothing is unmounted through it",
            rig.home(1).display()
        )
    );
    assert!(unmounts(&os).is_empty(), "{:?}", os.calls());
    assert_eq!(os.mounted(), std::slice::from_ref(&point));
    assert!(point.is_dir());
}

/// Asserts that a mount table that cannot be read holds the account at `home` with the home
/// kept: what was not read is never taken as nothing mounted.
#[test]
fn a_mount_table_that_cannot_be_read_holds_the_account_at_home() {
    let os = FakeOs::new();
    let (_rig, pool, account, home) = lent("mounts-table", &os);
    os.fail_table();

    let held = held(pool.retire(account));

    assert_eq!(held.step, Step::Home);
    assert_eq!(
        held.why,
        "reading the mount table: the mount table cannot be read"
    );
    assert!(home.is_dir());
}

/// Asserts that a home that is not there (removed by an earlier try) has nothing to
/// unmount: the mount table is not read, and the account is shown gone.
#[test]
fn a_home_that_is_gone_has_nothing_to_unmount() {
    let os = FakeOs::new();
    let (rig, pool, account, home) = lent("mounts-gone", &os);
    std::fs::remove_dir(&home).unwrap();

    pool.retire(account).unwrap();

    assert!(
        !os.calls().iter().any(|call| call.starts_with("mounts")),
        "{:?}",
        os.calls()
    );
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
}

/// Asserts that off macOS the system's mount table is empty and an unmount is refused,
/// naming the path: the pool runs on macOS alone.
#[cfg(not(target_os = "macos"))]
#[test]
fn off_macos_the_system_lists_no_mount_and_refuses_an_unmount() {
    use crate::mac_accounts::tree::{Os as _, System};
    assert!(System.mounts().unwrap().is_empty());
    let refused = System
        .unmount(Path::new("/Users/kbf-acct-1/m"))
        .unwrap_err();
    assert_eq!(refused.kind(), io::ErrorKind::Unsupported);
    assert_eq!(
        refused.to_string(),
        "/Users/kbf-acct-1/m: no unmount off macOS"
    );
}

/// Asserts that the pool unmounts below one directory of a home on its own (a run's
/// directory, before its outputs are read), through the same calls as a retirement: the
/// filesystems at and below the directory go, the deepest first, and what is mounted elsewhere
/// in the home, or at a sibling whose name starts with the directory's, stays; a refusal is
/// named with the mount point and the others still go, and the account is not retired.
/// Catches an unmount of a mount outside the directory, one of a parent before what is
/// mounted in it, and a refusal that is dropped or that stops the other unmounts.
#[test]
fn the_pool_unmounts_below_a_directory_alone_and_names_a_refusal() {
    let os = FakeOs::new();
    let (_rig, pool, account, home) = lent("mounts-below", &os);
    let run = home.join("exec");
    let kept = [
        mount_dir(&os, &home, "elsewhere"),
        mount_dir(&os, &home, "exec-two"),
    ];
    let outer = mount_dir(&os, &home, "exec/a");
    let inner = mount_dir(&os, &home, "exec/a/b");
    let busy = mount_dir(&os, &home, "exec/c");
    os.keep_busy(&busy);

    let refused = pool.unmount_below(&run).unwrap_err();

    assert_eq!(
        refused,
        format!("unmounting {}: {}", busy.display(), os_error(libc::EBUSY))
    );
    let gone = [&inner, &outer].map(|point| point.display().to_string());
    assert_eq!(unmounts(&os)[..2], gone);
    let mut left = os.mounted();
    left.sort();
    let mut want = vec![busy, kept[0].clone(), kept[1].clone()];
    want.sort();
    assert_eq!(left, want);
    assert_eq!(pool.lent_to("job-1"), Some(account));

    let clear = FakeOs::new();
    let (_rig, pool, _account, home) = lent("mounts-below-clear", &clear);
    assert_eq!(pool.unmount_below(&home.join("exec")), Ok(()));
    assert!(unmounts(&clear).is_empty());
}
