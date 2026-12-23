//! `prepare` of a first install of the `.deb` tree on a systemd host with the crun runtime: the
//! package setup makes the accounts (`systemd-sysusers` on the staged sysusers file) and
//! `jsjob`'s subordinate id ranges below the host root, then defers `host_setup_missing` naming
//! the first piece the host lacks (`crun`, the id tools, a neighbour the flags name), with no
//! record written and no cordon. An update, an archive release and another runtime are not set
//! up. The host is a directory of the rig's tree; `systemd-sysusers` and `crun --version` are
//! answered by [`HostRunner`].

use std::cell::{Cell, RefCell};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use js_agent::CommandRunner;
use js_agent::update_hook::step::{self, Env};
use js_agent::update_hook::{Class, Done, Outcome, Reason};

use super::step_rig::{BINARY, RETRY_AFTER_SECS, Rig, Spy, UNIT, UNIT_TEXT, as_root, killable};

/// A clean image's accounts and groups.
const PASSWD: &str = "root:x:0:0:root:/root:/bin/bash\n";
const GROUP: &str = "root:x:0:\n";
/// The range a clean host gets in each file.
const FIRST_RANGE: &str = "jsjob:200000:65536\n";
/// What the staged sysusers file holds (the hook only names it to `systemd-sysusers`).
const SYSUSERS_TEXT: &str = "u jsjob - \"jobscheduler job user\" /nonexistent /usr/sbin/nologin\n";
/// Where the staged tree carries the sysusers file.
const SYSUSERS_FILE: &str = "tree/usr/lib/sysusers.d/js-agent.conf";
/// The end of the detail of every deferral for a piece the host lacks.
const WAITS: &str = ": the agent's start refuses the host without it, so the first install \
     waits for it, with the package's accounts and jsjob's subordinate ids made";
/// A refusal of the agent's start check of the neighbours, as the machine reads it.
const NO_TREES: &str = "--mount-root-ro trees=/srv/trees: /srv/trees: No such file or directory";
/// What a crun the agent takes prints on `--version`.
const CRUN_1_14: &str = "crun version 1.14.1\ncommit: abc\n";

/// The uid and gid the tests run as, which the fake `systemd-sysusers` gives `jsjob`, so that
/// the directories above the host (the test's own) are searchable by it.
fn ids() -> (u32, u32) {
    (
        rustix::process::geteuid().as_raw(),
        rustix::process::getegid().as_raw(),
    )
}

/// The host the package is set up on: a directory of the rig's tree.
pub(super) struct Host {
    root: PathBuf,
}

impl Host {
    /// A clean image: a passwd and a group with root alone, no subordinate id file, no `crun`
    /// and no id tool.
    fn clean(rig: &Rig) -> Host {
        let root = rig.tmp.path().join("host");
        fs::create_dir_all(root.join("etc")).unwrap();
        fs::create_dir_all(root.join("usr/bin")).unwrap();
        let host = Host { root };
        host.write("etc/passwd", PASSWD);
        host.write("etc/group", GROUP);
        host
    }

    /// A clean image with the distribution's `crun` and `uidmap` installed.
    pub(super) fn ready(rig: &Rig) -> Host {
        let host = Host::clean(rig);
        host.install_crun();
        host.install_uidmap();
        host
    }

    fn write(&self, file: &str, text: &str) {
        fs::write(self.root.join(file), text).unwrap();
    }

    fn text(&self, file: &str) -> Option<String> {
        fs::read_to_string(self.root.join(file)).ok()
    }

    fn crun(&self) -> PathBuf {
        self.root.join("usr/bin/crun")
    }

    /// `/usr/bin/crun`, executable.
    fn install_crun(&self) {
        fs::write(self.crun(), "crun").unwrap();
        fs::set_permissions(self.crun(), fs::Permissions::from_mode(0o755)).unwrap();
    }

    /// `newuidmap` and `newgidmap`, set-uid as the package `uidmap` installs them.
    fn install_uidmap(&self) {
        for tool in ["newuidmap", "newgidmap"] {
            let path = self.root.join("usr/bin").join(tool);
            fs::write(&path, tool).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o4755)).unwrap();
        }
    }

    /// The lines of the passwd file naming `user`.
    fn accounts(&self, user: &str) -> usize {
        let passwd = self.text("etc/passwd").unwrap_or_default();
        passwd
            .lines()
            .filter(|line| line.split(':').next() == Some(user))
            .count()
    }
}

/// The runner of the hook: `systemd-sysusers` adds `jsjob` and `jsvm` to the host's passwd and
/// group when they are not there (as the real one keeps an account that exists), `crun
/// --version` prints what `crun` holds, and everything else goes to the spy.
pub(super) struct HostRunner<'s, 'r> {
    spy: &'s Spy<'r>,
    host: &'s Host,
    /// What `crun --version` prints, or how it fails.
    crun: RefCell<Result<String, String>>,
    /// Whether `systemd-sysusers` fails.
    sysusers_fails: Cell<bool>,
    /// The calls of `systemd-sysusers` and `crun`, as `program args`.
    calls: RefCell<Vec<String>>,
}

impl<'s, 'r> HostRunner<'s, 'r> {
    pub(super) fn new(spy: &'s Spy<'r>, host: &'s Host) -> HostRunner<'s, 'r> {
        HostRunner {
            spy,
            host,
            crun: RefCell::new(Ok(CRUN_1_14.to_owned())),
            sysusers_fails: Cell::new(false),
            calls: RefCell::new(Vec::new()),
        }
    }

    /// Adds `user` with `id` to the host's passwd and group, unless the passwd names it.
    fn add(&self, user: &str, uid: u32, gid: u32) {
        if self.host.accounts(user) > 0 {
            return;
        }
        let mut passwd = self.host.text("etc/passwd").unwrap_or_default();
        passwd.push_str(&format!(
            "{user}:x:{uid}:{gid}:jobscheduler:/nonexistent:/usr/sbin/nologin\n"
        ));
        self.host.write("etc/passwd", &passwd);
        let mut group = self.host.text("etc/group").unwrap_or_default();
        group.push_str(&format!("{user}:x:{gid}:\n"));
        self.host.write("etc/group", &group);
    }

    fn calls(&self) -> Vec<String> {
        self.calls.borrow().clone()
    }
}

impl CommandRunner for HostRunner<'_, '_> {
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        if program == "systemd-sysusers" {
            self.calls
                .borrow_mut()
                .push(format!("{program} {}", args.join(" ")));
            if self.sysusers_fails.get() {
                return Err("systemd-sysusers exited with status 1".to_owned());
            }
            let (uid, gid) = ids();
            self.add("jsjob", uid, gid);
            self.add("jsvm", uid, gid);
            return Ok(String::new());
        }
        if Path::new(program) == self.host.crun() {
            self.calls
                .borrow_mut()
                .push(format!("crun {}", args.join(" ")));
            return self.crun.borrow().clone();
        }
        self.spy.run(program, args)
    }

    fn run_in(&self, program: &str, args: &[&str], env: &[(&str, &str)]) -> Result<String, String> {
        self.spy.run_in(program, args, env)
    }
}

/// Puts the package's sysusers file in the rig's staged native tree, where the `.deb` installs
/// it.
pub(super) fn stage_sysusers(rig: &Rig) {
    let path = rig.params.staged_release.join(SYSUSERS_FILE);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, SYSUSERS_TEXT).unwrap();
}

/// Makes the rig's staged release a native package tree of a `.deb`: the agent, the unit and
/// the sysusers file at the paths the package installs them.
fn stage_tree(rig: &Rig) {
    let tree = rig.params.staged_release.join("tree");
    for (file, text) in [
        (
            format!("usr/lib/systemd/system/{UNIT}"),
            UNIT_TEXT.as_bytes(),
        ),
        ("usr/bin/js-agent".to_owned(), BINARY),
    ] {
        let path = tree.join(file);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }
    stage_sysusers(rig);
}

/// A first install of the `.deb` tree on systemd with the crun runtime.
fn first_install(name: &str) -> Rig {
    let rig = Rig::first_install(name);
    stage_tree(&rig);
    rig
}

/// Runs `prepare` on `host` through `runner`, the machine having read `neighbours` from the
/// flags file.
pub(super) fn prepare(
    rig: &Rig,
    spy: &Spy<'_>,
    runner: &HostRunner<'_, '_>,
    neighbours: Option<&str>,
) -> Done {
    let env = Env {
        runner,
        neighbours,
        host_root: &runner.host.root,
        ..spy.env(rig, &as_root)
    };
    step::prepare(&env, &rig.params)
}

/// The call of `systemd-sysusers` on `rig`'s staged sysusers file below `host`.
fn sysusers_call(rig: &Rig, host: &Host) -> String {
    format!(
        "systemd-sysusers --root={} {}",
        host.root.display(),
        rig.params.staged_release.join(SYSUSERS_FILE).display()
    )
}

/// Asserts the deferral of a setup that is not complete: exit 75, `host_setup_missing`, an
/// environment matter, the retry hint and exactly `detail`; no record written and nothing
/// cordoned.
fn assert_defers(done: &Done, rig: &Rig, spy: &Spy<'_>, detail: &str) {
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::HostSetupMissing));
    assert_eq!(done.report.class, Class::Environment);
    assert_eq!(done.report.retry_after_secs, Some(RETRY_AFTER_SECS));
    assert_eq!(done.report.detail.as_deref(), Some(detail));
    assert!(!rig.record_path().exists(), "no record is written");
    assert!(
        !spy.log().iter().any(|call| call.contains("cordon")),
        "{:?}",
        spy.log()
    );
}

/// The detail of a deferral for `crun` not being at `host`'s `/usr/bin/crun`.
fn no_crun(host: &Host) -> String {
    let why = fs::metadata(host.crun()).unwrap_err();
    format!(
        "crun: {}: {why} (fix: install crun 1.14 or newer (package `crun`)){WAITS}",
        host.crun().display()
    )
}

/// Asserts that the first install on an empty host (no `jsjob`, no range, no `crun`) makes the
/// accounts through `systemd-sysusers` on the staged sysusers file and gives `jsjob` the same
/// range from 200000 in both subordinate id files, then defers (75) naming `crun`, with no
/// record written and no cordon. Catches the cycle of a new host: the deferral leaving
/// tierstore's first install without `jsjob`'s ranges.
#[test]
fn an_empty_host_gets_the_accounts_and_the_range_and_waits_for_crun() {
    let rig = first_install("hook-package-empty");
    let host = Host::clean(&rig);
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, None);
    assert_defers(&done, &rig, &spy, &no_crun(&host));
    assert_eq!(runner.calls(), [sysusers_call(&rig, &host)]);
    assert_eq!(host.accounts("jsjob"), 1);
    assert_eq!(host.accounts("jsvm"), 1);
    assert_eq!(host.text("etc/subuid").as_deref(), Some(FIRST_RANGE));
    assert_eq!(host.text("etc/subgid").as_deref(), Some(FIRST_RANGE));
}

/// Asserts that a second run on the host the first left changes nothing: `systemd-sysusers`
/// runs again (it keeps the accounts), no second account and no second range line, and the
/// same deferral. Catches a range appended on every retry hostkeeper makes.
#[test]
fn a_second_run_changes_nothing() {
    let rig = first_install("hook-package-again");
    let host = Host::clean(&rig);
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let first = prepare(&rig, &spy, &runner, None);
    let files = ["etc/passwd", "etc/group", "etc/subuid", "etc/subgid"].map(|f| host.text(f));
    let again = prepare(&rig, &spy, &runner, None);
    assert_eq!(again, first);
    assert_defers(&again, &rig, &spy, &no_crun(&host));
    assert_eq!(
        ["etc/passwd", "etc/group", "etc/subuid", "etc/subgid"].map(|f| host.text(f)),
        files
    );
    assert_eq!(host.accounts("jsjob"), 1);
    assert_eq!(runner.calls().len(), 2);
}

/// Asserts that a host with everything (`crun` 1.14, `newuidmap` and `newgidmap`, the mount
/// root there) passes: the accounts and the range are made, `crun --version` is run, and the
/// step ends as a first install does, its record written. The host has no scratch filesystem,
/// no cgroup tree and no AppArmor profile below its root, which the package itself brings: none
/// is looked for. Catches a setup that waits for what only the package's install provides.
#[test]
fn a_host_with_crun_uidmap_and_the_mount_root_passes_without_the_scratch_filesystem() {
    let rig = first_install("hook-package-ready");
    let host = Host::ready(&rig);
    assert!(!host.root.join("var/lib/js-agent/scratch").exists());
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, None);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(done.report.reason, None);
    assert!(rig.record_path().exists());
    assert_eq!(
        runner.calls(),
        [sysusers_call(&rig, &host), "crun --version".to_owned()]
    );
    assert_eq!(host.text("etc/subuid").as_deref(), Some(FIRST_RANGE));
    assert_eq!(host.text("etc/subgid").as_deref(), Some(FIRST_RANGE));
}

/// Asserts that a range the host has (a hand-made one, by the job user's uid, its file without
/// a final newline) is kept byte for byte, and the other file, which has none, gets a block
/// past it. Catches a setup that rewrites a host's existing range.
#[test]
fn a_range_the_host_has_is_kept_byte_for_byte() {
    let rig = first_install("hook-package-kept");
    let host = Host::ready(&rig);
    let (uid, gid) = ids();
    host.write(
        "etc/passwd",
        &format!("{PASSWD}jsjob:x:{uid}:{gid}:hand made:/nonexistent:/usr/sbin/nologin\n"),
    );
    host.write("etc/subuid", &format!("{uid}:200000:65536"));
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, None);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        host.text("etc/subuid").as_deref(),
        Some(format!("{uid}:200000:65536").as_str())
    );
    assert_eq!(
        host.text("etc/subgid").as_deref(),
        Some("jsjob:265536:65536\n")
    );
    assert_eq!(host.accounts("jsjob"), 1);
}

/// Asserts that a range too small, and one from 0, are not taken for the job user's: each file
/// gets a proper range past them, the bad lines kept. Catches a setup that leaves a range the
/// agent's start check refuses.
#[test]
fn a_range_too_small_or_from_0_gets_a_proper_one() {
    let rig = first_install("hook-package-bad-range");
    let host = Host::ready(&rig);
    host.write("etc/subuid", "jsjob:200000:1000\n");
    host.write("etc/subgid", "jsjob:0:65536\n");
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, None);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        host.text("etc/subuid").as_deref(),
        Some("jsjob:200000:1000\njsjob:201000:65536\n")
    );
    assert_eq!(
        host.text("etc/subgid").as_deref(),
        Some("jsjob:0:65536\njsjob:201000:65536\n")
    );
}

/// Asserts that a first install whose flags name a mount root that is not there (tierstore not
/// installed yet) still gets the accounts and the range, and then defers naming the mount root
/// as the neighbours check refused it. Catches the neighbours check deferring the install
/// before the accounts are made, which keeps tierstore's first install from finding them.
#[test]
fn a_missing_mount_root_still_gets_the_accounts_and_the_range_and_is_named() {
    let rig = first_install("hook-package-no-trees");
    let host = Host::ready(&rig);
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, Some(NO_TREES));
    assert_defers(&done, &rig, &spy, &format!("{NO_TREES}{WAITS}"));
    assert_eq!(host.accounts("jsjob"), 1);
    assert_eq!(host.text("etc/subuid").as_deref(), Some(FIRST_RANGE));
    assert_eq!(host.text("etc/subgid").as_deref(), Some(FIRST_RANGE));
}

/// Asserts the order of the pieces the host lacks: `crun` first (with the id tools and the mount
/// root missing too), then a `crun` older than 1.14, then `newuidmap`, then the mount root.
/// Catches a deferral that names a later piece while an earlier one is missing.
#[test]
fn the_first_missing_piece_is_named_crun_then_its_version_then_uidmap_then_the_mount_root() {
    let rig = first_install("hook-package-order");
    let host = Host::clean(&rig);
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, Some(NO_TREES));
    assert_defers(&done, &rig, &spy, &no_crun(&host));

    host.install_crun();
    *runner.crun.borrow_mut() = Ok("crun version 1.13\n".to_owned());
    let done = prepare(&rig, &spy, &runner, Some(NO_TREES));
    let old = "crun version: crun 1.13 is older than 1.14 (fix: install crun 1.14 or newer \
               (package `crun`))";
    assert_defers(&done, &rig, &spy, &format!("{old}{WAITS}"));

    *runner.crun.borrow_mut() = Ok(CRUN_1_14.to_owned());
    let done = prepare(&rig, &spy, &runner, Some(NO_TREES));
    let tools = "newuidmap: not found in the system program directories (fix: install the \
                 package `uidmap`)";
    assert_defers(&done, &rig, &spy, &format!("{tools}{WAITS}"));

    host.install_uidmap();
    let done = prepare(&rig, &spy, &runner, Some(NO_TREES));
    assert_defers(&done, &rig, &spy, &format!("{NO_TREES}{WAITS}"));
    assert_eq!(host.text("etc/subuid").as_deref(), Some(FIRST_RANGE));
}

/// Asserts that the host certificate is judged after the package setup: a host that has every
/// piece but no certificate named gets the accounts and the range, then defers
/// `join_token_missing`. Catches an install that waits for its identity before making what
/// tierstore's install needs.
#[test]
fn the_host_certificate_is_judged_after_the_package_setup() {
    let rig = first_install("hook-package-no-identity");
    let host = Host::ready(&rig);
    let mut spy = Spy::new(&rig);
    spy.host_identity = None;
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, None);
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::JoinTokenMissing));
    assert_eq!(host.text("etc/subuid").as_deref(), Some(FIRST_RANGE));
    assert!(!rig.record_path().exists());
}

/// Asserts that an update is not set up: no `systemd-sysusers`, no range, no `crun` looked at,
/// and a refusal of the neighbours check defers it before anything is read or written (exactly
/// the update's text). Catches a setup that changes the accounts of a running host.
#[test]
fn an_update_makes_no_account_or_range() {
    let rig = Rig::new("hook-package-update");
    stage_tree(&rig);
    let host = Host::clean(&rig);
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, Some(NO_TREES));
    let detail = format!(
        "{NO_TREES}: the agent does not start on the flags of {} without it, so the update \
         waits for it and nothing is stopped",
        rig.params.flags_file.display()
    );
    assert_defers(&done, &rig, &spy, &detail);
    assert!(spy.log().is_empty(), "nothing is read: {:?}", spy.log());
    let done = prepare(&rig, &spy, &runner, None);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert!(runner.calls().is_empty(), "{:?}", runner.calls());
    assert_eq!(host.text("etc/subuid"), None);
    assert_eq!(host.text("etc/subgid"), None);
    assert_eq!(host.text("etc/passwd").as_deref(), Some(PASSWD));
}

/// Asserts that a first install of an archive release (no `tree/`, so no sysusers file) and one
/// of another runtime are not set up: the neighbours check defers them first, as an update, and
/// without it they go on with no account, range or `crun` looked at. Catches a setup run on a
/// release that is not the `.deb`'s.
#[test]
fn an_archive_release_and_another_runtime_are_not_set_up() {
    let archive = Rig::first_install("hook-package-archive");
    let mut docker = first_install("hook-package-docker");
    docker.params.settings.runtime = "docker".to_owned();
    for rig in [&archive, &docker] {
        let host = Host::clean(rig);
        let spy = Spy::new(rig);
        let runner = HostRunner::new(&spy, &host);
        let done = prepare(rig, &spy, &runner, Some(NO_TREES));
        assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
        assert!(
            done.report.detail.as_deref().is_some_and(
                |detail| detail.ends_with("so the update waits for it and nothing is stopped")
            ),
            "{done:?}"
        );
        let done = prepare(rig, &spy, &runner, None);
        assert_eq!(done.outcome, Outcome::Success, "{done:?}");
        assert!(runner.calls().is_empty(), "{:?}", runner.calls());
        assert_eq!(host.text("etc/subuid"), None);
    }
}

/// Asserts that a `systemd-sysusers` that fails defers naming the call and its error, before
/// any range is written. Catches a range given to an account that was never made.
#[test]
fn a_sysusers_failure_defers_before_any_range() {
    let rig = first_install("hook-package-sysusers-fails");
    let host = Host::ready(&rig);
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    runner.sysusers_fails.set(true);
    let done = prepare(&rig, &spy, &runner, None);
    let detail = format!(
        "{}: systemd-sysusers exited with status 1: the package's accounts are not made",
        sysusers_call(&rig, &host)
    );
    assert_defers(&done, &rig, &spy, &detail);
    assert_eq!(host.text("etc/subuid"), None);
    assert_eq!(host.text("etc/subgid"), None);
}

/// Asserts that a host with no free block of ids below 2^32 defers with the postinst's words
/// and nothing is written. Catches a range that wraps past 2^32.
#[test]
fn no_free_block_of_ids_defers_naming_it() {
    let rig = first_install("hook-package-full");
    let host = Host::ready(&rig);
    host.write("etc/subuid", "other:200000:4294767296\n");
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, None);
    let detail = "no free block of 65536 ids below 2^32 for jsjob in /etc/subuid and \
                  /etc/subgid; add one, or the agent will not start";
    assert_defers(&done, &rig, &spy, detail);
    assert_eq!(
        host.text("etc/subuid").as_deref(),
        Some("other:200000:4294767296\n")
    );
    assert_eq!(host.text("etc/subgid"), None);
}

/// Asserts that a staged `.deb` tree without its sysusers file fails `bad_artifact`, naming the
/// file, with nothing run. Catches a release that installs without making its accounts.
#[test]
fn a_staged_tree_without_the_sysusers_file_is_a_bad_artifact() {
    let rig = first_install("hook-package-no-sysusers");
    fs::remove_file(rig.params.staged_release.join(SYSUSERS_FILE)).unwrap();
    let host = Host::ready(&rig);
    let spy = Spy::new(&rig);
    let runner = HostRunner::new(&spy, &host);
    let done = prepare(&rig, &spy, &runner, None);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::BadArtifact));
    assert_eq!(
        done.report.detail,
        Some(format!(
            "{}: the staged package carries no sysusers file",
            rig.params.staged_release.join(SYSUSERS_FILE).display()
        ))
    );
    assert!(runner.calls().is_empty());
    assert_eq!(host.text("etc/subuid"), None);
}

/// The lines of `text` that give `jsjob` a range.
fn ranges(text: Option<String>) -> Vec<String> {
    text.unwrap_or_default()
        .lines()
        .filter(|line| line.starts_with("jsjob:"))
        .map(str::to_owned)
        .collect()
}

/// Asserts that a first install killed at any point and run again ends as one that was never
/// killed: success, its record written, one account and one range in each subordinate id
/// file. A kill between the two files' writes leaves the second file the next free block (the
/// first file's new range is in its way), as the postinst's rules give it; at every other
/// point both files hold the first block. Catches a change made without a kill point before
/// it, and a rerun that duplicates what a killed run wrote.
#[test]
fn a_setup_killed_at_any_point_and_run_again_ends_as_an_uninterrupted_one() {
    let base = first_install("hook-package-sweep-base");
    let base_host = Host::ready(&base);
    let base_spy = Spy::new(&base);
    let base_runner = HostRunner::new(&base_spy, &base_host);
    base.kill.disarm();
    assert_eq!(
        prepare(&base, &base_spy, &base_runner, None).outcome,
        Outcome::Success
    );
    let points = base.kill.points();
    // The point before the sysusers run, and one before each range written, at least.
    assert!(points >= 3, "{points}");
    let mut moved = 0;
    for k in 1..=points {
        let rig = first_install(&format!("hook-package-sweep-{k}"));
        let host = Host::ready(&rig);
        rig.kill.arm(k);
        {
            let spy = Spy::new(&rig);
            let runner = HostRunner::new(&spy, &host);
            assert!(
                killable(|| prepare(&rig, &spy, &runner, None)).is_none(),
                "{k}"
            );
        }
        rig.kill.disarm();
        let spy = Spy::new(&rig);
        let runner = HostRunner::new(&spy, &host);
        let done = prepare(&rig, &spy, &runner, None);
        assert_eq!(
            done.outcome,
            Outcome::Success,
            "killed at point {k}: {done:?}"
        );
        assert!(rig.record_path().exists(), "killed at point {k}");
        assert_eq!(host.accounts("jsjob"), 1, "killed at point {k}");
        assert_eq!(host.accounts("jsvm"), 1, "killed at point {k}");
        assert_eq!(
            ranges(host.text("etc/subuid")),
            ["jsjob:200000:65536"],
            "killed at point {k}"
        );
        let subgid = ranges(host.text("etc/subgid"));
        if subgid == ["jsjob:265536:65536"] {
            moved += 1;
        } else {
            assert_eq!(subgid, ["jsjob:200000:65536"], "killed at point {k}");
        }
    }
    assert_eq!(moved, 1, "one point lies between the two files' writes");
}
