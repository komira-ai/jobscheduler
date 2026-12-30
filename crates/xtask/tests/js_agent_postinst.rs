//! The postinst of the js-agent .deb (`packaging/js-agent/deb/postinst`), run as dpkg runs it,
//! under `sh` with `DPKG_ROOT` naming a scratch root: it makes the job user through
//! `systemd-sysusers` (a `host-shim` stand-in that adds the account, as the real one does from
//! the package's sysusers file) and gives the user a subordinate uid and gid range in each file
//! that has none, which the agent's own start check then accepts. Only the stand-in is on its
//! `PATH`, so the script runs no other program.
#![cfg(target_os = "linux")]

mod crun_host;
#[path = "js_agent_postinst/slice.rs"]
mod slice;

use std::path::{Path, PathBuf};
use std::process::Command;

use crun_host::{SHIM, esc, install_program, profile_env, real, repo, rule};
use js_agent::update_hook::step::give_ranges;
use xtask::channels::check::job_user_refusals;

const POSTINST: &str = "packaging/js-agent/deb/postinst";
/// The account `systemd-sysusers` makes from the package's sysusers file, at the uid it picks.
const JSJOB: &str = "jsjob:x:998:998:jobscheduler job user:/nonexistent:/usr/sbin/nologin\n";
/// A clean image's accounts and groups.
const PASSWD: &str =
    "root:x:0:0:root:/root:/bin/bash\nnobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n";
const GROUP: &str = "root:x:0:\nnogroup:x:65534:\n";
/// The range a clean image gets in each file.
const FIRST_FREE: &str = "jsjob:200000:65536\n";
/// What the postinst says when no block of ids is free.
const NO_ROOM: &str = "js-agent: no free block of 65536 ids below 2^32 for jsjob in /etc/subuid and /etc/subgid; add one, or the agent will not start\n";

/// A scratch root with the stand-in for `systemd-sysusers`.
struct Rig {
    _scratch: js_testkit::dir::TestDir,
    root: PathBuf,
    shim: PathBuf,
}

/// How a run of the postinst ended.
#[derive(Debug, PartialEq, Eq)]
struct Run {
    code: i32,
    stderr: String,
    calls: Vec<String>,
}

impl Rig {
    /// A root holding a clean image's passwd and group, the subid files `subuid` and `subgid`
    /// (none when `None`), and a `systemd-sysusers` that adds [`JSJOB`] to the passwd and exits
    /// `sysusers_code`.
    fn new(
        name: &str,
        subuid: Option<&str>,
        subgid: Option<&str>,
        sysusers_code: u8,
        sysusers_adds: &str,
    ) -> Rig {
        let scratch = js_testkit::dir::TestDir::under(
            std::env::temp_dir(),
            &format!("xtask-postinst-{name}"),
        );
        let root = scratch.join("root");
        let shim = scratch.join("shim");
        std::fs::create_dir_all(root.join("etc")).expect("etc");
        std::fs::create_dir_all(&shim).expect("shim");
        install_program(Path::new(SHIM), &shim.join("systemd-sysusers"));
        let rig = Rig {
            root,
            shim,
            _scratch: scratch,
        };
        rig.write("etc/passwd", PASSWD);
        rig.write("etc/group", GROUP);
        if let Some(text) = subuid {
            rig.write("etc/subuid", text);
        }
        if let Some(text) = subgid {
            rig.write("etc/subgid", text);
        }
        let passwd = rig.root.join("etc/passwd");
        let effects = if sysusers_adds.is_empty() {
            Vec::new()
        } else {
            vec![format!(
                "append={}={}",
                passwd.display(),
                esc(sysusers_adds)
            )]
        };
        let answers = rule(
            "systemd-sysusers",
            &format!("--root={} js-agent.conf", rig.root.display()),
            sysusers_code,
            "",
            &effects,
        );
        std::fs::write(rig.shim.join("answers"), format!("{answers}\n")).expect("answers");
        rig
    }

    /// A clean image: no subid file, and `systemd-sysusers` adds the account.
    fn clean(name: &str) -> Rig {
        Rig::new(name, None, None, 0, JSJOB)
    }

    fn write(&self, rel: &str, text: &str) {
        std::fs::write(self.root.join(rel), text).expect("write");
    }

    fn text(&self, rel: &str) -> Option<String> {
        std::fs::read_to_string(self.root.join(rel)).ok()
    }

    /// Runs the postinst with `arg` as dpkg does, `DPKG_ROOT` naming the root.
    fn run(&self, arg: &str) -> Run {
        let out = Command::new(real("sh"))
            .arg(repo(POSTINST))
            .arg(arg)
            .env_clear()
            .env("PATH", &self.shim)
            .env("HOST_SHIM_DIR", &self.shim)
            .env("DPKG_ROOT", &self.root)
            .envs(profile_env())
            .output()
            .expect("run sh");
        let calls = std::fs::read_to_string(self.shim.join("calls")).unwrap_or_default();
        Run {
            code: out.status.code().expect("an exit code"),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            calls: calls.lines().map(str::to_owned).collect(),
        }
    }

    /// The call the postinst makes of the stand-in.
    fn sysusers_call(&self) -> String {
        format!(
            "systemd-sysusers --root={} js-agent.conf",
            self.root.display()
        )
    }

    /// A run that exits 0, says nothing and calls `systemd-sysusers` once.
    fn ok(&self) -> Run {
        Run {
            code: 0,
            stderr: String::new(),
            calls: vec![self.sysusers_call()],
        }
    }
}

/// Asserts a clean image gets the account and the first free block in both files, after which
/// the agent's own start check finds nothing missing about the job user or its ranges, and that
/// a second run (a reinstall, an upgrade) changes nothing.
///
/// Catches a postinst that makes no range, one in one file only, or one the agent does not
/// accept; and one that adds a second range at every configure.
#[test]
fn a_clean_image_gets_the_job_user_and_a_range_the_agent_accepts_once() {
    let rig = Rig::clean("clean");
    assert_eq!(rig.job_user_refusals(), rig.missing_all());
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(rig.text("etc/subuid").as_deref(), Some(FIRST_FREE));
    assert_eq!(rig.text("etc/subgid").as_deref(), Some(FIRST_FREE));
    assert_eq!(rig.job_user_refusals(), Vec::<String>::new());
    // The stand-in adds the account again on the second run; the real one does not, and the
    // ranges, which this asserts, are what the postinst writes itself.
    rig.write("etc/passwd", &format!("{PASSWD}{JSJOB}"));
    assert_eq!(rig.run("configure").code, 0);
    assert_eq!(rig.text("etc/subuid").as_deref(), Some(FIRST_FREE));
    assert_eq!(rig.text("etc/subgid").as_deref(), Some(FIRST_FREE));
}

impl Rig {
    /// The agent's start check of the root, as `check-apt` reads it.
    fn job_user_refusals(&self) -> Vec<String> {
        job_user_refusals(&self.root)
    }

    /// The agent's refusal of a root with no job user.
    fn missing_all(&self) -> Vec<String> {
        vec![format!(
            "the agent's start check refuses the host: job user: no user \"jsjob\" in {}/etc/passwd (fix: create the account (`useradd --system --no-create-home --shell /usr/sbin/nologin jsjob`))",
            self.root.display()
        )]
    }
}

/// Asserts a range the host gives the job user already is kept, file by file: the one the setup
/// script wrote on one host and an operator copied to others, one named by the user's uid,
/// and one of more ids than the agent needs; a file that lacks one gets a block clear of the
/// other file's range.
///
/// Catches a postinst that overwrites or adds to a host's working range.
#[test]
fn a_range_the_host_has_already_is_kept_and_only_a_file_without_one_gets_a_block() {
    for (name, subuid, subgid) in [
        (
            "kept-copied",
            "jsjob:296608:65536\n",
            "jsjob:296608:65536\n",
        ),
        ("kept-by-uid", "998:300000:65536\n", "998:300000:65536\n"),
        (
            "kept-larger",
            "jsjob:100000:1000000\n",
            "jsjob:100000:65536\n",
        ),
    ] {
        let rig = Rig::new(name, Some(subuid), Some(subgid), 0, JSJOB);
        assert_eq!(rig.run("configure"), rig.ok(), "{name}");
        assert_eq!(rig.text("etc/subuid").as_deref(), Some(subuid), "{name}");
        assert_eq!(rig.text("etc/subgid").as_deref(), Some(subgid), "{name}");
        assert_eq!(rig.job_user_refusals(), Vec::<String>::new(), "{name}");
    }
    // subgid has the copied range, subuid none: subuid gets the first block clear of both.
    let rig = Rig::new("one-file", Some(""), Some("jsjob:200000:65536\n"), 0, JSJOB);
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(
        rig.text("etc/subuid").as_deref(),
        Some("jsjob:265536:65536\n")
    );
    assert_eq!(
        rig.text("etc/subgid").as_deref(),
        Some("jsjob:200000:65536\n")
    );
    assert_eq!(rig.job_user_refusals(), Vec::<String>::new());
}

/// Asserts what is not a range the agent accepts is not kept as one: too few ids, a first id of
/// 0, a range that passes 2^32, ids that are not numbers, a line of more than three fields (a
/// fourth, or an empty one after a final `:`) and another user's range. The new
/// block is clear of every one of them that is a range.
///
/// Catches a postinst that reads a range the agent would refuse as the job user's.
#[test]
fn a_range_the_agent_would_refuse_is_not_taken_for_one() {
    let subuid = "jsjob:200000:65535\njsjob:0:65536\njsjob:4294967295:65536\njsjob:x:y\njsjob:100000:65536:extra\njsjob:100000:65536:\nalice:300000:65536\n";
    let rig = Rig::new("refused-ranges", Some(subuid), None, 0, JSJOB);
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(
        rig.text("etc/subuid"),
        Some(format!("{subuid}jsjob:365536:65536\n"))
    );
    assert_eq!(
        rig.text("etc/subgid").as_deref(),
        Some("jsjob:365536:65536\n")
    );
    assert_eq!(rig.job_user_refusals(), Vec::<String>::new());
}

/// Asserts the block is the first from 200000 that overlaps no range of either file and holds
/// no uid and no gid: each of those moves it past itself, in whatever order they come, and a
/// number with leading zeros is read as decimal, not octal.
///
/// Catches a block that overlaps another user's range (two users would share host ids) or a
/// host account's id, and the shell reading `0200000` as an octal number.
#[test]
fn the_block_overlaps_no_range_uid_or_gid_of_the_host() {
    let subuid = "bob:265536:65536\n";
    let subgid = "alice:0200000:065536\n";
    let rig = Rig::new("clear", Some(subuid), Some(subgid), 0, JSJOB);
    rig.write(
        "etc/passwd",
        &format!("{PASSWD}carol:x:331100:331100::/home/carol:/bin/bash\n"),
    );
    rig.write("etc/group", &format!("{GROUP}dave:x:396600:\n"));
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(
        rig.text("etc/subuid"),
        Some(format!("{subuid}jsjob:396601:65536\n"))
    );
    assert_eq!(
        rig.text("etc/subgid"),
        Some(format!("{subgid}jsjob:396601:65536\n"))
    );
    // An id just past a block and a range that ends where the block starts do not move it.
    let rig = Rig::new("touching", Some("bob:100000:100000\n"), Some(""), 0, JSJOB);
    rig.write(
        "etc/passwd",
        &format!("{PASSWD}carol:x:265536:265536::/home/carol:/bin/bash\n"),
    );
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(
        rig.text("etc/subgid").as_deref(),
        Some("jsjob:200000:65536\n")
    );
}

/// A host of [`SAME_HOSTS`]: a name, the lines after a clean image's passwd and group, and the
/// subid files (`None`: not there).
type SameHost = (
    &'static str,
    &'static str,
    &'static str,
    Option<&'static str>,
    Option<&'static str>,
);

/// The hosts the postinst and the update hook's copy of its rules are run on.
const SAME_HOSTS: &[SameHost] = &[
    ("clean", JSJOB, "", None, None),
    (
        "kept-copied",
        JSJOB,
        "",
        Some("jsjob:296608:65536\n"),
        Some("jsjob:296608:65536\n"),
    ),
    (
        "kept-by-uid",
        JSJOB,
        "",
        Some("998:300000:65536\n"),
        Some("998:300000:65536\n"),
    ),
    (
        "one-file",
        JSJOB,
        "",
        Some(""),
        Some("jsjob:200000:65536\n"),
    ),
    (
        "refused",
        JSJOB,
        "",
        Some(
            "jsjob:200000:65535\njsjob:0:65536\njsjob:4294967295:65536\njsjob:x:y\njsjob:100000:65536:extra\njsjob:100000:65536:\nalice:300000:65536\n",
        ),
        None,
    ),
    (
        "clear",
        "jsjob:x:998:998:jobscheduler job user:/nonexistent:/usr/sbin/nologin\ncarol:x:331100:331100::/home/carol:/bin/bash\n",
        "dave:x:396600:\n",
        Some("bob:265536:65536\n"),
        Some("alice:0200000:065536\n"),
    ),
    (
        "touching",
        "carol:x:265536:265536::/home/carol:/bin/bash\n",
        "",
        Some("bob:100000:100000\n"),
        Some(""),
    ),
    ("last-block", JSJOB, "", Some("big:1:4294901759\n"), None),
    ("no-room", JSJOB, "", Some("big:1:4294901760\n"), Some("")),
    ("open-end", JSJOB, "", Some("alice:100000:65536"), None),
    (
        "passwd-open-end",
        "jsjob:x:998:998:jobscheduler job user:/nonexistent:/usr/sbin/nologin",
        "",
        Some("998:300000:65536\n"),
        None,
    ),
    ("open-end-no-owner", JSJOB, "", Some(":200000:65536"), None),
    ("ended-no-owner", JSJOB, "", Some(":200000:65536\n"), None),
    (
        "long-numbers",
        JSJOB,
        "",
        Some("a:00000000000200000:65536\nb:12345678901:1\n"),
        None,
    ),
    (
        "carriage-returns",
        JSJOB,
        "",
        Some("jsjob:200000:65536\r\n"),
        Some("jsjob:200000:65536\r\n"),
    ),
];

/// Asserts that the update hook's copy of the postinst's range rules (`prepare` of a first
/// install gives the job user its ranges with them, `give_ranges`) leaves every subid file as
/// the postinst does, byte for byte, on the same hosts: a clean one, ranges kept by name and
/// by uid, ranges the agent refuses, blocks moved past ranges, uids and gids, the block at
/// 2^32 and none left, last lines without a newline (one with no first field, which the shell
/// skips), numbers with leading zeros or too many digits, and lines ending in a carriage
/// return.
///
/// Catches the two copies drifting apart: a first install whose ranges differ from those a
/// forced install's postinst would give the same host.
#[test]
fn the_hooks_ranges_are_the_postinsts_on_the_same_hosts() {
    for &(name, passwd, group, subuid, subgid) in SAME_HOSTS {
        let rig = Rig::new(&format!("same-{name}"), subuid, subgid, 0, "");
        rig.write("etc/passwd", &format!("{PASSWD}{passwd}"));
        rig.write("etc/group", &format!("{GROUP}{group}"));
        let hook = js_testkit::dir::TestDir::under(
            std::env::temp_dir(),
            &format!("xtask-hook-ranges-{name}"),
        );
        let etc = hook.join("etc");
        std::fs::create_dir_all(&etc).expect("etc");
        for file in ["passwd", "group", "subuid", "subgid"] {
            if let Some(text) = rig.text(&format!("etc/{file}")) {
                std::fs::write(etc.join(file), text).expect("write");
            }
        }
        assert_eq!(rig.run("configure").code, 0, "{name}");
        let given = give_ranges(hook.path(), &|| {});
        assert_eq!(given.is_ok(), name != "no-room", "{name}: {given:?}");
        for file in ["etc/subuid", "etc/subgid"] {
            assert_eq!(
                std::fs::read_to_string(hook.join(file)).ok(),
                rig.text(file),
                "{name}: {file}"
            );
        }
    }
}

/// Asserts the boundary at 2^32: a block that ends exactly there is taken, and when none fits
/// the postinst writes nothing, says why on standard error and still exits 0, so the agent's
/// start check names the missing range.
///
/// Catches a range that passes 2^32 (which the agent refuses) and an install that fails over a
/// host whose ids are all taken.
#[test]
fn a_block_ends_at_most_at_2_to_the_32_and_none_left_is_a_warning() {
    let rig = Rig::new("last-block", Some("big:1:4294901759\n"), None, 0, JSJOB);
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(
        rig.text("etc/subgid").as_deref(),
        Some("jsjob:4294901760:65536\n")
    );
    assert_eq!(rig.job_user_refusals(), Vec::<String>::new());

    let rig = Rig::new("no-room", Some("big:1:4294901760\n"), Some(""), 0, JSJOB);
    let run = rig.run("configure");
    assert_eq!(
        run,
        Run {
            code: 0,
            stderr: NO_ROOM.to_owned(),
            calls: vec![rig.sysusers_call()],
        }
    );
    assert_eq!(
        rig.text("etc/subuid").as_deref(),
        Some("big:1:4294901760\n")
    );
    assert_eq!(rig.text("etc/subgid").as_deref(), Some(""));
}

/// Asserts a subid file whose last line has no newline gets one before the new line, so the
/// host's last range is not joined to the job user's.
///
/// Catches `alice:100000:65536jsjob:...`, which loses alice's range.
#[test]
fn a_file_without_a_final_newline_keeps_its_last_line() {
    let rig = Rig::new(
        "open-end",
        Some("alice:100000:65536"),
        Some("alice:100000:65536\n"),
        0,
        JSJOB,
    );
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(
        rig.text("etc/subuid").as_deref(),
        Some("alice:100000:65536\njsjob:200000:65536\n")
    );
    assert_eq!(
        rig.text("etc/subgid").as_deref(),
        Some("alice:100000:65536\njsjob:200000:65536\n")
    );
}

/// Asserts the account is found by its line in passwd when that line is the last and has no
/// newline: a range named by its uid is then the job user's.
///
/// Catches a last passwd line that the read loop drops.
#[test]
fn the_job_users_uid_is_read_from_a_last_line_without_newline() {
    let rig = Rig::new(
        "passwd-open-end",
        Some("998:300000:65536\n"),
        Some("998:300000:65536\n"),
        0,
        "",
    );
    rig.write("etc/passwd", &format!("{PASSWD}{}", JSJOB.trim_end()));
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(
        rig.text("etc/subuid").as_deref(),
        Some("998:300000:65536\n")
    );
}

/// Asserts the steps the postinst acts at: `configure` and the three abort steps that put a
/// configured package back each make the account and the ranges; any other argument does
/// nothing at all.
///
/// Catches a postinst that runs at no step, or at one where dpkg does not expect it to change
/// the system.
#[test]
fn only_configure_and_the_abort_steps_act() {
    for arg in [
        "configure",
        "abort-upgrade",
        "abort-deconfigure",
        "abort-remove",
    ] {
        let rig = Rig::clean(arg);
        assert_eq!(rig.run(arg), rig.ok(), "{arg}");
        assert_eq!(rig.text("etc/subuid").as_deref(), Some(FIRST_FREE), "{arg}");
    }
    for arg in ["triggered", ""] {
        let rig = Rig::clean(&format!("other-{arg}"));
        assert_eq!(
            rig.run(arg),
            Run {
                code: 0,
                stderr: String::new(),
                calls: Vec::new()
            },
            "{arg}"
        );
        assert_eq!(rig.text("etc/subuid"), None, "{arg}");
        assert_eq!(rig.text("etc/subgid"), None, "{arg}");
    }
}

/// Asserts a `systemd-sysusers` that fails fails the postinst (dpkg then leaves the package
/// unconfigured and apt says so) and no range is written for an account that was not made.
///
/// Catches a postinst that goes on, or exits 0, when the account could not be made.
#[test]
fn a_sysusers_failure_fails_the_postinst_before_any_range() {
    let rig = Rig::new("sysusers-fails", None, None, 1, "");
    let run = rig.run("configure");
    assert_eq!(run.code, 1);
    assert_eq!(run.calls, [rig.sysusers_call()]);
    assert_eq!(rig.text("etc/subuid"), None);
    assert_eq!(rig.text("etc/subgid"), None);
}

/// The VM store of the amd64 package, as the package lays it out under a root: two of its files
/// and the package's `SHA256SUMS` of them.
const STORE_FILES: [(&str, &str); 2] = [
    ("var/lib/js-vm/bin/jailer", "jailer, released"),
    ("var/lib/js-vm/base/vmlinux", "vmlinux, built"),
];

impl Rig {
    /// Lays the VM store's files and their `SHA256SUMS` under the root, as the amd64 package
    /// with the VM files does, and puts the host's `sha256sum` where the postinst finds it.
    fn with_store(&self) {
        let mut sums = String::new();
        for (rel, text) in STORE_FILES {
            let path = self.root.join(rel);
            std::fs::create_dir_all(path.parent().expect("parent")).expect("store dir");
            std::fs::write(&path, text).expect("store file");
            let digest = hex::encode(<sha2::Sha256 as sha2::Digest>::digest(text.as_bytes()));
            let in_store = rel.strip_prefix("var/lib/js-vm/").expect("in the store");
            sums.push_str(&format!("{digest}  {in_store}\n"));
        }
        std::fs::create_dir_all(self.root.join("usr/share/js-agent/vm")).expect("sums dir");
        self.write("usr/share/js-agent/vm/SHA256SUMS", &sums);
        install_program(&real("sha256sum"), &self.shim.join("sha256sum"));
    }

    /// Runs the postinst with `arg` and gives its exit code and what it printed on stdout.
    fn run_stdout(&self, arg: &str) -> (i32, String) {
        let out = Command::new(real("sh"))
            .arg(repo(POSTINST))
            .arg(arg)
            .env_clear()
            .env("PATH", &self.shim)
            .env("HOST_SHIM_DIR", &self.shim)
            .env("DPKG_ROOT", &self.root)
            .envs(profile_env())
            .output()
            .expect("run sh");
        (
            out.status.code().expect("an exit code"),
            String::from_utf8_lossy(&out.stdout).into_owned(),
        )
    }
}

/// Asserts that on `configure` the postinst of a package that carries the VM files checks every
/// store file against the package's `SHA256SUMS`: an intact store passes, and a changed or a
/// missing file fails the install, `sha256sum` naming it; and that the abort steps check
/// nothing. (A package without `SHA256SUMS`, arm64's, checks nothing: every other test here runs
/// with no `sha256sum` on the `PATH` and exits 0.)
///
/// Catches an amd64 install that leaves a store the agent's start check or a VM would trip on,
/// and an abort step that fails on a store a failed upgrade left half written.
#[test]
fn configure_checks_the_vm_store_against_the_packaged_sums() {
    let rig = Rig::clean("vm-store");
    rig.with_store();
    assert_eq!(rig.run("configure"), rig.ok());

    rig.write("var/lib/js-vm/bin/jailer", "another jailer");
    let (code, stdout) = rig.run_stdout("configure");
    assert_eq!((code, stdout.as_str()), (1, "bin/jailer: FAILED\n"));
    let (code, _) = rig.run_stdout("abort-upgrade");
    assert_eq!(code, 0);

    let rig = Rig::clean("vm-store-missing");
    rig.with_store();
    std::fs::remove_file(rig.root.join("var/lib/js-vm/base/vmlinux")).expect("remove");
    let (code, stdout) = rig.run_stdout("configure");
    assert_eq!(code, 1);
    assert!(
        stdout.contains("base/vmlinux: FAILED open or read"),
        "{stdout}"
    );
}

/// The postinst is the package's own file: the test runs the text `release deb` packs, and it
/// holds the line the build's check of an amd64 package with the VM files looks for.
#[test]
fn the_postinst_run_here_is_the_one_the_package_carries() {
    assert_eq!(
        std::fs::read_to_string(repo(POSTINST)).expect("postinst"),
        xtask::release::deb::POSTINST
    );
    assert!(
        xtask::release::deb::POSTINST
            .lines()
            .any(|line| line.trim() == js_vm_image::payload::SUMS_CHECK)
    );
    assert!(Path::new(SHIM).is_file());
}

/// Where an old node holds the ordering drop-in of the agent's unit, below the root.
const DROPIN: &str = "etc/systemd/system/js-agent-crun.service.d/20-tierstore-fs.conf";

/// The text of the old ordering drop-in written by a held operator step: the one text the
/// postinst removes.
const OLD_DROPIN: &str = "# /etc/systemd/system/js-agent-crun.service.d/20-tierstore-fs.conf, written by one_service_window --step finish
# (tools/held/tierstore/one_service_window) after the node's switch to tierstore as one service. js-agent opens each --mount-root when
# it starts and exits 2 when the directory is missing, so the unit starts after the node's tierstore, which serves the mount at
# /run/tierstore/fs. Both instances are named: only the one whose marker /var/lib/tierstore/run-<x> exists starts. Wants=, not
# Requires=: Requires= would stop or restart the agent whenever tierstore stops or restarts, and an agent stop drains its jobs.
[Unit]
After=tierstore@a.service tierstore@b.service
Wants=tierstore@a.service tierstore@b.service
";

/// What `systemctl` is on the postinst's `PATH`.
#[derive(Clone, Copy)]
enum Systemctl {
    /// None: a host without systemd's tools.
    Absent,
    /// A stand-in that answers `daemon-reload` with this exit code.
    Exits(u8),
}

impl Rig {
    /// The root's drop-in directory of the agent's unit, holding `text` at [`DROPIN`] and a
    /// drop-in of another writer beside it; the host's `sha256sum` and `rm` where the postinst
    /// finds them, and `systemctl` as `systemctl` says.
    fn with_dropin(&self, text: &str, systemctl: Systemctl) {
        let dir = self.root.join(DROPIN).parent().expect("dir").to_owned();
        std::fs::create_dir_all(&dir).expect("drop-in dir");
        self.write(DROPIN, text);
        std::fs::write(dir.join("10-other.conf"), OTHER_DROPIN).expect("other");
        self.with_tools(systemctl);
    }

    /// The host's `sha256sum` and `rm` on the postinst's `PATH`, and `systemctl` as `systemctl`
    /// says.
    fn with_tools(&self, systemctl: Systemctl) {
        install_program(&real("sha256sum"), &self.shim.join("sha256sum"));
        install_program(&real("rm"), &self.shim.join("rm"));
        if let Systemctl::Exits(code) = systemctl {
            install_program(Path::new(SHIM), &self.shim.join("systemctl"));
            let answers = std::fs::read_to_string(self.shim.join("answers")).expect("answers");
            let reload = rule("systemctl", "daemon-reload", code, "", &[]);
            std::fs::write(self.shim.join("answers"), format!("{answers}{reload}\n"))
                .expect("answers");
        }
    }

    /// The drop-in's full path, as the postinst names it.
    fn dropin_path(&self) -> String {
        self.root.join(DROPIN).display().to_string()
    }

    /// Forgets the calls of the runs so far.
    fn forget_calls(&self) {
        let _ = std::fs::remove_file(self.shim.join("calls"));
    }

    /// The text of the other writer's drop-in beside [`DROPIN`].
    fn other_dropin(&self) -> Option<String> {
        self.text("etc/systemd/system/js-agent-crun.service.d/10-other.conf")
    }

    /// What the postinst says when it removes the old drop-in.
    fn removed(&self) -> String {
        format!(
            "js-agent: removed {}, the old ordering drop-in written by a held operator step\n",
            self.dropin_path()
        )
    }

    /// What the postinst says when it leaves the drop-in because its text is `text`.
    fn left(&self, text: &str) -> String {
        format!(
            "js-agent: left {} in place: its text is not the old ordering drop-in's (sha256 {})\n",
            self.dropin_path(),
            crun_host::sha(text)
        )
    }
}

/// A drop-in of the agent's unit that another writer placed beside the old one.
const OTHER_DROPIN: &str = "[Service]\nEnvironment=OTHER=1\n";

/// Asserts that `configure` removes the drop-in when it holds exactly the old ordering
/// drop-in's bytes, says so on standard error, then runs `systemctl daemon-reload` once and
/// exits 0; that it leaves the drop-in's directory and the other drop-in in it; and that a second
/// run finds nothing, says nothing and runs no `systemctl`.
///
/// Catches a postinst that leaves the old ordering on a host it should take over, removes more
/// than that one file, or reloads systemd at every install.
#[test]
fn configure_removes_the_old_ordering_drop_in_and_reloads_systemd_once() {
    let rig = Rig::clean("dropin-removed");
    rig.with_dropin(OLD_DROPIN, Systemctl::Exits(0));
    assert_eq!(
        rig.run("configure"),
        Run {
            code: 0,
            stderr: rig.removed(),
            calls: vec![rig.sysusers_call(), "systemctl daemon-reload".to_owned()],
        }
    );
    assert_eq!(rig.text(DROPIN), None);
    assert!(rig.root.join(DROPIN).parent().expect("dir").is_dir());
    assert_eq!(rig.other_dropin().as_deref(), Some(OTHER_DROPIN));

    rig.forget_calls();
    rig.write("etc/passwd", &format!("{PASSWD}{JSJOB}"));
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(rig.text(DROPIN), None);
    assert_eq!(rig.other_dropin().as_deref(), Some(OTHER_DROPIN));
}

/// Asserts that a drop-in at that path with any other text (the old text with one byte more or
/// less, another line, an edited line, an empty file) is left byte for byte, that the postinst
/// names it by its SHA-256 on standard error, runs no `systemctl` and exits 0, and that a second
/// run does the same.
///
/// Catches a postinst that removes a file it did not write (an operator's edit), or matches the
/// old text loosely (without its last newline, or by its first lines), and one that fails the
/// install over a file it leaves.
#[test]
fn a_drop_in_with_any_other_text_is_left_and_named_by_its_digest() {
    let edited = OLD_DROPIN.replace("Wants=", "Requires=");
    let cases = [
        ("short", OLD_DROPIN.trim_end().to_owned()),
        ("longer", format!("{OLD_DROPIN}\n")),
        ("more", format!("{OLD_DROPIN}After=network.target\n")),
        ("edited", edited),
        ("empty", String::new()),
    ];
    for (name, text) in cases {
        let rig = Rig::clean(&format!("dropin-left-{name}"));
        rig.with_dropin(&text, Systemctl::Exits(0));
        for run in 1..=2 {
            rig.forget_calls();
            rig.write("etc/passwd", PASSWD);
            assert_eq!(
                rig.run("configure"),
                Run {
                    code: 0,
                    stderr: rig.left(&text),
                    calls: vec![rig.sysusers_call()],
                },
                "{name}, run {run}"
            );
            assert_eq!(rig.text(DROPIN).as_deref(), Some(text.as_str()), "{name}");
            assert_eq!(rig.other_dropin().as_deref(), Some(OTHER_DROPIN), "{name}");
        }
    }
}

/// Asserts that a host with no drop-in at that path (no drop-in directory, or one without the
/// file) changes nothing there, says nothing, runs no `systemctl` and exits 0.
///
/// Catches a postinst that fails, or reloads systemd, on every host that never had the old
/// ordering.
#[test]
fn no_drop_in_changes_nothing_and_runs_no_systemctl() {
    let rig = Rig::clean("dropin-no-dir");
    rig.with_tools(Systemctl::Exits(0));
    assert_eq!(rig.run("configure"), rig.ok());
    assert!(!rig.root.join("etc/systemd").exists());

    let rig = Rig::clean("dropin-no-file");
    rig.with_dropin(OLD_DROPIN, Systemctl::Exits(0));
    std::fs::remove_file(rig.root.join(DROPIN)).expect("remove");
    assert_eq!(rig.run("configure"), rig.ok());
    assert_eq!(rig.other_dropin().as_deref(), Some(OTHER_DROPIN));
}

/// Asserts that a link or a directory at the drop-in's path is left, named as no regular file,
/// even when the link points at a file with the old text, and that the postinst runs no
/// `systemctl` and exits 0.
///
/// Catches a postinst that removes a link an operator placed (the old step wrote a file), or
/// fails the install over a path it cannot hash.
#[test]
fn a_link_or_a_directory_at_the_drop_ins_path_is_left() {
    let rig = Rig::clean("dropin-link");
    rig.with_dropin(OLD_DROPIN, Systemctl::Exits(0));
    let target = rig.root.join("etc/old-ordering.conf");
    std::fs::write(&target, OLD_DROPIN).expect("target");
    std::fs::remove_file(rig.root.join(DROPIN)).expect("remove");
    std::os::unix::fs::symlink(&target, rig.root.join(DROPIN)).expect("link");
    assert_eq!(
        rig.run("configure"),
        Run {
            code: 0,
            stderr: not_regular_of(&rig),
            calls: vec![rig.sysusers_call()],
        }
    );
    assert!(rig.root.join(DROPIN).is_symlink());
    assert_eq!(
        rig.text("etc/old-ordering.conf").as_deref(),
        Some(OLD_DROPIN)
    );

    let rig = Rig::clean("dropin-dir");
    rig.with_tools(Systemctl::Exits(0));
    std::fs::create_dir_all(rig.root.join(DROPIN)).expect("dir");
    let run = rig.run("configure");
    assert_eq!(
        (run.code, run.stderr.as_str()),
        (0, not_regular_of(&rig).as_str())
    );
    assert!(rig.root.join(DROPIN).is_dir());
}

/// What the postinst says of a path at the drop-in's place that is no regular file.
fn not_regular_of(rig: &Rig) -> String {
    format!(
        "js-agent: left {} in place: it is not a regular file\n",
        rig.dropin_path()
    )
}

/// Asserts that once the old drop-in is removed, a `systemctl daemon-reload` that fails, or no
/// `systemctl` at all, leaves the install going on: the file is gone, standard error says what
/// was not done, and the postinst exits 0.
///
/// Catches an install that fails over a reload, which restarts nothing and which systemd does at
/// its next reload anyway.
#[test]
fn a_failed_or_absent_systemctl_leaves_the_install_going_on() {
    let rig = Rig::clean("dropin-reload-fails");
    rig.with_dropin(OLD_DROPIN, Systemctl::Exits(1));
    assert_eq!(
        rig.run("configure"),
        Run {
            code: 0,
            stderr: format!(
                "{}js-agent: systemctl daemon-reload failed; systemd reads the units again at its next reload\n",
                rig.removed()
            ),
            calls: vec![rig.sysusers_call(), "systemctl daemon-reload".to_owned()],
        }
    );
    assert_eq!(rig.text(DROPIN), None);

    let rig = Rig::clean("dropin-no-systemctl");
    rig.with_dropin(OLD_DROPIN, Systemctl::Absent);
    assert_eq!(
        rig.run("configure"),
        Run {
            code: 0,
            stderr: format!(
                "{}js-agent: no systemctl to reload systemd's units\n",
                rig.removed()
            ),
            calls: vec![rig.sysusers_call()],
        }
    );
    assert_eq!(rig.text(DROPIN), None);
}

/// Asserts that the abort steps, which put a configured package back, leave the old drop-in: only
/// `configure` takes it over.
///
/// Catches a postinst that changes the agent's ordering while dpkg undoes a failed upgrade.
#[test]
fn only_configure_removes_the_old_drop_in() {
    for arg in ["abort-upgrade", "abort-deconfigure", "abort-remove"] {
        let rig = Rig::clean(&format!("dropin-{arg}"));
        rig.with_dropin(OLD_DROPIN, Systemctl::Exits(0));
        assert_eq!(rig.run(arg), rig.ok(), "{arg}");
        assert_eq!(rig.text(DROPIN).as_deref(), Some(OLD_DROPIN), "{arg}");
    }
}
