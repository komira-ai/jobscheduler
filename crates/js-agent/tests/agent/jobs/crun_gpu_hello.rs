//! The hello of a whole crun agent: `gpu-passthrough` is reported by an agent
//! given a device list and by no other, `host-jobs` by an agent given `--allow-host-jobs` and
//! by no other, and an operator cannot claim either. Each run of the agent
//! has a host of its own: the stand-in files of the crun start check in a directory of the
//! test (`Fixture`), and the fake machine's runtime, so nothing is shared with another test.
//! `/dev/null` stands for a GPU's node: a character device every Linux host has, so the start
//! check reads a real node.

use std::cell::RefCell;
use std::fs;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use js_agent::crun_host::CrunHost;
use js_agent::integrity::HostView;
use js_agent::lifecycle::Runtime;
use js_agent::quota::ScratchQuota;
use js_agent::usage::UsageClock;
use js_agent::{Backend, FileReader, Handle, Machine, RuntimeBuild, SharedClock, Sleeper, Wake};
use js_agent_wire::{BookedResources, Command, HeartbeatReply, Isolation, JobStartSpec};
use serde_json::Value;

use super::fake::FakeMachine;
use crate::bounds::WakeBudget;
use crate::crun_host::Fixture;
use crate::support::{
    Host, Jobs, Lowest, Ran, Script, ScriptConnector, beat_ok, code, flags, linux_host, refused,
    reply, run_on_defaulted, welcome,
};

/// A sleeper that lets the worker (taken from the hook) finish what it was given at every
/// wait, and asks for the stop at the `stop_at`th wait.
struct Settle<'a> {
    seen: &'a RefCell<Option<Handle>>,
    calls: usize,
    stop_at: usize,
    budget: WakeBudget,
}

impl Sleeper for Settle<'_> {
    fn sleep(&mut self, _duration: Duration) -> Wake {
        self.budget.spend();
        if let Some(handle) = self.seen.borrow().as_ref() {
            handle.settle();
        }
        self.calls += 1;
        match self.calls >= self.stop_at {
            true => Wake::Stop,
            false => Wake::Elapsed,
        }
    }
}

/// The fake machine, with the start check of the crun runtime reading the test's own host.
struct GpuHost {
    fake: FakeMachine,
    crun: CrunHost,
    /// For each runtime made: whether its crun plan launches host jobs (none for a backend
    /// with no crun plan).
    host_jobs: Mutex<Vec<Option<bool>>>,
}

impl Machine for GpuHost {
    fn clock(&self) -> SharedClock {
        self.fake.clock()
    }

    fn runtime(&self, build: &RuntimeBuild<'_>) -> Result<(Box<dyn Runtime>, Vec<String>), String> {
        let Backend::Container(settings) = build.backend;
        let plan = settings.crun().map(|plan| plan.host_jobs);
        self.host_jobs.lock().expect("host jobs").push(plan);
        self.fake.runtime(build)
    }

    fn view(&self) -> Box<dyn HostView> {
        self.fake.view()
    }

    fn usage_clock(&self) -> Box<dyn UsageClock> {
        self.fake.usage_clock()
    }

    fn crun_host(&self) -> CrunHost {
        self.crun.clone()
    }

    fn scratch_quota(&self, root: &Path) -> Arc<dyn ScratchQuota> {
        self.fake.scratch_quota(root)
    }

    fn cgroup_files(&self) -> Box<dyn FileReader> {
        self.fake.cgroup_files()
    }
}

/// The host the agent of `fixture` runs on: a Linux host with two GPUs whose `crun --version`
/// answers, whose scratch root has 10 GiB free, and whose state root is on a disk of its own.
fn host_of(fixture: &Fixture) -> Host {
    let mut host = linux_host();
    let version = format!("{} --version", fixture.crun.display());
    host.commands = host
        .commands
        .with(&version, Ok("crun version 1.14.1\ncommit: abc\n"));
    let scratch = fs::canonicalize(&fixture.scratch).expect("the scratch root");
    host.commands = host.commands.with(
        &format!("/bin/df -P -k {}", scratch.display()),
        Ok(
            "Filesystem 1024-blocks Used Available Capacity Mounted on\n\
            /dev/sda1 99999999 100 10485760 11% /\n",
        ),
    );
    host.files = host
        .files
        .with_device_under(&fixture.state, 8)
        .with_device_under(fixture.dir.path(), 7);
    host.euid = rustix::process::geteuid().as_raw();
    host.ancestors_floor = fixture.dir.path().to_owned();
    host
}

/// Runs a crun agent with `extra`, on a host of its own named `name`, until the server
/// refuses its hello; returns what it printed and the hello it sent (`null` for none).
fn crun_hello(name: &str, extra: &[&str]) -> (Ran, Value) {
    crun_hello_on(name, extra, |_| {})
}

/// [`crun_hello`], on a host whose start check `adjust` changes.
fn crun_hello_on(name: &str, extra: &[&str], adjust: fn(&mut CrunHost)) -> (Ran, Value) {
    let (ran, sent, _) = crun_run_on(name, extra, vec![refused(403, "host-bound")], adjust);
    let hello = sent
        .borrow()
        .first()
        .map_or(Value::Null, |sent| sent.1.clone());
    (ran, hello)
}

/// Runs a crun agent with `extra`, on a host of its own named `name`, answered with
/// `replies` and stopped at its `stop_at`-th wait; returns what it printed, what it sent and
/// its machine.
fn crun_run(
    name: &str,
    extra: &[&str],
    replies: Vec<crate::support::Reply>,
    stop_at: usize,
) -> (Ran, crate::support::Sent, Arc<GpuHost>) {
    run_crun(name, extra, (replies, stop_at), |_| {})
}

/// [`crun_run`] stopped at the first wait, on a host whose start check `adjust` changes.
fn crun_run_on(
    name: &str,
    extra: &[&str],
    replies: Vec<crate::support::Reply>,
    adjust: fn(&mut CrunHost),
) -> (Ran, crate::support::Sent, Arc<GpuHost>) {
    run_crun(name, extra, (replies, 1), adjust)
}

/// [`crun_run`], on a host whose start check `adjust` changes.
fn run_crun(
    name: &str,
    extra: &[&str],
    (replies, stop_at): (Vec<crate::support::Reply>, usize),
    adjust: fn(&mut CrunHost),
) -> (Ran, crate::support::Sent, Arc<GpuHost>) {
    let (uid, gid) = (
        rustix::process::getuid().as_raw(),
        rustix::process::getgid().as_raw(),
    );
    let fixture = Fixture::with_ids(name, uid, gid);
    let mut owned: Vec<String> = [
        "--host-id",
        "h1",
        "--job-user",
        Fixture::USER,
        "--crun-bin",
        &fixture.crun.display().to_string(),
        "--state-root",
        &fixture.state.display().to_string(),
        "--scratch-root",
        &fixture.scratch.display().to_string(),
    ]
    .map(str::to_owned)
    .into();
    owned.extend(extra.iter().map(|flag| (*flag).to_owned()));
    let all: Vec<&str> = owned.iter().map(String::as_str).collect();
    let (script, sent) = Script::new(replies);
    let connector = ScriptConnector::of(script);
    let seen: RefCell<Option<Handle>> = RefCell::new(None);
    let hook = |handle: Handle| *seen.borrow_mut() = Some(handle);
    let mut sleeper = Settle {
        seen: &seen,
        calls: 0,
        stop_at,
        budget: WakeBudget::new(),
    };
    let mut crun = fixture.host.clone();
    adjust(&mut crun);
    let gpu_host = Arc::new(GpuHost {
        fake: FakeMachine::new(),
        crun,
        host_jobs: Mutex::new(Vec::new()),
    });
    let machine: Arc<dyn Machine> = gpu_host.clone();
    let jobs: Jobs<'_> = (machine, Some(&hook));
    let host = host_of(&fixture);
    let ran = run_on_defaulted(
        &flags(&all),
        &host,
        &connector,
        &mut sleeper,
        &mut Lowest,
        jobs,
    );
    (ran, sent, gpu_host)
}

/// Proves a crun agent on a host with two GPUs reports `gpu-passthrough=true` beside its
/// runtime when it is given `--gpu-device`, and does not report it without one; and that
/// `--capability gpu-passthrough=true` is refused naming the flag before a hello is sent.
/// Catches an agent that claims to pass GPUs it has no device list for (its GPU jobs would be
/// refused `gpu-unsupported`), one that does not say it passes them, and a capability an
/// operator could set by hand.
#[test]
fn the_hello_reports_gpu_passthrough_only_with_a_device_list() {
    let (ran, hello) = crun_hello("hello-gpu-listed", &["--gpu-device", "/dev/null"]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(caps["gpu-passthrough"], "true", "{hello}");
    assert_eq!(caps["runtime"], "container", "{hello}");
    assert_eq!(hello["shape"]["gpus"], 2, "{hello}");

    let (ran, hello) = crun_hello("hello-gpu-none", &[]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(caps["runtime"], "container", "{hello}");
    assert!(caps.get("gpu-passthrough").is_none(), "{hello}");

    let claimed = ["--capability", "gpu-passthrough=true"];
    let (ran, hello) = crun_hello("hello-gpu-claimed", &claimed);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let said = "--capability: gpu-passthrough is detected and cannot be set";
    assert!(ran.err.contains(said), "{}", ran.err);
    assert_eq!(hello, Value::Null);
}

/// Proves a crun agent started with `--allow-host-jobs` takes the flag and reports
/// `host-jobs=true` beside its runtime, and that one started without it reports no
/// `host-jobs`. Catches a crun agent that refuses the flag its runtime honours, and one that
/// reports host jobs it was not allowed to run (the server would taint the host for a job the
/// agent then refuses).
#[test]
fn the_hello_reports_host_jobs_only_with_allow_host_jobs() {
    let (ran, hello) = crun_hello("hello-host-jobs", &["--allow-host-jobs"]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(caps["host-jobs"], "true", "{hello}");
    assert_eq!(caps["runtime"], "container", "{hello}");

    let (ran, hello) = crun_hello("hello-host-jobs-none", &[]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(caps["runtime"], "container", "{hello}");
    assert!(caps.get("host-jobs").is_none(), "{hello}");
}

/// Proves a crun agent started with `--allow-fuse-jobs` on a host whose probe cannot pass (the
/// stand-in host has no `/proc/sys/kernel/osrelease`) takes the flag, reports neither
/// `fuse-jobs` nor `fuse-uring`, and warns once, naming what is missing; that one without the
/// flag says nothing of it; and that neither key can be given with `--capability`. Catches a
/// host that reports a device it cannot give, a flag that does nothing without a word to the
/// operator, and a key an operator could set by hand.
#[test]
fn the_hello_reports_no_fuse_key_where_the_probe_fails() {
    let (ran, hello) = crun_hello("hello-fuse-jobs", &["--allow-fuse-jobs"]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(caps["runtime"], "container", "{hello}");
    assert!(caps.get("fuse-jobs").is_none(), "{hello}");
    assert!(caps.get("fuse-uring").is_none(), "{hello}");
    let warning = "js-agent: warning: --allow-fuse-jobs: fuse-jobs is not reported: the kernel's \
                   version cannot be read: /proc/sys/kernel/osrelease: No such file or directory";
    assert_eq!(ran.err.matches(warning).count(), 1, "{}", ran.err);
    assert_eq!(
        ran.err.matches("--allow-fuse-jobs").count(),
        1,
        "{}",
        ran.err
    );

    let (ran, hello) = crun_hello("hello-fuse-jobs-none", &[]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    assert!(hello["capabilities"].get("fuse-jobs").is_none(), "{hello}");
    assert!(!ran.err.contains("--allow-fuse-jobs"), "{}", ran.err);

    for key in ["fuse-jobs", "fuse-uring"] {
        let claim = format!("{key}=true");
        let name = format!("hello-claimed-{key}");
        let (ran, hello) = crun_hello(&name, &["--capability", &claim]);
        assert_eq!(ran.status(), code(2), "{key}: {}", ran.err);
        let said = format!("--capability: {key} is detected and cannot be set");
        assert!(ran.err.contains(&said), "{}", ran.err);
        assert_eq!(hello, Value::Null);
    }
}

/// Proves a crun agent started with `--allow-fuse-device` on a host whose probe cannot pass
/// (the stand-in host has no `/proc/sys/kernel/osrelease`) takes the flag, reports no
/// `fuse-device` (nor either key of the capability mode), and warns once, naming what is
/// missing; that one without the flag says nothing of it; and that the key cannot be given
/// with `--capability`. Catches a host that reports a device it cannot give, the device-only
/// flag reporting the capability mode's keys, and a key an operator could set by hand.
#[test]
fn the_hello_reports_no_fuse_device_key_where_the_probe_fails() {
    let (ran, hello) = crun_hello("hello-fuse-device", &["--allow-fuse-device"]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(caps["runtime"], "container", "{hello}");
    for key in ["fuse-device", "fuse-jobs", "fuse-uring"] {
        assert!(caps.get(key).is_none(), "{key}: {hello}");
    }
    let warning = "js-agent: warning: --allow-fuse-device: fuse-device is not reported: the \
                   kernel's version cannot be read: /proc/sys/kernel/osrelease: No such file or \
                   directory";
    assert_eq!(ran.err.matches(warning).count(), 1, "{}", ran.err);
    assert_eq!(
        ran.err.matches("--allow-fuse-device").count(),
        1,
        "{}",
        ran.err
    );

    let (ran, hello) = crun_hello("hello-fuse-device-none", &[]);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    assert!(
        hello["capabilities"].get("fuse-device").is_none(),
        "{hello}"
    );
    assert!(!ran.err.contains("--allow-fuse-device"), "{}", ran.err);

    let (ran, hello) = crun_hello(
        "hello-claimed-fuse-device",
        &["--capability", "fuse-device=true"],
    );
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let said = "--capability: fuse-device is detected and cannot be set";
    assert!(ran.err.contains(said), "{}", ran.err);
    assert_eq!(hello, Value::Null);
}

/// The answers of a kernel that has none of the system calls of a job's layers and mounts.
fn no_calls() -> [(&'static str, std::io::Result<()>); 4] {
    let missing = || Err(std::io::Error::from_raw_os_error(libc::ENOSYS));
    [
        ("openat2", missing()),
        ("open_tree", missing()),
        ("move_mount", missing()),
        ("mount_setattr", missing()),
    ]
}

/// Proves a crun agent reports `layered-rootfs=true` where the kernel has every system call
/// a job's layers and mounts need, taking `--mount-root` and `--mount-root-ro`; that one on a
/// kernel without them reports none and warns naming each; and that
/// `--capability layered-rootfs=true` is refused naming the flag before a hello is sent.
/// Catches an agent placed jobs with layers it cannot give (an older kernel would refuse
/// each), and a capability an operator could set by hand.
#[test]
fn the_hello_reports_layered_rootfs_only_where_the_kernel_has_its_calls() {
    // Roots of their own: a root may not hold the state root or the scratch root.
    let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "hello-layered-roots");
    let roots = dir.path().display().to_string();
    let given = [
        "--mount-root",
        &format!("data={roots}"),
        "--mount-root-ro",
        &format!("tools={roots}"),
    ];
    let (ran, hello) = crun_hello("hello-layered", &given);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(caps["layered-rootfs"], "true", "{hello} {}", ran.err);
    assert!(!ran.err.contains("the kernel has no"), "{}", ran.err);

    let (ran, hello) = crun_hello_on("hello-layered-old", &[], |host| {
        host.kernel_calls = no_calls
    });
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    assert!(
        hello["capabilities"].get("layered-rootfs").is_none(),
        "{hello}"
    );
    let warned = "js-agent: warning: the kernel has no openat2, open_tree, move_mount, \
                  mount_setattr: no job is given layers or mounts, and the hello does not \
                  report layered-rootfs";
    assert!(ran.err.contains(warned), "{}", ran.err);

    let claimed = ["--capability", "layered-rootfs=true"];
    let (ran, hello) = crun_hello("hello-layered-claimed", &claimed);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let said = "--capability: layered-rootfs is detected and cannot be set";
    assert!(ran.err.contains(said), "{}", ran.err);
    assert_eq!(hello, Value::Null);
}

/// Proves a crun agent given `--mount-provider NAME=SOCKET` reports `mount-provider.NAME=true`
/// for each provider where it reports `layered-rootfs`, and none where the kernel has not the
/// calls of a job's layers and mounts, and that `--capability mount-provider.NAME=true` is
/// refused naming the key before a hello is sent. Catches a server that places a job naming a
/// provider on a host that could not give it, a provider the agent was given and never
/// reports, and a provider an operator could claim by hand.
#[test]
fn the_hello_reports_a_mount_provider_only_where_layered_rootfs_is() {
    let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "hello-providers");
    let socket = |name: &str| format!("{name}={}/{name}.sock", dir.path().display());
    let (first, second) = (socket("tierstore"), socket("cache"));
    let given = [
        "--mount-provider",
        &first,
        "--mount-provider",
        &second,
        "--mount-provider-wait",
        "30",
    ];
    let (ran, hello) = crun_hello("hello-provider", &given);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = &hello["capabilities"];
    assert_eq!(
        caps["mount-provider.tierstore"], "true",
        "{hello} {}",
        ran.err
    );
    assert_eq!(caps["mount-provider.cache"], "true", "{hello}");
    assert_eq!(caps["layered-rootfs"], "true", "{hello}");

    let (ran, hello) = crun_hello_on("hello-provider-old", &given, |host| {
        host.kernel_calls = no_calls
    });
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let caps = hello["capabilities"].as_object().expect("capabilities");
    assert!(
        !caps.keys().any(|key| key.starts_with("mount-provider.")),
        "{hello}"
    );

    let claimed = ["--capability", "mount-provider.tierstore=true"];
    let (ran, hello) = crun_hello("hello-provider-claimed", &claimed);
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    let said = "--capability: mount-provider.tierstore is detected and cannot be set";
    assert!(ran.err.contains(said), "{}", ran.err);
    assert_eq!(hello, Value::Null);
}

/// A heartbeat reply that starts the job `j1` with `isolation = host`.
fn host_start() -> crate::support::Reply {
    let start = JobStartSpec {
        vm_outputs: Vec::new(),
        egress_class: None,
        principal: None,
        job_id: "j1".to_owned(),
        allocation_id: "alloc-j1".to_owned(),
        image: format!("registry.example/job:1@sha256:{}", "ab".repeat(32)),
        command: vec!["--go".to_owned()],
        run: None,
        os: None,
        arch: None,
        env: Default::default(),
        files: Vec::new(),
        booked: BookedResources {
            cpu_millis: 1000,
            memory_bytes: 1 << 30,
            disk_bytes: None,
            gpu_indices: Vec::new(),
            open_files: None,
        },
        wall_ms: 60_000,
        network: Default::default(),
        ports: Vec::new(),
        log_sink: None,
        kind: Default::default(),
        isolation: Isolation::Host,
        fuse: false,
        fuse_device: false,
        layers: Vec::new(),
        mounts: Vec::new(),
        host_ports: Vec::new(),
        placed_at_ms: None,
        xcode: None,
        sizing: None,
    };
    let beat = HeartbeatReply {
        commands: vec![Command::JobStart(Box::new(start))],
        ..HeartbeatReply::default()
    };
    reply(200, serde_json::to_value(beat).expect("a reply"))
}

/// Proves the whole path of `--allow-host-jobs` through a crun agent: the flag reaches the
/// crun plan the runtime is opened from (`host_jobs` set) and the lifecycle, so a host job
/// start delivered in a heartbeat reply is created in the runtime as a host job. Without the
/// flag the same start reaches no runtime, and the plan says host jobs are off. Catches a flag
/// that is reported in the hello but never reaches the lifecycle or the runtime, so an agent
/// that advertises host jobs refuses every one it is sent.
#[test]
fn a_host_job_start_reaches_the_runtime_only_with_allow_host_jobs() {
    let replies = || vec![welcome(1), host_start(), beat_ok(), beat_ok()];
    let (ran, _, allowed) = crun_run("host-jobs-run", &["--allow-host-jobs"], replies(), 3);
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    assert_eq!(*allowed.host_jobs.lock().expect("plans"), [Some(true)]);
    assert_eq!(
        allowed.fake.world.isolations(),
        [("j1".to_owned(), Isolation::Host)]
    );

    let (ran, _, refused) = crun_run("host-jobs-off", &[], replies(), 3);
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    assert_eq!(*refused.host_jobs.lock().expect("plans"), [Some(false)]);
    assert!(refused.fake.world.isolations().is_empty());
}
