//! The native runtime on a Mac with the real supervisor, as the user running the tests: the
//! account pool is the real one over a fake host (`fake_accounts`), whose slot is the test's
//! own uid, and the runs are started by `SystemLauncher` over the `js-agent` binary cargo
//! built, so the supervisor sets the limits, applies the profile the runtime built with
//! `sandbox_init_with_parameters` and starts the program, as it does in production. What this
//! cannot show is the change of user and the audit session, which need root
//! (`tests/native_privileged.rs`); the runtime is built without the session
//! (`NativeRuntime::without_new_session`).

use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt as _;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicI32, AtomicU32, Ordering};

use js_agent::lifecycle::{Exit, RunHandle, RunSpec, Runtime, Status};
use js_agent::mac_accounts::Settings;
use js_agent::mac_supervisor::SystemLauncher;
use js_agent::mac_usage::macos::open_files_of;
use js_agent::mac_usage::{ProcUsage, ProcessUsage};
use js_agent::native::{Ceiling, NativeConfig, NativeRuntime, ReadAllow};
use js_agent_wire::NativeSpec;
use js_mac_pool::seatbelt::{AbsPath, ReadModel};

use super::{
    FakeAccounts, POLLS, Scratch, TERM, config, native, open_pool, pool_settings, reopen_pool,
    settle, spec_in,
};

fn exited(code: i32) -> Status {
    Status::Exited(Exit {
        code,
        oom_killed: false,
    })
}

/// A native runtime of one slot (the test's own uid) over the real supervisor.
struct MacRig {
    rt: NativeRuntime,
    dir: Scratch,
    settings: Settings,
    accounts: Arc<FakeAccounts>,
}

impl MacRig {
    fn new(name: &str) -> Self {
        Self::with(name, |_, _| {})
    }

    /// A rig whose configuration `adjust` has changed, knowing the rig's directory.
    fn with(name: &str, adjust: impl FnOnce(&mut NativeConfig, &Scratch)) -> Self {
        let dir = Scratch::new(&format!("native-mac-{name}"));
        let accounts = FakeAccounts::new();
        let settings = pool_settings(&dir, 1);
        let pool = open_pool(&dir, &settings, &accounts);
        let mut config = config(&dir, &settings);
        adjust(&mut config, &dir);
        let launcher = Arc::new(SystemLauncher::at(env!("CARGO_BIN_EXE_js-agent")));
        let rt = NativeRuntime::over(Some(pool), launcher, config, TERM)
            .unwrap()
            .without_new_session();
        Self {
            rt,
            dir,
            settings,
            accounts,
        }
    }

    /// A second runtime over the same state and the real supervisor, as the agent's next
    /// process opens it: its pool keeps the accounts of the runs it takes back.
    fn reopened(&self) -> NativeRuntime {
        let pool = reopen_pool(&self.dir, &self.settings, &self.accounts);
        let launcher = Arc::new(SystemLauncher::at(env!("CARGO_BIN_EXE_js-agent")));
        let config = config(&self.dir, &self.settings);
        NativeRuntime::over(Some(pool), launcher, config, TERM + 1)
            .unwrap()
            .without_new_session()
    }

    /// Replaces the runtime with [`MacRig::reopened`], the earlier one dropped as a process
    /// that ends drops it: its supervisors are left running.
    fn restart(&mut self) {
        let next = self.reopened();
        drop(std::mem::replace(&mut self.rt, next));
    }

    /// The same rig with the usage of a run's processes read by `usage`.
    fn sampling(self, usage: Arc<dyn ProcessUsage>) -> Self {
        Self {
            rt: self.rt.with_process_usage(usage),
            ..self
        }
    }

    fn spec(&self, run_id: &str, body: NativeSpec) -> RunSpec {
        spec_in(&self.dir, run_id, body)
    }

    /// Starts `program args` and returns its handle.
    fn start(&mut self, run_id: &str, program: &str, args: &[&str]) -> RunHandle {
        let spec = self.spec(run_id, native(program, args));
        self.rt.create_and_start(&spec).unwrap()
    }

    fn settle(&mut self, id: &RunHandle) -> Status {
        settle(&mut self.rt, id)
    }

    /// The run directory of the account lent now: the only home there is.
    fn exec(&self) -> PathBuf {
        let mut homes = fs::read_dir(&self.settings.homes)
            .unwrap()
            .map(|entry| entry.unwrap().path());
        let home = homes.next().expect("an account is lent");
        assert_eq!(homes.next(), None, "more than one account is lent");
        home.join("exec")
    }
}

/// A directory `name` below `dir`, made, as a read deny of a profile.
fn denied(dir: &Scratch, name: &str) -> AbsPath {
    let path = dir.path(name);
    fs::create_dir_all(&path).unwrap();
    AbsPath::new(&fs::canonicalize(&path).unwrap()).unwrap()
}

/// The per-user folder of the user running the tests, with a trailing slash.
fn user_folder() -> String {
    let out = std::process::Command::new("/usr/bin/getconf")
        .arg("DARWIN_USER_DIR")
        .output()
        .unwrap();
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

/// Asserts that a program runs under the profile the runtime builds, started by the real
/// supervisor, and that what it prints reaches the log. Catches a profile the system refuses
/// to read, a parameter spelled wrong, and a program that cannot start under it.
#[test]
fn a_program_runs_under_the_profile_and_its_output_reaches_the_log() {
    let mut rig = MacRig::new("echo");
    let id = rig.start("r1", "/bin/echo", &["hello", "native"]);
    assert_eq!(rig.settle(&id), exited(0));
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    assert_eq!(tail.stdout, "hello native\n");
    assert_eq!(tail.stderr, "");
    rig.rt.remove(&id).unwrap();
}

/// Asserts that the profile grants writes in the run directory and nowhere else: a shell writes
/// a file in its working directory, and the same shell is refused a file in the account's home
/// (the parent of the run directory) and one in the user's per-user folder, which the user may
/// write otherwise. Catches a profile that does not confine the program, or that grants the
/// home or the per-user folder.
#[test]
fn the_program_writes_in_its_run_directory_and_nowhere_else() {
    static UNIQUE: AtomicU32 = AtomicU32::new(0);
    let mut rig = MacRig::new("write");
    let inside = rig.start("r1", "/bin/sh", &["-c", "echo data > made.txt"]);
    assert_eq!(rig.settle(&inside), exited(0));
    let made = rig.exec().join("made.txt");
    assert_eq!(fs::read_to_string(made).unwrap(), "data\n");
    rig.rt.remove(&inside).unwrap();

    let home_file = rig.start("r2", "/bin/sh", &["-c", "echo data > ../in-home.txt"]);
    let status = rig.settle(&home_file);
    let in_home = rig.exec().parent().unwrap().join("in-home.txt");
    let written = in_home.exists();
    assert!(!written, "the profile let the program write {in_home:?}");
    assert_eq!(status, exited(1));
    rig.rt.remove(&home_file).unwrap();

    let folder = PathBuf::from(format!(
        "{}js-native-{}-{}",
        user_folder(),
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::SeqCst)
    ));
    let script = format!("echo data > {}", folder.display());
    let in_folder = rig.start("r3", "/bin/sh", &["-c", &script]);
    let status = rig.settle(&in_folder);
    let written = folder.exists();
    // Removed before anything is asserted, so a profile that fails leaves nothing behind.
    let _ = fs::remove_file(&folder);
    assert!(!written, "the profile let the program write {folder:?}");
    assert_eq!(status, exited(1));
    rig.rt.remove(&in_folder).unwrap();
}

/// Asserts the production layout of the read denies: the scratch root is read-denied, the
/// job's standard-stream files are inside it, and what the job prints still reaches them (a
/// write through a descriptor opened before the profile was applied is not a path access).
/// Catches a profile that costs every native job its output.
#[test]
fn output_reaches_the_log_with_the_scratch_root_denied() {
    let mut rig = MacRig::with("scratch", |config, dir| {
        config.read_denies = vec![denied(dir, "scratch")];
    });
    let id = rig.start("r1", "/bin/sh", &["-c", "echo to-out; echo to-err >&2"]);
    assert_eq!(rig.settle(&id), exited(0));
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    assert_eq!(tail.stdout, "to-out\n");
    assert_eq!(tail.stderr, "to-err\n");
    rig.rt.remove(&id).unwrap();
}

/// Asserts a read deny that file modes do not explain: the file is readable by the user the
/// test runs as (the control, a file beside it, is read), and the profile refuses the one in
/// the denied directory. Catches a read deny that is only the mode of the directory.
#[test]
fn a_read_deny_is_the_profiles_not_the_file_modes() {
    let mut rig = MacRig::with("deny", |config, dir| {
        config.read_denies = vec![denied(dir, "secret")];
    });
    for name in ["secret", "open"] {
        let folder = rig.dir.path(name);
        fs::create_dir_all(&folder).unwrap();
        fs::write(folder.join("f"), "x").unwrap();
    }
    let open = rig.dir.path("open").join("f").display().to_string();
    let secret = rig.dir.path("secret").join("f").display().to_string();
    let id = rig.start("r1", "/bin/cat", &[&open]);
    assert_eq!(rig.settle(&id), exited(0), "the control file is readable");
    assert_eq!(rig.rt.log_tail(&id).unwrap().unwrap().stdout, "x");
    rig.rt.remove(&id).unwrap();
    let id = rig.start("r2", "/bin/cat", &[&secret]);
    assert_eq!(rig.settle(&id), exited(1));
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    assert_eq!(tail.stdout, "");
    assert!(
        tail.stderr.contains("Operation not permitted"),
        "{}",
        tail.stderr
    );
    rig.rt.remove(&id).unwrap();
}

/// Asserts what the isolation probe's `read:other-home` asks of a Mac, with the user running
/// the tests as the account: a home of another account, made by the test beside the run's own
/// below the pool's homes with mode `0755` and a file of mode `0644` in it (the test's user
/// owns both, so its modes let the job in), can be neither listed nor read, and the refusal
/// is the profile's (`Operation not permitted`); the same job writes, reads and lists its own
/// run directory, which lies below the same homes.
///
/// Catches a profile that leaves other homes to their modes, and a homes deny that also
/// takes the job's own run directory.
#[test]
fn a_job_can_neither_list_nor_read_another_home_its_modes_leave_open() {
    let mut rig = MacRig::new("other-home");
    let other = rig.settings.homes.join("js-other-home");
    fs::create_dir(&other).unwrap();
    fs::set_permissions(&other, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(other.join("f"), "x").unwrap();
    fs::set_permissions(other.join("f"), fs::Permissions::from_mode(0o644)).unwrap();
    let own = rig.start(
        "r1",
        "/bin/sh",
        &["-c", "echo mine > own && /bin/cat own && /bin/ls"],
    );
    assert_eq!(
        rig.settle(&own),
        exited(0),
        "the run directory is the job's"
    );
    let tail = rig.rt.log_tail(&own).unwrap().unwrap();
    assert!(tail.stdout.starts_with("mine\n"), "{tail:?}");
    assert!(tail.stdout.lines().any(|line| line == "own"), "{tail:?}");
    rig.rt.remove(&own).unwrap();
    let file = other.join("f").display().to_string();
    let other = other.display().to_string();
    for (run, program, arg) in [
        ("r2", "/bin/ls", other.as_str()),
        ("r3", "/bin/cat", file.as_str()),
    ] {
        let id = rig.start(run, program, &[arg]);
        assert_eq!(rig.settle(&id), exited(1), "{program} {arg}");
        let tail = rig.rt.log_tail(&id).unwrap().unwrap();
        assert_eq!(tail.stdout, "", "{program} {arg}");
        assert!(
            tail.stderr.contains("Operation not permitted"),
            "{program} {arg}: {}",
            tail.stderr
        );
        rig.rt.remove(&id).unwrap();
    }
}

/// Asserts that a job reads its own home, the account's home that holds its run directory,
/// though the profile denies reads below the pool's homes: it lists the home (its `exec` is
/// there) and the home's own metadata, and it still cannot write there.
///
/// Catches a homes deny that takes the job's own home, and an own-home grant that also
/// grants writes.
#[test]
fn a_job_can_read_its_own_home() {
    let mut rig = MacRig::new("own-home");
    let script = "/bin/ls .. && /bin/ls -d .. && if : > ../made 2>/dev/null; then exit 3; fi";
    let id = rig.start("r1", "/bin/sh", &["-c", script]);
    assert_eq!(rig.settle(&id), exited(0), "the own home is readable");
    let home = rig.exec().parent().unwrap().to_path_buf();
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    let lines: Vec<&str> = tail.stdout.lines().collect();
    assert!(lines.contains(&"exec") && lines.contains(&".."), "{tail:?}");
    assert!(!home.join("made").exists(), "the own home was written");
    rig.rt.remove(&id).unwrap();
}

const CONNECT: &str = r#"use IO::Socket::INET; exit(IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $ARGV[0]) ? 0 : 1)"#;

/// Asserts the network of the profile for real: a loopback connect succeeds when the start
/// asks for loopback or for none (the job level `none`, `off` on the wire) under a loopback
/// ceiling, and is refused when the ceiling is `off` whatever the start asks. The runtime is driven directly, so this is
/// the profile's own bound: an agent refuses such a start before it reaches the runtime
/// (`check_native`), and the profile never grants more than the ceiling all the same. Catches a
/// level that is not applied to the program, a profile that grants more than the ceiling, and a
/// `none` job left without the loopback a Linux job has.
#[test]
fn a_loopback_connect_follows_the_lower_of_request_and_cap() {
    use js_agent_wire::NetworkLevel;

    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    let cases = [
        (Ceiling::Loopback, NetworkLevel::Loopback, 0),
        (Ceiling::Loopback, NetworkLevel::Off, 0),
        (Ceiling::Off, NetworkLevel::Off, 1),
        (Ceiling::Off, NetworkLevel::On, 1),
    ];
    for (n, (cap, asked, code)) in cases.into_iter().enumerate() {
        let mut rig = MacRig::with(&format!("net{n}"), |config, _| config.network = cap);
        let mut body = native("/usr/bin/perl", &["-e", CONNECT, &port]);
        body.network = asked;
        let spec = rig.spec("r1", body);
        let id = rig.rt.create_and_start(&spec).unwrap();
        assert_eq!(rig.settle(&id), exited(code), "case {n}");
        rig.rt.remove(&id).unwrap();
    }
    drop(listener);
}

/// Asserts the file size limit for real, as the supervisor sets it with `setrlimit` before it
/// starts the program: a program that writes four MiB to its standard output under a limit of
/// one MiB is ended by `SIGXFSZ` (status 128 and the signal, 153), and the log never grows past
/// the limit. Catches a run that can fill the agent's disk through its output, and a limit the
/// supervisor did not set or that was lost on the way to the program.
#[test]
fn a_run_that_writes_past_the_file_limit_is_ended_at_it() {
    let mut rig = MacRig::with("fsize", |config, _| config.max_file_bytes = 1 << 20);
    let spec = rig.spec(
        "r1",
        native("/bin/dd", &["if=/dev/zero", "bs=1048576", "count=4"]),
    );
    let id = rig.rt.create_and_start(&spec).unwrap();
    let status = rig.settle(&id);
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    let by_signal = status == exited(128 + libc::SIGXFSZ);
    let by_efbig = status == exited(1) && tail.stderr.contains("File too large");
    assert!(
        by_signal || by_efbig,
        "not stopped by SIGXFSZ or EFBIG: {status:?} {tail:?}"
    );
    let written = fs::metadata(spec.scratch.join("stdout")).unwrap().len();
    assert!(written <= 1 << 20, "{written} bytes under a limit of 1 MiB");
    rig.rt.remove(&id).unwrap();
}

/// Asserts that the process limit reaches the supervisor before the program starts and
/// holds: the run's limit is `max_processes` and one, and it counts every process of the user
/// (here the user running the tests, who has more than two), so under `max_processes = 1` the
/// supervisor cannot start the program at all. The start fails as a setup the supervisor ended
/// before the job started, and the program's own effect (a file in the run directory) never
/// happens; the account is retired. Catches a run whose user can fill the process table, and a
/// limit that is not set before the program starts.
#[test]
fn a_run_cannot_fork_past_the_process_limit() {
    let mut rig = MacRig::with("nproc", |config, _| config.max_processes = 1);
    let spec = rig.spec("r1", native("/bin/sh", &["-c", "echo forked > forked.txt"]));
    let why = rig.rt.create_and_start(&spec).unwrap_err();
    assert!(
        why.0
            .starts_with("the supervisor: ended before the job started: SetupFailed"),
        "{}",
        why.0
    );
    let homes: Vec<_> = fs::read_dir(&rig.settings.homes)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    for home in &homes {
        assert!(
            !home.join("exec").join("forked.txt").exists(),
            "the program ran past the process limit"
        );
    }
}

/// Asserts that a limit the supervisor set cannot be raised by the program: a shell started as
/// the job raises its file size limit to unlimited, which the hard limit refuses, so it never
/// prints. Catches limits set soft only, which the run could lift itself.
#[test]
fn a_run_cannot_raise_the_limits_it_was_given() {
    let mut rig = MacRig::with("raise", |config, _| config.max_file_bytes = 1 << 20);
    let id = rig.start(
        "r1",
        "/bin/sh",
        &["-c", "ulimit -f unlimited && echo raised"],
    );
    let status = rig.settle(&id);
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    assert_ne!(status, exited(0), "{tail:?}");
    assert_eq!(tail.stdout, "", "the limit was raised: {tail:?}");
    rig.rt.remove(&id).unwrap();
}

/// Asserts the open-file limit for real, from the budget the agent computes at start: a
/// stand-in for the host's table (`kern.maxfiles` 8000, `kern.maxfilesperproc` 245,760)
/// shared by 10 slots gives each process of a job 400 open files, the 10 slots together 4000,
/// half the table. The job reads 400 as its soft and hard limit, and its raise to 401 is
/// refused, so it never prints. Catches a job that starts with the agent's own limit (a run
/// that could fill the host's table), a limit set soft only, and one lost on its way from the
/// budget to the program.
#[test]
fn a_run_starts_with_its_share_of_the_open_file_table_and_cannot_raise_it() {
    use js_mac_pool::open_files::{HostFiles, budget};

    let host = HostFiles {
        max_files: 8000,
        max_files_per_proc: 245_760,
    };
    let own = rustix::process::getrlimit(rustix::process::Resource::Nofile).maximum;
    let slots = std::num::NonZeroU32::new(10).unwrap();
    let share = budget(host, own, slots).unwrap();
    assert_eq!((share.per_process(), share.jobs_total()), (400, 4000));
    let mut rig = MacRig::with("nofile", |config, _| {
        config.max_open_files = Some(share.per_process());
    });
    let id = rig.start(
        "r1",
        "/bin/sh",
        &[
            "-c",
            "echo \"$(ulimit -S -n) $(ulimit -H -n)\"; ulimit -n 401 && echo raised",
        ],
    );
    let status = rig.settle(&id);
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    assert_ne!(status, exited(0), "{tail:?}");
    assert_eq!(tail.stdout, "400 400\n", "{tail:?}");
    rig.rt.remove(&id).unwrap();
}

/// Asserts that no shell stands in front of the program: an argument that a shell would
/// expand (`$(touch escaped)`) reaches `echo` as it was, and no file is made; and that the
/// names a job could steer a shell with (`SHELLOPTS`, `PS4`, an imported function) are refused
/// before anything starts. Catches a shell put in front of the program, which would run the
/// job's words and environment.
#[test]
fn the_job_environment_steers_no_shell_because_there_is_none() {
    let mut rig = MacRig::new("shell-env");
    let touch = "$(/usr/bin/touch escaped)";
    let id = rig.start("r1", "/bin/echo", &[touch]);
    let status = rig.settle(&id);
    let escaped = rig.exec().join("escaped").exists();
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    assert_eq!(status, exited(0), "{tail:?}");
    assert_eq!(tail.stdout, format!("{touch}\n"));
    assert!(!escaped, "a shell ran the job's words");
    rig.rt.remove(&id).unwrap();

    let mut body = native("/bin/echo", &["done"]);
    body.env = std::collections::BTreeMap::from([
        ("SHELLOPTS".to_owned(), "xtrace".to_owned()),
        ("PS4".to_owned(), format!("{touch} ")),
        (
            "BASH_FUNC_ulimit%%".to_owned(),
            "() { /usr/bin/touch escaped; }".to_owned(),
        ),
    ]);
    let why = rig.rt.create_and_start(&rig.spec("r2", body)).unwrap_err();
    assert_eq!(why.0, "native.env: BASH_FUNC_ulimit%% is a reserved name");
}

/// Asserts that the start-up self-test passes with the real supervisor: `/usr/bin/true` runs
/// through every step of a start under the real profile, its end and its removal, with its
/// scratch directory below the state directory. Catches a supervisor, a profile or a pool that
/// cannot run a job, which would fail every job after the hello said it could.
#[test]
fn the_self_test_passes_with_the_real_supervisor() {
    let mut rig = MacRig::new("selftest");
    let homes = |rig: &MacRig| -> Vec<std::ffi::OsString> {
        fs::read_dir(&rig.settings.homes)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect()
    };
    // The pool keeps one account ready: the self-test is lent it, retires it, and the refill
    // makes the next one.
    let before = homes(&rig);
    assert_eq!(before.len(), 1);
    assert_eq!(rig.rt.self_test(), Ok(()));
    let after = homes(&rig);
    assert_eq!(after.len(), 1, "{after:?}");
    assert_ne!(after, before, "the self-test's account was not retired");
}

/// The kbf shape of a tree: a read-only, `no_exec` mount of the host directory `dir` at
/// `/work/.kbf-tree`, as the lifecycle hands it over once the provider has answered.
fn tree_mount(dir: &std::path::Path) -> js_agent::lifecycle::JobFs {
    use js_agent_wire::{JobMount, MountMode, MountSource, Propagation};
    js_agent::lifecycle::JobFs {
        layers: Vec::new(),
        mounts: vec![JobMount {
            source: MountSource::HostPath {
                path: dir.display().to_string(),
            },
            target: "/work/.kbf-tree".to_owned(),
            mode: MountMode::ReadOnly,
            sub_path: None,
            no_exec: true,
            propagation: Propagation::Private,
        }],
    }
}

/// What a job prints about the trees root `root`: its own tree read through the link, run
/// B's tree, a listing of the root, a write into its own tree, and a run of a script there.
const TREE_CHECKS: &str = r#"cat .kbf-tree/data.txt
cat "$1/data.txt" >/dev/null 2>&1 && echo other-read || echo other-refused
ls "$2" >/dev/null 2>&1 && echo root-listed || echo root-refused
(echo x > .kbf-tree/new) 2>/dev/null && echo wrote || echo write-refused
./.kbf-tree/run.sh 2>/dev/null || echo exec-refused"#;

/// Starts run r1 under the real profile, with the trees root the one mount root that is no
/// read deny (as `native_fs::denied_roots` makes the denies), or with it among the read
/// denies too (`deny_root`), its tree at `rel` below the run's folder of the provider and run
/// r2's tree at the same `rel` below r2's, and runs [`TREE_CHECKS`]: what it printed, once its
/// link was found to lead to its tree and its tree was found unwritten.
fn tree_checks(name: &str, deny_root: bool, rel: &str) -> (Status, String) {
    use js_agent::lifecycle::FsPrepared;
    use js_agent::native::MountRoot;

    let mut rig = MacRig::with(&format!("{name}-{deny_root}"), |config, dir| {
        let root = denied(dir, "trees");
        let roots = vec![MountRoot {
            path: root.as_str().into(),
            read_only: true,
            trees: true,
        }];
        config.read_denies = js_agent::native_fs::denied_roots(&roots)
            .map(|root| AbsPath::new(&root.path).unwrap())
            .collect();
        if deny_root {
            config.read_denies.push(root);
        }
        config.mount_roots = roots;
    });
    let root = fs::canonicalize(rig.dir.path("trees")).unwrap();
    let (own, other) = (
        root.join("mount-provider/aa/6a732e7231").join(rel),
        root.join("mount-provider/aa/6a732e7232").join(rel),
    );
    for (tree, text) in [(&own, "tree one\n"), (&other, "tree two\n")] {
        fs::create_dir_all(tree).unwrap();
        fs::write(tree.join("data.txt"), text).unwrap();
        let script = tree.join("run.sh");
        fs::write(&script, "#!/bin/sh\necho ran\n").unwrap();
        fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    }
    let mounts = tree_mount(&own);
    assert_eq!(rig.rt.check_job_fs(&mounts, &[]), Ok(()));
    assert_eq!(rig.rt.resolve_fs("r1", "", &mounts, 0), FsPrepared::Ready);
    let (other, listed) = (other.display().to_string(), root.display().to_string());
    let id = rig.start(
        "r1",
        "/bin/sh",
        &["-c", TREE_CHECKS, "sh", other.as_str(), listed.as_str()],
    );
    let status = rig.settle(&id);
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    let link = fs::read_link(rig.exec().join(".kbf-tree")).unwrap();
    let wrote = own.join("new").exists();
    rig.rt.remove(&id).unwrap();
    assert_eq!(link, own);
    assert!(!wrote, "the job wrote its tree");
    (status, tail.stdout)
}

/// What [`TREE_CHECKS`] prints in a job that reads its own tree and nothing else.
const OWN_TREE_ONLY: &str = "tree one\nother-refused\nroot-refused\nwrite-refused\nexec-refused\n";

/// Asserts under the real profile, with the trees root the one mount root that is no read
/// deny (as `native_fs::denied_roots` makes the denies), that a job reads its own tree
/// through its link `exec/.kbf-tree`, is refused run B's tree beside it and the listing of the
/// root, and can neither write its tree nor run a script in it, though the file modes allow
/// both; and that with the trees root among the read denies (what the agent did before), the
/// same job cannot read its own tree. Catches a profile that opens every run's trees, one that
/// lets a job write or run a tree, and the deny of the root after the trees' grants, which
/// hides every tree.
#[test]
fn a_job_reads_its_own_tree_and_nothing_else_below_the_trees_root() {
    assert_eq!(
        tree_checks("trees", false, "0"),
        (exited(0), OWN_TREE_ONLY.to_owned())
    );
    let (_, denied_root) = tree_checks("trees", true, "0");
    assert!(
        !denied_root.starts_with("tree one"),
        "a job read its tree with the trees root denied: {denied_root}"
    );
}

/// Asserts under the real profile that a job whose tree the provider answered under a
/// numbered attempt (`<run>/a44/0`, as tierstore answers a source whose calls name attempt
/// 44) is admitted, started, and reads its tree through its link, and is refused run B's tree
/// of the same attempt, the listing of the root, a write into its tree and a run of a script
/// there, as a job whose tree is unnumbered is. Catches the refusal at the lookup of every
/// start whose provider answered a numbered attempt, which on the Macs is every start that
/// mounts a tree, and a numbered tree granted wider than an unnumbered one.
#[test]
fn a_job_whose_tree_has_a_numbered_attempt_starts_and_reads_it() {
    assert_eq!(
        tree_checks("trees-a", false, "a44/0"),
        (exited(0), OWN_TREE_ONLY.to_owned())
    );
}

/// The real launcher, keeping the pid of each supervisor it starts.
struct Recording {
    inner: SystemLauncher,
    pids: std::sync::Mutex<Vec<u32>>,
}

impl js_agent::mac_supervisor::Launcher for Recording {
    fn launch(
        &self,
        request: js_agent::mac_supervisor::LaunchRequest<'_>,
    ) -> std::io::Result<Box<dyn js_agent::mac_supervisor::Supervised>> {
        let supervised = self.inner.launch(request)?;
        self.pids.lock().unwrap().push(supervised.pid());
        Ok(supervised)
    }
}

/// Asserts that a run's supervisor is reaped by its removal: after the self-test (a start,
/// its end and its removal through the real supervisor) the supervisor's pid names no
/// process, where a zombie the agent never waited for would still take a signal 0.
///
/// Catches one zombie of a retired slot uid left under the agent at every start.
#[test]
fn the_supervisor_of_a_removed_run_is_reaped() {
    let dir = Scratch::new("native-mac-reaped");
    let accounts = FakeAccounts::new();
    let settings = pool_settings(&dir, 1);
    let pool = open_pool(&dir, &settings, &accounts);
    let launcher = Arc::new(Recording {
        inner: SystemLauncher::at(env!("CARGO_BIN_EXE_js-agent")),
        pids: std::sync::Mutex::new(Vec::new()),
    });
    let mut rt = NativeRuntime::over(Some(pool), launcher.clone(), config(&dir, &settings), TERM)
        .unwrap()
        .without_new_session();
    assert_eq!(rt.self_test(), Ok(()));
    let pids = launcher.pids.lock().unwrap().clone();
    assert_eq!(pids.len(), 1);
    let pid = rustix::process::Pid::from_raw(i32::try_from(pids[0]).unwrap()).unwrap();
    assert!(
        rustix::process::test_kill_process(pid).is_err(),
        "the supervisor {pid:?} is still there, a zombie of the agent"
    );
}

/// Asserts that a job outlives the restart of the runtime that started it, with the real
/// supervisor: the job waits for a file, the runtime is dropped and a second one opened over
/// the same state, which lists the run (once) and polls it running; once the file is made, the
/// job ends and the second runtime reads its exit from the supervisor's record, with what it
/// printed, and removes it. Catches a restart that ends or loses a running job, and an end a
/// supervisor recorded with no agent that is not read.
#[test]
fn a_job_runs_on_across_a_restart_and_its_exit_is_read_from_its_supervisor() {
    let mut rig = MacRig::new("restart");
    let go = rig.dir.path("go");
    let script = "while [ ! -e \"$1\" ]; do /bin/sleep 0.05; done; echo ran on; exit 3";
    let gate = go.display().to_string();
    let id = rig.start("r1", "/bin/sh", &["-c", script, "sh", &gate]);
    assert_eq!(rig.rt.poll(&id).unwrap(), Status::Running);
    rig.restart();
    let found = rig.rt.list_labelled().unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].id, id);
    assert_eq!(rig.rt.poll(&id).unwrap(), Status::Running);
    fs::write(&go, "").unwrap();
    assert_eq!(rig.settle(&id), exited(3));
    let tail = rig.rt.log_tail(&id).unwrap().unwrap();
    assert_eq!(tail.stdout, "ran on\n");
    rig.rt.remove(&id).unwrap();
    assert!(rig.rt.list_labelled().unwrap().is_empty());
}

/// Asserts that a job taken back after a restart is stopped as one the runtime started: the
/// stop's `SIGTERM` reaches the job's process group, the real supervisor records the signal,
/// and the run reads as a shell tells a job `SIGTERM` ended (143). Catches a run taken back
/// that cannot be stopped, or whose stop reads as a lost run.
#[test]
fn a_job_taken_back_is_stopped_and_its_end_is_its_supervisors() {
    let mut rig = MacRig::new("restart-stop");
    let id = rig.start("r1", "/bin/sleep", &["600"]);
    assert_eq!(rig.rt.poll(&id).unwrap(), Status::Running);
    rig.restart();
    assert_eq!(rig.rt.list_labelled().unwrap().len(), 1);
    rig.rt
        .stop(&id, std::time::Duration::from_secs(600))
        .unwrap();
    assert_eq!(rig.settle(&id), exited(128 + 15));
    rig.rt.remove(&id).unwrap();
}

/// Asserts that under the allow read model the start-up self-test passes on this Mac with the
/// real supervisor and the real profile: every step runs as the lent account, each denied place
/// is refused under the profile and read without it, the pinned tree is read and `true` runs,
/// so the runtime holds the assurance; and it leaves no canary in the shared places and no live
/// lease. The canaries in `/Users/Shared` and `/private/var/tmp` are named for the rig's term
/// and removed by the self-test itself.
///
/// Catches: a base set or a rule order that does not hold on this macOS build (a canary read
/// under the profile, or the toolchain blocked), and steps that are never run as the account
/// through the supervisor.
#[test]
fn the_allow_read_models_self_test_passes_under_the_real_supervisor_and_profile() {
    let mut rig = MacRig::with("allow", |config, _| config.read_model = ReadModel::Allow);
    let allow = ReadAllow::of_host(&js_agent::SystemCommands::default(), &[]).unwrap();
    rig.rt = rig.rt.with_read_allow(allow);
    rig.rt.self_test().unwrap();
    assert!(rig.rt.read_allow_assured());
    for left in [
        format!("/Users/Shared/js-agent-self-test-{TERM}"),
        format!("/private/var/tmp/js-agent-self-test-{TERM}"),
    ] {
        assert!(!std::path::Path::new(&left).exists(), "{left}");
    }
    let live = js_agent::native::Journal::new(&rig.dir.path("native-leases"))
        .live()
        .unwrap();
    assert_eq!(live, Vec::<String>::new());
}

/// `libproc`'s filter of the processes whose parent is a given pid (`sys/proc_info.h`).
const PROC_PPID_ONLY: u32 = 6;

/// The pids whose parent is `pid`, from `libproc`.
fn children(pid: i32) -> Vec<i32> {
    let Ok(parent) = u32::try_from(pid) else {
        return Vec::new();
    };
    let mut pids = vec![0 as libc::pid_t; 256];
    let room = i32::try_from(pids.len() * size_of::<libc::pid_t>()).unwrap();
    // SAFETY: `pids` is ours, `room` bytes long, and outlives the call, which writes at most
    // that many bytes and returns how many it wrote.
    let wrote =
        unsafe { libc::proc_listpids(PROC_PPID_ONLY, parent, pids.as_mut_ptr().cast(), room) };
    if wrote <= 0 {
        return Vec::new();
    }
    pids.truncate(wrote.unsigned_abs() as usize / size_of::<libc::pid_t>());
    pids.retain(|&pid| pid > 1);
    pids
}

/// The usage of one stand-in job's own processes: the shell whose pid it holds once the job
/// wrote it, and every descendant of that shell, each with its open descriptors as the agent
/// reads them on a Mac ([`open_files_of`]). The slot's uid here is the test's own, which runs
/// the tests' other processes too, so the job's processes are found by their parents, not by
/// the uid.
#[derive(Default)]
struct JobTree {
    root: AtomicI32,
}

impl JobTree {
    /// Each process of the tree, by pid, with the descriptors it holds.
    fn held(&self) -> Vec<(i32, u64)> {
        let mut pids = match self.root.load(Ordering::Relaxed) {
            0 => Vec::new(),
            root => vec![root],
        };
        let mut next = 0;
        while let Some(&pid) = pids.get(next) {
            pids.extend(children(pid));
            next += 1;
        }
        let read = pids.into_iter().map(|pid| (pid, open_files_of(pid)));
        read.filter_map(|(pid, held)| Some((pid, held?))).collect()
    }
}

impl ProcessUsage for JobTree {
    fn of_uid(&self, _uid: u32) -> io::Result<Vec<ProcUsage>> {
        let held = self.held().into_iter().map(|(_, open_files)| ProcUsage {
            open_files,
            ..ProcUsage::default()
        });
        Ok(held.collect())
    }
}

/// The stand-in job: three subshells, each holding seven descriptors on `/dev/null` beside its
/// three standard ones, which say so (`ready1` to `ready3`) and wait for `go`; the job's shell
/// writes its pid to `pid` and waits for them.
const MANY_PROCESSES: &str = "for i in 1 2 3; do \
    ( exec 3</dev/null 4</dev/null 5</dev/null 6</dev/null 7</dev/null 8</dev/null 9</dev/null; \
      : > ready$i; while [ ! -e go ]; do /bin/sleep 0.01; done ) & \
    done; echo $$ > pid; wait";

/// Runs [`MANY_PROCESSES`] under the real supervisor, each of its processes held to 64 open
/// files, its processes together to `share`; once the job's shell and its three subshells
/// hold their descriptors, polls it once (one sample) and returns what the runtime then says
/// of its open files, and what each of its processes held; the job is then let go and ends.
fn many_processes_against(share: u64) -> (Option<String>, Vec<(i32, u64)>) {
    let tree = Arc::new(JobTree::default());
    let mut rig = MacRig::with(&format!("open-files-{share}"), |config, _| {
        config.max_open_files = Some(64);
        config.job_open_files = Some(share);
    })
    .sampling(tree.clone());
    let id = rig.start("r1", "/bin/sh", &["-c", MANY_PROCESSES]);
    let exec = rig.exec();
    let written = ["pid", "ready1", "ready2", "ready3"].map(|name| exec.join(name));
    let mut ready = false;
    for _ in 0..POLLS {
        let pid = fs::read_to_string(&written[0]).ok();
        let pid = pid.and_then(|pid| pid.trim().parse::<i32>().ok());
        if let Some(pid) = pid.filter(|_| written.iter().all(|path| path.exists())) {
            tree.root.store(pid, Ordering::Relaxed);
            ready = true;
            break;
        }
        std::thread::yield_now();
    }
    assert!(
        ready,
        "the stand-in job never said its processes hold their files"
    );
    assert_eq!(rig.rt.poll(&id).unwrap(), Status::Running);
    let said = rig.rt.open_files_over(&id);
    let held = tree.held();
    fs::write(exec.join("go"), b"").unwrap();
    assert_eq!(rig.settle(&id), exited(0));
    rig.rt.remove(&id).unwrap();
    (said, held)
}

/// Asserts, with the real supervisor, that a job whose processes each stay within their
/// `RLIMIT_NOFILE` but together pass the job's share of the open-file table is found past it:
/// the stand-in's shell and three subshells each hold fewer than their 64, the three
/// subshells alone hold 30, and the runtime says the job is past its share of 24, naming the
/// share; with a share of 1000 the same job is within it and the runtime says nothing. Catches
/// a per-job bound that is only the per-process limit (no process here reaches it), and one
/// that counts the job's processes wrong on a Mac.
#[test]
fn a_job_whose_processes_together_pass_its_open_file_share_is_found_past_it() {
    let (said, held) = many_processes_against(24);
    assert!(held.len() >= 4, "{held:?}");
    assert!(held.iter().all(|(_, files)| *files < 64), "{held:?}");
    let total: u64 = held.iter().map(|(_, files)| files).sum();
    assert!(total >= 30, "{held:?}");
    let said = said.expect("the job is past its share");
    assert!(
        said.contains("more than its share of the host's open-file table, 24 "),
        "{said}"
    );
    let (within, _) = many_processes_against(1000);
    assert_eq!(within, None);
}
