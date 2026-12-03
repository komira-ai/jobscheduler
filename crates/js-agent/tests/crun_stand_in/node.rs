//! A node of directories and a script for `crun`.

use std::collections::BTreeMap;
use std::io;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use js_agent::crun::{CgroupSettings, CrunRuntime, CrunSettings, Hooks, HostPorts, config_dir};
use js_agent::image::config_path;
use js_agent::lifecycle::{
    Body, DirLayout, Event, FilesRoot, Lifecycle, RunHandle, RunSpec, Wake, label,
};
use js_agent_wire::{HeartbeatReply, HeldState, JobSpec};
use js_contain::OciConfig;
use js_contain::oci::image::{FetchError, ImageSource, PinnedImage};
use js_contain::oci::{SupervisorId, end_supervisor};
use js_contain::subids::IdFiles;
use js_testkit::dir::TestDir;

/// The first host uid of the subordinate range of the node's job user.
pub const SUB_UID: u32 = 100_000;
/// The pid the stand-in's `crun state` names for a container.
pub const PID: u32 = 4321;
/// The control group [`elsewhere`] says the process [`PID`] runs in.
pub const ELSEWHERE: &str = "/actions/elsewhere";

/// The node's `/proc` by default: the process [`PID`] (which the stand-in's `crun state`
/// names) runs in the control group [`ELSEWHERE`], and the test asserts the path asked for.
/// No test reads the host's own `/proc`, where that pid may be anything.
pub fn elsewhere(path: &str) -> Option<String> {
    assert_eq!(path, format!("/proc/{PID}/cgroup"));
    Some(format!("0::{ELSEWHERE}\n"))
}

/// A `/proc` with no process in it: the process the stand-in's `crun state` names is gone.
pub fn no_process(_path: &str) -> Option<String> {
    None
}
/// The first host gid of the subordinate range.
pub const SUB_GID: u32 = 200_000;

/// Every path given away, with the ids.
pub type Given = Vec<(PathBuf, u32, u32)>;

static GIVEN: Mutex<Given> = Mutex::new(Vec::new());

/// Gives nothing away: notes it, and refuses a path with `refuse` in it. For the `work`
/// directory of a lease in a node named `start-fails` it also puts a directory where the
/// runtime will make its init report, so that `crun` cannot be started.
fn note(path: &Path, uid: u32, gid: u32) -> io::Result<()> {
    let text = path.to_string_lossy();
    if text.contains("refuse") {
        return Err(io::Error::other("refused"));
    }
    if text.contains("unwritable-cgroup") && path.ends_with("cgroup.threads") {
        return Err(io::Error::other("refused"));
    }
    if text.contains("no-bundle") && path.ends_with("work") {
        std::fs::File::create(path.parent().expect("a lease").join("bundle"))?;
    }
    if text.contains("start-fails") && path.ends_with("work") {
        let report = path.parent().expect("a lease").join("init-report");
        std::fs::create_dir(report)?;
    }
    GIVEN
        .lock()
        .expect("given")
        .push((path.to_owned(), uid, gid));
    Ok(())
}

fn clock() -> u64 {
    5_000
}

/// The paths given away below `dir`, in order.
pub fn given(dir: &Path) -> Given {
    let all = GIVEN.lock().expect("given").clone();
    all.into_iter()
        .filter(|(path, _, _)| path.starts_with(dir))
        .collect()
}

/// An image source that fetches nothing: the image of every test is in the store, and one
/// that is not fails to be fetched.
#[derive(Debug)]
pub struct NoImages;

#[async_trait]
impl ImageSource for NoImages {
    async fn fetch(&self, _: &PinnedImage, _: &Path) -> Result<Vec<String>, FetchError> {
        Err(FetchError::Failed("no registry in this test".to_owned()))
    }
}

/// An image source that keeps the config of an image it is asked for, as the registry's does,
/// and counts how often it is asked.
#[derive(Debug)]
pub struct Keeping {
    pub configs: PathBuf,
    pub fetched: std::sync::atomic::AtomicUsize,
}

#[async_trait]
impl ImageSource for Keeping {
    async fn fetch(&self, image: &PinnedImage, _: &Path) -> Result<Vec<String>, FetchError> {
        self.fetched
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        std::fs::write(config_path(&self.configs, &image.digest), CONFIG)
            .map_err(|e| FetchError::Failed(e.to_string()))?;
        Ok(Vec::new())
    }
}

/// An image source whose fetch never ends.
#[derive(Debug)]
pub struct Endless;

#[async_trait]
impl ImageSource for Endless {
    async fn fetch(&self, _: &PinnedImage, _: &Path) -> Result<Vec<String>, FetchError> {
        std::future::pending().await
    }
}

/// The config of the image of every test: an entrypoint, an environment and no layers.
const CONFIG: &str =
    r#"{"config":{"Entrypoint":["/bin/tool"],"Env":["A=1"]},"rootfs":{"diff_ids":[]}}"#;

/// The stand-in. Its behaviour is chosen by the end of the container's name (a run id such
/// as `r1-hold`). `delete` makes the lease cgroup's files go, as removing a cgroup does,
/// and fails when the node has a file `delete-fails`; for a container `*-delhold` it first
/// waits until the test writes the pipe `release-<name>` the test made. `state` notes each ask in
/// `asks-<name>` and says the container runs with the pid [`PID`], except for a container
/// `*-nopid` or `*-deaf` (it fails: no container), `*-late` (it fails twice, then names it),
/// `*-badpid` (a state with no pid) and `*-hugepid` (a pid out of range); those but `*-nopid`
/// run until they are killed and ignore SIGTERM, as `*-wired` does, and `*-nopid` exits at once
/// with a `crun` error in its log. `*-stuckcg` runs as `*-wired` does after it left a cgroup `left`, with a
/// file in it, below its lease's cgroup (so that the lease's cgroup cannot be removed until
/// the test removes it); its `state` names the pid only once that is there. `*-sayexit` writes
/// a word to each stream and exits 5; `*-big` makes its container's cgroup and writes 10 MiB
/// to each stream; `delete` also clears the `cgroup.procs` that
/// [`Node::place`] writes in the `ctr` cgroup below the lease's (and nothing else there).
const CRUN: &str = r#"#!/bin/sh
MOUNT=@MOUNT@
DIR=@DIR@
root=; log=; bundle=; cmd=; rest=
while [ $# -gt 0 ]; do
  case "$1" in
    --root) root=$2; shift 2;;
    --log) log=$2; shift 2;;
    --log-format|--pid-file|--console-socket|--signal) shift 2;;
    --bundle|-b) bundle=$2; shift 2;;
    -*) shift;;
    *) if [ -z "$cmd" ]; then cmd=$1; else rest="$rest $1"; fi; shift;;
  esac
done
set -- $rest
name=$1
cg="$MOUNT/actions/$name"
case "$cmd" in
  run)
    mkdir -p "$root/$name"
    echo $$ > "$root/pid"
    case "$name" in
      *-exit) exit 3;;
      *-say) echo to-stdout; echo to-stderr >&2; exit 0;;
      *-big)
        mkdir -p "$cg/ctr"
        head -c 10485760 /dev/zero
        head -c 10485760 /dev/zero >&2
        exit 0;;
      *-sayexit) echo to-stdout; echo to-stderr >&2; exit 5;;
      *-fail) echo '{"level":"error","msg":"cgroup: no"}' >> "$log"; exit 1;;
      *-oom) printf 'low 0\nhigh 0\nmax 1\noom 1\noom_kill 1\n' > "$cg/memory.events"; exit 137;;
      *-busy) printf 'low 0\nhigh 0\nmax 0\noom 0\noom_kill 1\n' > "$cg/memory.events"; exit 137;;
      *-hold)
        mkfifo "$root/gate"
        cat "$root/gate" > /dev/null 2>&1 &
        c=$!
        trap 'kill $c; exit 143' TERM
        echo up > "$DIR/ready-$name"
        wait $c;;
      *-stubborn|*-killhang)
        trap '' TERM
        mkfifo "$cg/cgroup.kill"
        echo up > "$DIR/ready-$name"
        read x < "$cg/cgroup.kill"
        exit 137;;
      *-stuck)
        trap '' TERM
        mkfifo "$root/gate"
        echo up > "$DIR/ready-$name"
        read x < "$root/gate"
        exit 137;;
      *-wired|*-late|*-deaf|*-badpid|*-hugepid) trap '' TERM; exec sleep 600;;
      *-nopid) echo '{"level":"error","msg":"no container made"}' >> "$log"; exit 1;;
      *-stuckcg) mkdir -p "$cg/left"; : > "$cg/left/held"; trap '' TERM; exec sleep 600;;
      *) exit 0;;
    esac;;
  kill)
    case "$name" in *-killhang) exec sleep 600;; esac
    kill -TERM "$(cat "$root/pid")";;
  delete)
    if [ -e "$DIR/delete-fails" ]; then echo boom >&2; exit 1; fi
    case "$name" in *-delhold) read x < "$DIR/release-$name";; esac
    find "$cg" -maxdepth 1 ! -type d -delete 2>/dev/null
    rm -f "$cg/ctr/cgroup.procs"
    rmdir "$root/$name" 2>/dev/null
    exit 0;;
  state)
    echo ask >> "$DIR/asks-$name"
    case "$name" in
      *-nopid|*-deaf) echo "no container $name" >&2; exit 1;;
      *-badpid) echo '{"status":"running"}'; exit 0;;
      *-hugepid) echo '{"pid":99999999999}'; exit 0;;
      *-stuckcg) [ -e "$cg/left/held" ] || { echo "no container $name yet" >&2; exit 1; };;
      *-late)
        if [ "$(wc -l < "$DIR/asks-$name")" -le 2 ]; then
          echo "no container $name yet" >&2; exit 1
        fi;;
    esac
    echo '{"status":"running","pid":4321}';;
esac
"#;

/// A node: ids, id tools, the stand-in, cgroup directories and an image in the store.
pub struct Node {
    pub dir: TestDir,
    pub scratch: PathBuf,
    pub cgroups: PathBuf,
    pub uid: u32,
    pub gid: u32,
    pub digest: String,
    /// The slot of each run id [`Node::spec`] was asked for, in the order asked: a run's
    /// container user is its slot's, and runs that stand at once hold users of their own.
    slots: std::sync::Mutex<BTreeMap<String, u32>>,
}

/// A test that ends with a run still standing (passed or failed) leaves no process: the node,
/// as it is dropped, ends the supervisor of every lease its ledger's sidecars name
/// ([`Node::end_supervisors`]) and returns once each is gone. One that is only exiting is
/// waited for too, so its process (in a coverage build, the profile it writes as it exits)
/// is done before the test is.
impl Drop for Node {
    fn drop(&mut self) {
        for id in self.end_supervisors() {
            while id.alive() {
                std::thread::yield_now();
            }
        }
    }
}

impl Node {
    /// Ends the supervisor of every lease the ledger's sidecars name that is still a process
    /// of this node (its command line names the node's directory, so a pid a process of
    /// another test or of the host was given since is never signalled), as the runtime ends
    /// one ([`end_supervisor`]): its process group is killed unless its lease holds its exit
    /// record, which a supervisor writes as its run ends, before it exits. A kill then would
    /// cut its exit short, and in a coverage build the profile it writes as it exits, which
    /// then cannot be read and fails the merge of every other. Returns the supervisors it
    /// named.
    pub fn end_supervisors(&self) -> Vec<SupervisorId> {
        let Ok(sidecars) = std::fs::read_dir(self.scratch.join("oci-labels")) else {
            return Vec::new();
        };
        let mine = self.dir.display().to_string();
        let mut named = Vec::new();
        for sidecar in sidecars.flatten() {
            let path = sidecar.path();
            let record = std::fs::read_to_string(&path)
                .ok()
                .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok());
            let id = record.and_then(|record| {
                Some(SupervisorId {
                    pid: u32::try_from(record["supervisor"]["pid"].as_u64()?).ok()?,
                    start: record["supervisor"]["start"].as_u64()?,
                })
            });
            let (Some(id), Some(name)) = (id, path.file_stem()) else {
                continue;
            };
            let line = std::fs::read(format!("/proc/{}/cmdline", id.pid));
            if line.is_ok_and(|line| String::from_utf8_lossy(&line).contains(&mine)) {
                end_supervisor(id, &self.scratch.join(name));
                named.push(id);
            }
        }
        named
    }
}

impl Node {
    /// A node for the test `name` (a name with `refuse` in it has paths that cannot be given
    /// away; one with `start-fails` has runs whose `crun` cannot be started).
    pub fn new(name: &str) -> Self {
        let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), name);
        let (uid, gid) = (
            rustix::process::getuid().as_raw(),
            rustix::process::getgid().as_raw(),
        );
        let ids = IdFiles::in_dir(&dir.join("ids"));
        std::fs::create_dir_all(dir.join("ids")).expect("ids");
        std::fs::write(&ids.passwd, "root:x:0:0::/:/bin/sh\n").expect("passwd");
        std::fs::write(&ids.subuid, format!("{uid}:{SUB_UID}:65536\n")).expect("subuid");
        std::fs::write(&ids.subgid, format!("{uid}:{SUB_GID}:65536\n")).expect("subgid");
        let tools = dir.join("tools");
        std::fs::create_dir_all(&tools).expect("tools");
        for tool in ["newuidmap", "newgidmap"] {
            let path = tools.join(tool);
            std::fs::write(&path, b"#!/bin/true\n").expect("tool");
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o4755))
                .expect("chmod");
        }
        let cgroups = dir.join("cgroup");
        for part in ["root", "refuse-root", "actions"] {
            std::fs::create_dir_all(cgroups.join(part)).expect("cgroup");
        }
        // The files the runtime gives to the job user exist in a cgroup directory.
        let files = [
            ("root", "cgroup.procs"),
            ("actions", "cgroup.procs"),
            ("actions", "cgroup.threads"),
            ("actions", "cgroup.subtree_control"),
        ];
        for (part, file) in files {
            std::fs::write(cgroups.join(part).join(file), b"").expect("a cgroup file");
        }
        let script = CRUN
            .replace("@MOUNT@", &cgroups.display().to_string())
            .replace("@DIR@", &dir.display().to_string());
        let crun = dir.join("crun");
        std::fs::write(&crun, script).expect("crun");
        std::fs::set_permissions(&crun, std::fs::Permissions::from_mode(0o755)).expect("chmod");
        let digest = format!("sha256:{}", "ab".repeat(32));
        let scratch = dir.join("oci");
        let hex = &digest[7..];
        std::fs::create_dir_all(scratch.join("oci-images").join(hex).join("rootfs"))
            .expect("image");
        std::fs::create_dir_all(config_dir(&scratch)).expect("configs");
        std::fs::write(config_dir(&scratch).join(format!("{hex}.json")), CONFIG).expect("config");
        Self {
            dir,
            scratch,
            cgroups,
            uid,
            gid,
            digest,
            slots: std::sync::Mutex::default(),
        }
    }

    /// The settings of a runtime on this node, with the agent's cgroup `root`.
    pub fn settings(&self, root: &str) -> CrunSettings {
        CrunSettings {
            oci: OciConfig {
                runtime: self.dir.join("crun"),
                // The agent's own binary: it answers the supervisor's helper mode.
                daemon: PathBuf::from(env!("CARGO_BIN_EXE_js-agent")),
                id_files: IdFiles::in_dir(&self.dir.join("ids")),
                check_search: false,
                id_tool_path: Some(self.dir.join("tools").into_os_string()),
                job_user: Some((self.uid, self.gid)),
                ..OciConfig::default()
            },
            scratch: self.scratch.clone(),
            cgroups: CgroupSettings {
                mount: self.cgroups.clone(),
                root: root.to_owned(),
                actions: "/actions".to_owned(),
            },
            host_id: "node-1".to_owned(),
            pull_threads: 1,
            files: None,
            egress: None,
            gpus: None,
            image_budget: None,
            host_jobs: false,
            host_ports: HostPorts::default(),
            fs: None,
            cpu_ceiling: None,
            cpu_series: false,
            memory_series: false,
        }
    }

    /// The settings of a runtime on this node as an agent started with no flag of the job's
    /// container user opens it, with the agent's cgroup `root`.
    pub fn settings_by_default(&self, root: &str) -> CrunSettings {
        self.settings(root)
    }

    /// The hooks: nothing is given away, the clock reads 5000, the monotonic clock stands still
    /// (so a run's CPU has no peak: no time passes), the waits are as given, and the `/proc` of
    /// the node is [`elsewhere`]'s. A supervisor a removal ends by force is waited for until it
    /// is gone (the force wait is [`LONG`]): how long a process sent SIGKILL takes to go is the
    /// kernel's, and a loaded host takes longer than any short wait a test could pick. Only a
    /// test of a supervisor the kill cannot end sets a force wait of its own.
    pub fn hooks(kill_wait: Duration, pull_limit: Duration) -> Hooks {
        Hooks {
            chown: note,
            now_ms: clock,
            mono_us: || 7_000_000,
            kill_wait,
            force_wait: LONG,
            pull_limit,
            call_limit: LONG,
            proc_read: elsewhere,
        }
    }

    /// A runtime on this node whose waits are long.
    pub fn open(&self) -> CrunRuntime {
        self.open_with(Self::hooks(LONG, LONG), Arc::new(NoImages))
    }

    /// A runtime on this node whose waits are long, opened from
    /// [`Node::settings_by_default`].
    pub fn open_by_default(&self) -> CrunRuntime {
        let settings = self.settings_by_default("/root");
        let hooks = Self::hooks(LONG, LONG);
        CrunRuntime::open_with(settings, Arc::new(NoImages), hooks).expect("opens")
    }

    /// A runtime whose wait after a kill is spent at once.
    pub fn open_impatient(&self) -> CrunRuntime {
        self.open_with(Self::hooks(Duration::ZERO, LONG), Arc::new(NoImages))
    }

    /// A runtime with the hooks and image source given.
    pub fn open_with(&self, hooks: Hooks, source: Arc<dyn ImageSource>) -> CrunRuntime {
        CrunRuntime::open_with(self.settings("/root"), source, hooks).expect("opens")
    }

    /// The image of every run, with a tag.
    pub fn image(&self) -> String {
        format!("registry.example/job:1@{}", self.digest)
    }

    /// A run `run_id` of the image, with the argument `--go`, in the slot of its own the
    /// node gives the run id (the same each time it is asked).
    pub fn spec(&self, run_id: &str) -> RunSpec {
        let scratch = self.dir.join("runs").join(run_id);
        std::fs::create_dir_all(&scratch).expect("scratch");
        let mut slots = self.slots.lock().expect("slots");
        let next = u32::try_from(slots.len()).expect("a slot");
        let slot = *slots.entry(run_id.to_owned()).or_insert(next);
        drop(slots);
        RunSpec {
            run_id: run_id.to_owned(),
            body: Body::Container {
                image: self.image(),
                args: vec!["--go".to_owned()],
            },
            env: Vec::new(),
            cpu_millis: 1500,
            memory_bytes: 1 << 30,
            pids: None,
            gpu_indices: Vec::new(),
            mounts: Vec::new(),
            scratch,
            files: None,
            slot,
            isolation: js_agent_wire::Isolation::Contained,
            fuse: false,
            bundle: None,
            labels: BTreeMap::from([(label::RUN.to_owned(), run_id.to_owned())]),
            network: Default::default(),
            ports: Vec::new(),
            host_ports: Vec::new(),
            log_sink: None,
            xcode: None,
        }
    }

    /// A run `run_id` of the image as a job start makes it: keyed by job, with the labels of
    /// a booking (the allocation `lease-<run id>`, the wall-time limit `wall_ms`), so that a
    /// restarted runtime can adopt it and a lifecycle lists it among its jobs.
    pub fn job(&self, run_id: &str, wall_ms: u64) -> RunSpec {
        let mut spec = self.spec(run_id);
        let own = [
            (label::KEYING, "job".to_owned()),
            (label::LEASE, format!("lease-{run_id}")),
            (label::CPU_MILLIS, spec.cpu_millis.to_string()),
            (label::MEMORY_BYTES, spec.memory_bytes.to_string()),
            (label::DISK_BYTES, "2048".to_owned()),
            (label::GPUS, String::new()),
            (label::SLOT, spec.slot.to_string()),
            (label::WALL_MS, wall_ms.to_string()),
        ];
        spec.labels
            .extend(own.map(|(key, value)| (key.to_owned(), value)));
        spec
    }

    /// Puts the process `pid` into the container's cgroup of the lease `name` (`ctr`, below
    /// the lease's cgroup), as `crun` does with the container's init.
    pub fn place(&self, name: &str, pid: u32) {
        let ctr = self.cgroup_of(name).join("ctr");
        std::fs::create_dir_all(&ctr).expect("the container's cgroup");
        std::fs::write(ctr.join("cgroup.procs"), format!("{pid}\n")).expect("its processes");
    }

    /// The sidecar of the lease `name`.
    pub fn sidecar(&self, name: &str) -> PathBuf {
        self.scratch.join("oci-labels").join(format!("{name}.json"))
    }

    /// Makes the pipe the script of the container `name` opens when it is up. Make it
    /// before the run is created.
    pub fn pipe(&self, name: &str) {
        let pipe = self.dir.join(format!("ready-{name}"));
        let made = Command::new("mkfifo").arg(&pipe).status().expect("mkfifo");
        assert!(made.success());
    }

    /// Waits for the script of the container `id` to say it is up.
    pub fn up(&self, id: &RunHandle) {
        let said = std::fs::read_to_string(self.dir.join(format!("ready-{}", id.0)));
        assert_eq!(said.expect("read the pipe").trim(), "up");
    }

    /// The cgroup directory of the lease of the container `name`.
    pub fn cgroup_of(&self, name: &str) -> PathBuf {
        self.cgroups.join("actions").join(name)
    }

    /// The directory of the lease of the container `name`.
    pub fn lease_of(&self, name: &str) -> PathBuf {
        self.scratch.join(name)
    }

    /// A run files root of the layout the job user needs, in a directory of the system's
    /// temporary directory (every directory above it can be searched by others, which the
    /// checkout's may not be). The directory goes with the first value.
    pub fn files_root(&self) -> (TestDir, FilesRoot) {
        let dir = TestDir::under(std::env::temp_dir(), "js-stand-in-files");
        let root = dir.join("files");
        std::fs::create_dir_all(&root).expect("files");
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o711)).expect("mode");
        let files = FilesRoot::open_with(&root, DirLayout::Searchable).expect("a files root");
        (dir, files)
    }
}

/// A wait no test comes to the end of.
pub const LONG: Duration = Duration::from_secs(3600);

/// A lifecycle whose runtime's rings a test waits on: the runtime makes and starts a
/// container off the caller's thread and rings when it is done, and the lifecycle takes the
/// answer at its next step, as the worker does when it is woken.
pub struct Ringing {
    life: Lifecycle,
    rung: Receiver<()>,
}

impl Ringing {
    /// `life`, its runtime's rings sent to the test.
    pub fn new(life: Lifecycle) -> Self {
        let (ring, rung) = channel();
        let wake = Wake::new(move || {
            let _ = ring.send(());
        });
        Self {
            life: life.with_wake(wake),
            rung,
        }
    }

    /// Applies `reply` and steps until no start waits for its create: the events of all of
    /// it, in order.
    pub fn apply_and_create(&mut self, reply: &HeartbeatReply) -> Vec<Event> {
        let mut events = self.life.apply(reply);
        events.extend(self.until_created());
        events
    }

    /// Starts `spec` through [`Lifecycle::start_spec`] and steps until no start waits for its
    /// create: the events of all of it, in order.
    pub fn start_spec_and_create(&mut self, spec: &JobSpec) -> Vec<Event> {
        let mut events = self.life.start_spec(spec);
        events.extend(self.until_created());
        events
    }

    /// Steps until no job is held as starting, each step after a ring of the
    /// runtime: the events of the steps.
    pub fn until_created(&mut self) -> Vec<Event> {
        let mut events = Vec::new();
        while self.starting() {
            self.rung.recv_timeout(LONG).expect("the runtime rang");
            events.extend(self.life.step());
        }
        events
    }

    /// Steps, each step after a ring of the runtime, until `done` says so of the lifecycle:
    /// the events of the steps. Unlike [`Ringing::until_created`] it does not wait for the
    /// starts that are held, so a test can watch one start finish while another is held.
    pub fn until(&mut self, mut done: impl FnMut(&Lifecycle) -> bool) -> Vec<Event> {
        let mut events = Vec::new();
        while !done(&self.life) {
            self.rung.recv_timeout(LONG).expect("the runtime rang");
            events.extend(self.life.step());
        }
        events
    }

    fn starting(&self) -> bool {
        let jobs = self.life.held_jobs();
        jobs.iter().any(|job| job.state == HeldState::Starting)
    }
}

impl std::ops::Deref for Ringing {
    type Target = Lifecycle;

    fn deref(&self) -> &Lifecycle {
        &self.life
    }
}

impl std::ops::DerefMut for Ringing {
    fn deref_mut(&mut self) -> &mut Lifecycle {
        &mut self.life
    }
}
