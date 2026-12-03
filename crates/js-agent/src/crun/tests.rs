//! The pure parts of the crun runtime: image pins, the container a run becomes, the exit
//! a container's end becomes, and the names of the paths it keeps.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use js_agent_wire::{HostPort, JobUsage, PortProtocol};
use js_contain::ActionUser;
use js_contain::cgroup::{LeaseCgroup, OomOutcome};
use js_contain::container::{ContainerLimits, Ended, HostMount};
use js_contain::oci::image::PinnedImage;
use js_contain::oci::{LeaseDirs, LogTail as Captured, StreamTail};

use super::config_dir;
use super::settings::system_now_ms;
use super::spec::{
    EXEC_ROOT, NOT_RUN, container_spec, ctr_of, end_of, exit_of, host_spec, job_env, log_tail_of,
    not_run_words, pinned, usage_of,
};
use crate::cli_runtime::DEFAULT_PIDS;
use crate::image::ImageConfig;
use crate::lifecycle::{Body, Exit, ResolvedMount, RunSpec};

/// The user of the slot [`run`] holds.
fn user() -> ActionUser {
    ActionUser::of_slot(3).expect("slot 3")
}

fn digest() -> String {
    format!("sha256:{}", "ab".repeat(32))
}

/// Catches an image reference that reaches the store in a form it cannot fetch (a tag, or a
/// port taken for one) and one that is not pinned (no digest, the wrong algorithm, a short
/// or upper-case digest): the store is asked for `<repository>@<digest>` and nothing
/// else.
#[test]
fn an_image_is_pinned_by_its_digest_and_the_tag_is_dropped() {
    let d = digest();
    for (given, repository) in [
        ("registry.example/job@", "registry.example/job"),
        ("registry.example/job:1@", "registry.example/job"),
        ("registry.example:5000/job@", "registry.example:5000/job"),
        ("registry.example:5000/job:v2@", "registry.example:5000/job"),
        ("busybox@", "busybox"),
    ] {
        let image = pinned(&format!("{given}{d}")).expect("pinned");
        assert_eq!(image.reference, format!("{repository}@{d}"), "{given}");
        assert_eq!(image.digest, d);
    }
    let upper = format!("sha256:{}", "AB".repeat(32));
    let short = format!("sha256:{}", "ab".repeat(31));
    let other = format!("sha512:{}", "ab".repeat(32));
    for bad in [
        "registry.example/job:1".to_owned(),
        format!("registry.example/job@{upper}"),
        format!("registry.example/job@{short}"),
        format!("registry.example/job@{other}"),
        "registry.example/job@".to_owned(),
    ] {
        let why = pinned(&bad).expect_err(&bad);
        assert!(why.contains("not pinned"), "{bad}: {why}");
    }
}

/// The job's temporary directory of the lease of [`lease`].
const TMP: &str = "/s/.tmp-js-x-r1";

fn lease() -> LeaseDirs {
    LeaseDirs {
        dir: PathBuf::from("/s/js-x-r1"),
        root: PathBuf::from("/s/js-x-r1/root"),
        upper: PathBuf::from("/s/js-x-r1/upper"),
        work: PathBuf::from("/s/js-x-r1/work"),
        home: PathBuf::from("/s/js-x-r1/rw/home"),
    }
}

fn run(pids: Option<u64>, files: Option<PathBuf>) -> RunSpec {
    RunSpec {
        run_id: "r1".to_owned(),
        body: Body::Container {
            image: "registry.example/job:1".to_owned(),
            args: vec!["--go".to_owned()],
        },
        env: Vec::new(),
        cpu_millis: 1500,
        memory_bytes: 1 << 30,
        pids,
        gpu_indices: Vec::new(),
        mounts: vec![
            ResolvedMount {
                host: PathBuf::from("/data/in"),
                target: "/mnt/data/in".to_owned(),
                ro: true,
            },
            ResolvedMount {
                host: PathBuf::from("/data/out"),
                target: "/mnt/data/out".to_owned(),
                ro: false,
            },
        ],
        scratch: PathBuf::from("/scratch/r1"),
        files,
        slot: 3,
        isolation: js_agent_wire::Isolation::Contained,
        fuse: false,
        bundle: None,
        labels: BTreeMap::new(),
        network: Default::default(),
        ports: Vec::new(),
        host_ports: Vec::new(),
        log_sink: None,
        xcode: None,
    }
}

/// Catches a job environment that does not go over the image's once the image's config is
/// applied: an empty one leaves the image's as it is; otherwise the image's variables stay
/// in their order, a job variable of a name the image sets (`PATH`, set twice by this
/// image) replaces every one of them, and the job's follow the image's in the order given.
#[test]
fn a_job_env_goes_over_the_image_env_once_applied() {
    let config = ImageConfig::parse(
        br#"{"config":{"Entrypoint":["/bin/tool"],"Env":["PATH=/bin","LANG=C","PATH=/sbin"]},"rootfs":{"diff_ids":[]}}"#,
    )
    .expect("a config");
    let image = PinnedImage {
        reference: format!("registry.example/job@{}", digest()),
        digest: digest(),
    };
    let mut spec = container_spec(
        "js-x-r1",
        &run(None, None),
        &image,
        (&lease(), Some(Path::new(TMP))),
        ("/js", user()),
    );
    config.apply(&[], &mut spec).expect("applied");
    let pair = |name: &str, value: &str| (name.to_owned(), value.to_owned());
    let image_env = vec![
        pair("PATH", "/bin"),
        pair("LANG", "C"),
        pair("PATH", "/sbin"),
    ];
    assert_eq!(spec.env, image_env);
    job_env(&mut spec, &[]);
    assert_eq!(spec.env, image_env);
    job_env(&mut spec, &[pair("A", "1"), pair("PATH", "/opt/bin")]);
    assert_eq!(
        spec.env,
        [pair("LANG", "C"), pair("A", "1"), pair("PATH", "/opt/bin")]
    );
}

/// Catches a run that becomes a different container than it asked for: the lease's name,
/// image, directories and cgroup; the run's scratch read-write at `/scratch` first, then
/// the job's temporary directory's `tmp` at `/tmp` and `var-tmp` at `/var/tmp` (plain
/// binds, read-write, `noexec`: no tmpfs in memory), then its mounts with the access they
/// asked, then its files read-only; the job starting at the
/// exec root; no shared trees; the process limit the run named, or the default for one that
/// named none; the run's booked memory as its container cgroup's own limit (without it the job
/// reads `max` in `/sys/fs/cgroup/memory.max`) and no CPU limit on it (the CPU booking is the
/// lease's `cpu.weight`, a share: the job reads `max` in its `cpu.max`); no program or environment (the
/// image config gives them); and the job ports of its host ports, in order, as the ports its
/// init waits to be listening (none without).
#[test]
fn a_run_becomes_the_container_it_asked_for() {
    let image = PinnedImage {
        reference: format!("registry.example/job@{}", digest()),
        digest: digest(),
    };
    let spec = container_spec(
        "js-x-r1",
        &run(Some(77), Some(PathBuf::from("/run/files/r1"))),
        &image,
        (&lease(), Some(Path::new(TMP))),
        ("/js/actions/js-x-r1", user()),
    );
    assert_eq!(spec.name, "js-x-r1");
    assert_eq!(spec.image, image.reference);
    assert_eq!(spec.image_digest, digest());
    assert_eq!(spec.dir, PathBuf::from("/s/js-x-r1"));
    assert_eq!(spec.cgroup_parent, "/js/actions/js-x-r1");
    assert_eq!(spec.user, user());
    assert_eq!(spec.exec_root, EXEC_ROOT);
    assert_eq!(spec.input_root, PathBuf::from("/s/js-x-r1/root"));
    assert_eq!(spec.upper, PathBuf::from("/s/js-x-r1/upper"));
    assert_eq!(spec.overlay_work, PathBuf::from("/s/js-x-r1/work"));
    assert_eq!(spec.working_directory, "");
    assert!(spec.argv.is_empty() && spec.env.is_empty() && spec.shared.is_empty());
    assert_eq!(
        spec.limits,
        ContainerLimits {
            pids: 77,
            ..ContainerLimits::DEFAULT
        }
    );
    let bind = |target: &str, source: &str, read_only: bool| HostMount {
        target: target.to_owned(),
        source: PathBuf::from(source),
        read_only,
        recursive: true,
        no_exec: false,
    };
    let tmp = |target: &str, source: &str| HostMount {
        target: target.to_owned(),
        source: PathBuf::from(source),
        read_only: false,
        recursive: false,
        no_exec: true,
    };
    assert_eq!(
        spec.mounts,
        [
            bind("/scratch", "/scratch/r1", false),
            tmp("/tmp", "/s/.tmp-js-x-r1/tmp"),
            tmp("/var/tmp", "/s/.tmp-js-x-r1/var-tmp"),
            bind("/mnt/data/in", "/data/in", true),
            bind("/mnt/data/out", "/data/out", false),
            bind("/run/js-files", "/run/files/r1", true),
        ]
    );
    let plain = container_spec(
        "js-x-r1",
        &run(None, None),
        &image,
        (&lease(), Some(Path::new(TMP))),
        ("/c", user()),
    );
    assert_eq!(
        plain.limits,
        ContainerLimits {
            pids: DEFAULT_PIDS,
            ..ContainerLimits::DEFAULT
        }
    );
    // `/scratch`, `/tmp`, `/var/tmp` and the run's two mounts.
    assert_eq!(plain.mounts.len(), 5);
    assert!(
        plain.listen_ports.is_empty(),
        "a run without host ports waits for none"
    );
    let mut ported = run(None, None);
    ported.host_ports = vec![
        HostPort {
            host_port: 5432,
            container_port: None,
            protocol: PortProtocol::Tcp,
        },
        HostPort {
            host_port: 9000,
            container_port: Some(80),
            protocol: PortProtocol::Tcp,
        },
    ];
    let ported = container_spec(
        "js-x-r1",
        &ported,
        &image,
        (&lease(), Some(Path::new(TMP))),
        ("/c", user()),
    );
    assert_eq!(
        ported.listen_ports,
        [5432, 80],
        "the init waits at the job ports"
    );
}

/// Catches a container's end that is read wrongly: an exit code kept as it is; a container
/// that did not run (crun's or the init's words, or crun not run at all) as the code 126;
/// a kill at the lease's own limit as 137 with the flag, whatever code crun gave; and a
/// kill the lease's limit did not cause (a busy node) without the flag.
#[test]
fn a_containers_end_is_an_exit_flagged_only_for_its_own_limit() {
    let plain = |code| Exit {
        code,
        oom_killed: false,
    };
    assert_eq!(exit_of(Ok(Ended::Exited(0)), None), plain(0));
    assert_eq!(exit_of(Ok(Ended::Exited(3)), None), plain(3));
    assert_eq!(
        exit_of(Ok(Ended::NotRun("exited 1".to_owned())), None),
        plain(NOT_RUN)
    );
    assert_eq!(exit_of(Err("no crun".to_owned()), None), plain(NOT_RUN));
    let own = OomOutcome::OwnLimit { used: 2, limit: 1 };
    assert_eq!(
        exit_of(Ok(Ended::Exited(1)), Some(&own)),
        Exit {
            code: 137,
            oom_killed: true
        }
    );
    let busy = OomOutcome::BusyNode("short".to_owned());
    assert_eq!(exit_of(Ok(Ended::Exited(137)), Some(&busy)), plain(137));
}

/// Catches the config directory moving away from where the image source is told to keep
/// the configs (both are named from the store's directory), and a clock that reads zero.
#[test]
fn the_configs_are_kept_beside_the_store_and_the_clock_reads_the_epoch() {
    assert_eq!(
        config_dir(&PathBuf::from("/s")),
        PathBuf::from("/s/oci-configs")
    );
    assert!(system_now_ms() > 1_700_000_000_000);
}

/// A cgroup mount of one test: `<mount>/actions/js-x-r1` is the lease's cgroup, with the
/// kernel's files written as the test says.
struct Fixture {
    mount: PathBuf,
}

impl Fixture {
    fn new(name: &str) -> Self {
        let mount = std::env::temp_dir().join(format!("js-crun-cg-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&mount);
        fs::create_dir_all(mount.join("actions/js-x-r1")).expect("make the lease's cgroup");
        Self { mount }
    }

    fn lease(&self) -> LeaseCgroup {
        LeaseCgroup::at(&self.mount, "/actions", "js-x-r1")
    }

    /// Writes the lease's `memory.events`, and the actions cgroup's `memory.events.local`
    /// when `actions_oom` is given.
    fn events(&self, max: u64, oom: u64, oom_kill: u64, actions_oom: Option<u64>) -> &Self {
        let events = format!("low 0\nhigh 0\nmax {max}\noom {oom}\noom_kill {oom_kill}\n");
        fs::write(self.mount.join("actions/js-x-r1/memory.events"), events).expect("events");
        if let Some(oom) = actions_oom {
            let local = format!("low 0\nhigh 0\nmax 0\noom {oom}\noom_kill {oom}\n");
            fs::write(self.mount.join("actions/memory.events.local"), local).expect("local");
        }
        self
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.mount);
    }
}

/// Proves, from the files the kernel writes and not from timing, that a kill is flagged
/// `oom_killed` only when a memory limit inside the lease made the OOM killer run: its
/// `memory.events` counts `oom` and `max` as well as `oom_kill` (the agent writes no limit, so
/// that is a lease an earlier release made with its booking as `memory.max`, adopted after an
/// update, or one whose job set a limit of its own). Catches a runtime that
/// blames the job for a kill by the node: a parent cgroup's limit (the lease's `oom` is 0,
/// the actions cgroup's `memory.events.local` counts one) or the host (nothing counted
/// above), which would make the server retry with more memory for a job that did not
/// need it; and one that misses the own-limit kill, or flags a job whose `max` events
/// were met by reclaim (no process killed). Every case keeps the code crun gave, except
/// the own-limit kill, which is 137. Also proves that the two kills by the node, and only
/// they, are told as kills for the host's memory, which the job's result reports and the
/// server retries on another host: catches a host-memory kill reported as a plain failure
/// (the job would fail for its host's fault), and an own-limit kill, a reclaim or an
/// unreadable account told as one.
#[test]
fn only_the_jobs_own_memory_limit_flags_a_kill_from_the_cgroups_files() {
    let ok = |code: i32| Ok(Ended::Exited(code));
    let flagged =
        |code: i32, oom_killed: bool, host_memory: bool| (Exit { code, oom_killed }, host_memory);

    let own = Fixture::new("own");
    own.events(4, 1, 2, Some(0));
    assert_eq!(
        end_of(ok(1), &own.lease(), Some(0)),
        flagged(137, true, false)
    );

    let parent = Fixture::new("parent");
    parent.events(0, 0, 3, Some(1));
    assert_eq!(
        end_of(ok(137), &parent.lease(), Some(0)),
        flagged(137, false, true)
    );

    let host = Fixture::new("host");
    host.events(0, 0, 3, Some(0));
    assert_eq!(
        end_of(ok(137), &host.lease(), Some(0)),
        flagged(137, false, true)
    );

    let reclaimed = Fixture::new("reclaimed");
    reclaimed.events(9, 0, 0, Some(0));
    assert_eq!(
        end_of(ok(0), &reclaimed.lease(), Some(0)),
        flagged(0, false, false)
    );

    let unread = Fixture::new("unread");
    assert_eq!(
        end_of(ok(5), &unread.lease(), None),
        flagged(5, false, false)
    );
}

/// Log lines written by the test's subscriber on this thread.
#[derive(Clone, Default)]
struct Lines(std::sync::Arc<std::sync::Mutex<Vec<u8>>>);

impl std::io::Write for Lines {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().expect("lock").extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Proves a lease whose `memory.events` cannot be read (here the path is a directory, so
/// the read fails) ends as crun gave it, never as an OOM kill, and that the failure is
/// logged as a warning naming the lease: a kill the runtime could not see must not pass
/// silently. Catches an `end_of` that drops the read error without a trace, and one that
/// flags the end when the file cannot say.
#[test]
fn a_lease_whose_memory_events_cannot_be_read_ends_unflagged_and_is_logged() {
    let lines = Lines::default();
    let _guard = crate::test_tracing::capture(lines.clone(), tracing::Level::WARN);

    let broken = Fixture::new("unreadable");
    fs::create_dir(broken.mount.join("actions/js-x-r1/memory.events")).expect("unreadable file");
    assert_eq!(
        end_of(Ok(Ended::Exited(137)), &broken.lease(), Some(0)),
        (
            Exit {
                code: 137,
                oom_killed: false
            },
            false
        )
    );
    let logged = String::from_utf8(lines.0.lock().expect("lock").clone()).expect("utf-8");
    assert!(logged.contains("WARN"), "{logged}");
    assert!(logged.contains("js-x-r1"), "{logged}");
    assert!(logged.contains("memory events"), "{logged}");
}

/// Proves the container's cgroup is `<lease>/ctr`: the path the usage sampler and the
/// integrity check accept for a direct runner's lease (their layout is `<actions>/<lease>/ctr`).
/// Catches a runtime that names the lease's own cgroup (usage then reads the booking's
/// parent, not the job) or any other child.
#[test]
fn the_containers_cgroup_is_ctr_below_the_lease() {
    let lease = Path::new("/sys/fs/cgroup/js/actions/js-x-r1");
    assert_eq!(
        ctr_of(lease),
        PathBuf::from("/sys/fs/cgroup/js/actions/js-x-r1/ctr")
    );
}

fn stream(bytes: &[u8], total: u64) -> StreamTail {
    StreamTail {
        bytes: bytes.to_vec(),
        total,
        file_cut: false,
    }
}

/// Proves the ring of js-contain becomes the result's tail: the two streams stay apart and
/// are text; a job that wrote nothing has an empty tail that is not truncated; one that
/// wrote more than the ring holds is truncated; and a ring that begins inside a character
/// loses that character's rest instead of showing replacement marks. Catches streams
/// merged or swapped, a tail that claims to be whole when bytes were dropped, and invalid
/// UTF-8 on the wire.
#[test]
fn the_ring_becomes_two_apart_texts_and_says_when_it_dropped_bytes() {
    let whole = Captured {
        stdout: stream(b"out\n", 4),
        stderr: stream(b"err\n", 4),
    };
    let tail = log_tail_of(&whole, None);
    assert_eq!(
        (tail.stdout.as_str(), tail.stderr.as_str()),
        ("out\n", "err\n")
    );
    assert!(!tail.truncated);
    assert_eq!(log_tail_of(&Captured::default(), None), Default::default());

    // "é" is 0xC3 0xA9: the ring begins at its second byte, and the job wrote 10 bytes.
    let begun = Captured {
        stdout: stream(b"\xA9tail", 10),
        stderr: stream(b"", 0),
    };
    let tail = log_tail_of(&begun, None);
    assert_eq!(tail.stdout, "tail");
    assert!(tail.truncated);

    let bad = Captured {
        stdout: stream(b"a\xFFb", 3),
        stderr: stream(b"", 0),
    };
    assert_eq!(log_tail_of(&bad, None).stdout, "a\u{FFFD}b");
}

/// Proves a tail is cut to the wire's limit from the front (the end is what is kept) at a
/// character boundary, and says it was cut, even when the ring held everything. Catches a
/// result over the wire's limit (the server refuses it) or one that keeps the start.
#[test]
fn a_tail_over_the_wire_limit_keeps_its_end() {
    use js_agent_wire::limits::MAX_LOG_STREAM_LEN;
    let mut bytes = "é".repeat(MAX_LOG_STREAM_LEN).into_bytes();
    bytes.extend_from_slice(b"end");
    let total = u64::try_from(bytes.len()).expect("a length");
    let captured = Captured {
        stdout: stream(&bytes, total),
        stderr: stream(b"", 0),
    };
    let tail = log_tail_of(&captured, None);
    assert!(tail.stdout.len() <= MAX_LOG_STREAM_LEN);
    assert!(tail.stdout.ends_with("end"));
    assert!(tail.truncated);
}

/// Proves a container that did not run says why in the result: the words of crun or the
/// init end the standard error, on a line of their own after what the job wrote, and the
/// standard output is untouched; a container that ran adds nothing. Catches a job that
/// fails with code 126 and nothing to read.
#[test]
fn a_container_that_did_not_run_gives_its_words_in_the_standard_error() {
    let written = Captured {
        stdout: stream(b"out", 3),
        stderr: stream(b"partial", 7),
    };
    let failed = Ok(Ended::NotRun("exited 1: no such file".to_owned()));
    let tail = log_tail_of(&written, not_run_words(&failed));
    assert_eq!(tail.stdout, "out");
    assert_eq!(tail.stderr, "partial\ncrun: exited 1: no such file\n");
    let unrun = Err("cannot start".to_owned());
    let tail = log_tail_of(&Captured::default(), not_run_words(&unrun));
    assert_eq!(tail.stderr, "crun: cannot start\n");
    assert_eq!(not_run_words(&Ok(Ended::Exited(1))), None);
    assert!(!log_tail_of(&written, None).stderr.contains("crun:"));
    // A stream that already ends in a newline gets no blank line before the words.
    let lined = Captured {
        stdout: stream(b"", 0),
        stderr: stream(b"partial\n", 8),
    };
    let tail = log_tail_of(&lined, Some("exited 1"));
    assert_eq!(tail.stderr, "partial\ncrun: exited 1\n");
}

/// A directory of one test, below the system's temporary directory.
fn scratch_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("js-crun-dir-{}-{name}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("make the test's directory");
    dir
}

/// Catches a directory made over one that is there (a stale lease), and one made without its
/// parent: `make_dir` makes a new directory of mode `0755` and refuses every other case with
/// the system's reason.
#[test]
fn a_directory_is_made_new_with_the_open_mode() {
    use std::os::unix::fs::PermissionsExt as _;
    let base = scratch_dir("make-dir");
    let fresh = base.join("fresh");
    super::dirs::make_dir(&fresh).expect("made new");
    let mode = fs::metadata(&fresh).expect("metadata").permissions().mode();
    assert_eq!(mode & 0o777, 0o755);
    let why = super::dirs::make_dir(&fresh).expect_err("there already");
    assert_eq!(why.kind(), std::io::ErrorKind::AlreadyExists);
    let why = super::dirs::make_dir(&base.join("no/such/parent")).expect_err("no parent");
    assert_eq!(why.kind(), std::io::ErrorKind::NotFound);
    let _ = fs::remove_dir_all(&base);
}

/// Catches a lease directory taken when it is not the lifecycle's bound one: it must be there,
/// be an empty directory (not a file, a link or a directory with something in it) and have the
/// project of the run's scratch directory. A project that cannot be read, of either directory
/// or of both (two failed reads must not compare equal), refuses it; a file system with no
/// project ids on both sides is the same project, and one on a single side is not. The one
/// taken gets mode `0755`.
#[test]
fn a_lease_directory_is_taken_only_when_it_is_there_empty_and_in_the_runs_project() {
    use std::fs::File;
    use std::io::{Error, ErrorKind, Result};
    use std::os::fd::AsRawFd as _;
    use std::os::unix::fs::{PermissionsExt as _, symlink};
    let base = scratch_dir("take-dir");
    let run = base.join("run");
    let lease = base.join("lease");
    for dir in [&run, &lease] {
        fs::create_dir(dir).expect("a directory");
    }
    fs::set_permissions(&lease, fs::Permissions::from_mode(0o711)).expect("mode");
    let same = |_: &File| Ok(Some(7_u32));
    super::dirs::take_dir(&lease, &run, &same).expect("taken");
    let mode = fs::metadata(&lease).expect("metadata").permissions().mode();
    assert_eq!(mode & 0o777, 0o755);

    let kind = |dir: &Path, project: &dyn Fn(&File) -> Result<Option<u32>>| {
        super::dirs::take_dir(dir, &run, project)
            .expect_err("refused")
            .kind()
    };
    assert_eq!(kind(&base.join("missing"), &same), ErrorKind::NotFound);
    let full = base.join("full");
    fs::create_dir(&full).expect("full");
    fs::write(full.join("file"), b"x").expect("a file in it");
    assert_eq!(kind(&full, &same), ErrorKind::InvalidInput);
    // What a run's assembly put there before the container, and only that, is taken.
    let assembled = base.join("assembled");
    for entry in ["", "rootfs-upper", "rootfs-work", "cow"] {
        fs::create_dir(assembled.join(entry)).expect("an assembled layer");
    }
    super::dirs::take_dir(&assembled, &run, &same).expect("the assembly's layers");
    fs::create_dir(assembled.join("stray")).expect("a stray");
    assert_eq!(kind(&assembled, &same), ErrorKind::InvalidInput);
    let file = base.join("file");
    fs::write(&file, b"x").expect("a file");
    let link = base.join("link");
    symlink(&lease, &link).expect("a link");
    for refused in [&file, &link] {
        assert!(
            super::dirs::take_dir(refused, &run, &same).is_err(),
            "{refused:?}"
        );
    }
    // Which directory a descriptor holds, by its link in `/proc`.
    let is = |fd: &File, dir: &Path| {
        fs::read_link(format!("/proc/self/fd/{}", fd.as_raw_fd()))
            .ok()
            .as_deref()
            == Some(dir)
    };
    let leased = |fd: &File| is(fd, &lease);
    // The lease is outside the run's project, or only one side has project ids.
    let apart = |fd: &File| Ok(Some(if leased(fd) { 0 } else { 7 }));
    assert_eq!(kind(&lease, &apart), ErrorKind::PermissionDenied);
    let one_side = |fd: &File| Ok(if leased(fd) { None } else { Some(0) });
    assert_eq!(kind(&lease, &one_side), ErrorKind::PermissionDenied);
    // No project ids on either side: the same state.
    let none = |_: &File| Ok(None::<u32>);
    super::dirs::take_dir(&lease, &run, &none).expect("no project ids anywhere");
    // A project that cannot be read, of either directory, or of both.
    let broken_lease = |fd: &File| {
        if leased(fd) {
            Err(Error::other("lease"))
        } else {
            Ok(Some(7_u32))
        }
    };
    let broken_run = |fd: &File| {
        if leased(fd) {
            Ok(Some(7_u32))
        } else {
            Err(Error::other("run"))
        }
    };
    let broken_both = |_: &File| -> Result<Option<u32>> { Err(Error::other("both")) };
    for project in [
        &broken_lease as &dyn Fn(&File) -> _,
        &broken_run,
        &broken_both,
    ] {
        assert_eq!(kind(&lease, project), ErrorKind::Other);
    }
    let _ = fs::remove_dir_all(&base);
}

/// Catches a legacy lease path built from a name that is not one path component: only a plain
/// name joins the store, so a name from a damaged sidecar cannot point removal elsewhere.
#[test]
fn a_legacy_lease_path_is_made_only_from_one_plain_name() {
    let store = Path::new("/s");
    assert_eq!(
        super::legacy_lease(store, "js-x-r1.a..b"),
        Some(PathBuf::from("/s/js-x-r1.a..b"))
    );
    for bad in ["", ".", "..", "../x", "a/b", "/abs", "x/", "x/.."] {
        assert_eq!(super::legacy_lease(store, bad), None, "{bad:?}");
    }
}

/// Proves the backend's configuration follows the egress. An allow-list that names
/// resolvers gives every container those, and only those, as its nameservers and arms the
/// init's wait for the route; one that names none keeps the backend's loopback nameserver
/// (nothing answers there) and still arms the wait; mode none changes neither. Catches a job
/// that starts before its network is wired (no wait: its first connection fails or finds
/// loopback only), and a container that resolves through another nameserver.
#[test]
fn allow_list_sets_the_resolv_conf_and_the_route_wait() {
    use crate::egress::{Config, Flags, ROUTE_WAIT};
    use js_contain::oci::RESOLV_CONF;
    let allow = vec!["192.0.2.10:443".to_owned()];
    let resolvers = vec!["192.0.2.53".to_owned()];
    let allow_list = |dns: &[String]| {
        let flags = Flags {
            mode: Some("allow-list"),
            allow: &allow,
            dns,
            ip: Some("/bin/sh"),
            nft: Some("/bin/sh"),
            nsenter: Some("/bin/sh"),
            ..Flags::default()
        };
        Config::from_flags(&flags).expect("a sound allow-list")
    };
    let crun = Path::new("/usr/bin/crun");
    let named = super::oci_config(crun, (7, 8), &allow_list(&resolvers));
    assert_eq!(
        named.resolv_conf,
        "nameserver 192.0.2.53\noptions timeout:1 attempts:1\n"
    );
    assert_eq!(named.route_wait, Some(ROUTE_WAIT));
    let unnamed = super::oci_config(crun, (7, 8), &allow_list(&[]));
    assert_eq!(unnamed.resolv_conf, RESOLV_CONF);
    assert_eq!(unnamed.route_wait, Some(ROUTE_WAIT));
    let none = super::oci_config(crun, (7, 8), &Config::none());
    assert_eq!(none.resolv_conf, RESOLV_CONF);
    assert_eq!(none.route_wait, None);
    assert_eq!(none.runtime, crun.to_owned());
    assert_eq!(none.job_user, Some((7, 8)));
}

/// Catches a default process limit that a build sized to the node runs into: busybox
/// `nproc` reports all of an 88-CPU node to a job that booked a few, so `make -j$(nproc)`
/// runs 88 compilers, and with 4096 tasks (threads count) between them their forks failed
/// with `EAGAIN` ("can't fork"). A run that names no limit gets 32768, the same on the crun
/// runtime and the engines (`--pids-limit`), and a run that names one keeps its own.
#[test]
fn a_run_that_names_no_process_limit_gets_room_for_a_build_sized_to_the_node() {
    assert_eq!(DEFAULT_PIDS, 32_768);
    let image = PinnedImage {
        reference: format!("registry.example/job@{}", digest()),
        digest: digest(),
    };
    let plain = container_spec(
        "js-x-r1",
        &run(None, None),
        &image,
        (&lease(), Some(Path::new(TMP))),
        ("/c", user()),
    );
    assert_eq!(plain.limits.pids, 32_768);
    let host = host_spec(
        "js-x-r1",
        &run(None, None),
        &image,
        &lease(),
        ("/c", user()),
    );
    assert_eq!(host.limits, plain.limits);
    let named = container_spec(
        "js-x-r1",
        &run(Some(512), None),
        &image,
        (&lease(), Some(Path::new(TMP))),
        ("/c", user()),
    );
    assert_eq!(named.limits.pids, 512);
}

/// Catches a job's temporary directory taken when it is not the empty one the lifecycle
/// bound: it must be there and be an empty directory (not a file, a link, or a directory with
/// something in it, whose files would carry no project); the one taken gets mode `0755`.
/// And the directory is `.tmp-<lease name>` beside the lease's own directory, its `tmp` and
/// `var-tmp` bound at `/tmp` and `/var/tmp`.
#[test]
fn a_tmp_directory_is_taken_only_when_it_is_there_and_empty() {
    use std::io::ErrorKind;
    use std::os::unix::fs::{PermissionsExt as _, symlink};
    let base = scratch_dir("take-tmp");
    let tmp = base.join(".tmp-js-x-r1");
    fs::create_dir(&tmp).expect("a directory");
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o700)).expect("mode");
    super::dirs::take_empty_dir(&tmp).expect("taken");
    let mode = fs::metadata(&tmp).expect("metadata").permissions().mode();
    assert_eq!(mode & 0o777, 0o755);
    let kind = |dir: &Path| {
        super::dirs::take_empty_dir(dir)
            .expect_err("refused")
            .kind()
    };
    assert_eq!(kind(&base.join("missing")), ErrorKind::NotFound);
    fs::write(tmp.join("early"), b"x").expect("a file in it");
    assert_eq!(kind(&tmp), ErrorKind::InvalidInput);
    let file = base.join("file");
    fs::write(&file, b"x").expect("a file");
    let link = base.join("link");
    symlink(&base, &link).expect("a link");
    for refused in [&file, &link] {
        assert!(super::dirs::take_empty_dir(refused).is_err(), "{refused:?}");
    }
    assert_eq!(
        super::dirs::tmp_dir_beside(Path::new("/s/.lease-js-x-r1"), "js-x-r1"),
        PathBuf::from("/s/.tmp-js-x-r1")
    );
    assert_eq!(
        super::dirs::TMP_PLACES,
        [("tmp", "/tmp"), ("var-tmp", "/var/tmp")]
    );
}

/// Catches a contained job whose `TMPDIR` is not its `/tmp`: the variable is set over the
/// image's own value, once. (A job cannot name `TMPDIR`: the agent owns it, and the wire
/// refuses a start that does.)
#[test]
fn a_contained_jobs_tmpdir_is_its_tmp_over_the_images() {
    let image = PinnedImage {
        reference: format!("registry.example/job@{}", digest()),
        digest: digest(),
    };
    let pair = |name: &str, value: &str| (name.to_owned(), value.to_owned());
    let mut spec = container_spec(
        "js-x-r1",
        &run(None, None),
        &image,
        (&lease(), Some(Path::new(TMP))),
        ("/c", user()),
    );
    spec.env = vec![pair("PATH", "/bin"), pair("TMPDIR", "/image/tmp")];
    super::spec::tmp_env(&mut spec);
    assert_eq!(spec.env, [pair("PATH", "/bin"), pair("TMPDIR", "/tmp")]);
}

/// Proves a lease's usage is the `memory.peak` and the `usage_usec` of `cpu.stat` its group
/// holds, and absent as a whole when either is missing or does not parse: with both files the
/// exact values come back (a CPU time among other `cpu.stat` counters); with no `memory.peak`
/// (a kernel without it), no `cpu.stat` (a group of cgroup version 1), a `cpu.stat` without
/// `usage_usec`, or a group that is gone, nothing comes back, never a zero for the counter that
/// could not be read. Catches a zero reported for an unknown, one counter read from the
/// other's file, and a half-known usage.
#[test]
fn a_leases_usage_is_both_counters_or_none() {
    let fixture = Fixture::new("usage");
    let dir = fixture.mount.join("actions/js-x-r1");
    assert_eq!(usage_of(&fixture.lease()), None);
    fs::write(dir.join("memory.peak"), "3221225472\n").expect("peak");
    assert_eq!(usage_of(&fixture.lease()), None);
    fs::write(dir.join("cpu.stat"), "user_usec 1\nsystem_usec 2\n").expect("stat");
    assert_eq!(usage_of(&fixture.lease()), None);
    let stat = "usage_usec 4500000\nuser_usec 4000000\nsystem_usec 500000\n";
    fs::write(dir.join("cpu.stat"), stat).expect("stat");
    assert_eq!(
        usage_of(&fixture.lease()),
        Some(JobUsage {
            peak_memory_bytes: 3_221_225_472,
            cpu_usage_usec: 4_500_000,
            cpu_throttle: None,
            cpu_pressure_some_usec: None,
            cpu_peak: None,
            peak_swap_bytes: None,
        })
    );
    fs::write(dir.join("memory.peak"), "max\n").expect("peak");
    assert_eq!(usage_of(&fixture.lease()), None);
    fs::remove_dir_all(&dir).expect("remove the group");
    assert_eq!(usage_of(&fixture.lease()), None);
}

/// Proves a lease's usage carries its `memory.swap.peak` and its `memory.peak` as the kernel
/// counted them, with nothing held at the booking: a job booked 1 GiB (the fixture's run) that
/// peaked at 3 GiB of memory and put 512 MiB in swap reports both numbers whole; a group with no
/// `memory.swap.peak` (a kernel before 6.5, or one without swap accounting) reports the rest with
/// no swap peak, and one that does not parse is no swap peak either, never a zero. Catches a peak
/// clipped at the booking, a swap peak left out (a job the host's swap absorbed would read as
/// smaller than it is), and an unknown swap peak sent as 0.
#[test]
fn a_leases_usage_carries_its_whole_peak_and_its_swap_peak() {
    let fixture = Fixture::new("usage-swap");
    let dir = fixture.mount.join("actions/js-x-r1");
    fs::write(dir.join("memory.peak"), "3221225472\n").expect("peak");
    fs::write(dir.join("cpu.stat"), "usage_usec 9\n").expect("stat");
    let usage = || usage_of(&fixture.lease()).expect("a usage");
    assert_eq!(
        (usage().peak_memory_bytes, usage().peak_swap_bytes),
        (3 << 30, None)
    );
    fs::write(dir.join("memory.swap.peak"), "536870912\n").expect("swap peak");
    assert_eq!(
        (usage().peak_memory_bytes, usage().peak_swap_bytes),
        (3 << 30, Some(512 << 20))
    );
    fs::write(dir.join("memory.swap.peak"), "max\n").expect("swap peak");
    assert_eq!(usage().peak_swap_bytes, None);
}

/// Proves a lease's usage carries the throttle counts of its `cpu.stat` when it holds both, and
/// the `some` total of its `cpu.pressure` when it holds one:
/// `nr_periods` and `nr_throttled` as they are (a group with no `cpu.max` counts 0 of each,
/// a capped one counts its periods), and none when either is missing. Catches the counts
/// left out, read from each other's line, or a missing count sent as a zero (which would
/// read as a run its host never throttled).
#[test]
fn a_leases_usage_carries_its_throttle_counts_when_both_are_there() {
    let fixture = Fixture::new("usage-throttle");
    let dir = fixture.mount.join("actions/js-x-r1");
    fs::write(dir.join("memory.peak"), "1024\n").expect("peak");
    let throttle = |stat: &str| {
        fs::write(dir.join("cpu.stat"), stat).expect("stat");
        usage_of(&fixture.lease()).expect("a usage").cpu_throttle
    };
    let counted = |periods, throttled_periods| {
        Some(js_agent_wire::CpuThrottle {
            periods,
            throttled_periods,
        })
    };
    assert_eq!(
        throttle("usage_usec 9\nnr_periods 0\nnr_throttled 0\nthrottled_usec 0\n"),
        counted(0, 0)
    );
    assert_eq!(
        throttle("usage_usec 9\nnr_periods 5597\nnr_throttled 5585\nthrottled_usec 5730985614\n"),
        counted(5597, 5585)
    );
    assert_eq!(throttle("usage_usec 9\nnr_periods 5597\n"), None);
    assert_eq!(throttle("usage_usec 9\nnr_throttled 5585\n"), None);
    let pressure = || {
        usage_of(&fixture.lease())
            .expect("a usage")
            .cpu_pressure_some_usec
    };
    assert_eq!(pressure(), None, "no cpu.pressure: unknown, not 0");
    let psi = "some avg10=0.00 avg60=0.00 avg300=0.00 total=1250000\n\
               full avg10=0.00 avg60=0.00 avg300=0.00 total=7\n";
    fs::write(dir.join("cpu.pressure"), psi).expect("pressure");
    assert_eq!(
        pressure(),
        Some(1_250_000),
        "the some total, not the full one"
    );
}
