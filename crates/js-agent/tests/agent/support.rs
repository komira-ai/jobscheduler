//! What the tests share: recorded program output, fake hosts, a scripted transport, and
//! a sleeper and a jitter that a test decides.

use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use js_agent::{
    Answer, CommandRunner, Connector, Dialer, FileReader, Handle, Jitter, Login, Machine, Platform,
    Services, Sleeper, Streams, Transport, Wake, run_with_exec,
};
use js_agent_wire::{Hello, Phase, ProtocolRange, WireShape};
use js_client::ClientError;
use js_testkit::dir::TestDir;
use serde_json::{Value, json};

use crate::bounds::{self, Capped, SENT_LIMIT, WakeBudget};
use crate::bundle::fake::FakeHost;
use crate::jobs::fake::FakeMachine;

/// The pool the tests' hosts ask to join.
pub const POOL: &str = "macs";

/// The session secret of the scripted welcomes. A test that looks for it in output is
/// looking for a leak.
pub const SECRET: &str = "sess-secret-0001-abcdefghijklmnop";

/// A directory under the target directory that holds one test's files and is removed when
/// the test ends.
pub struct Scratch {
    dir: PathBuf,
    _owner: TestDir,
}

impl Scratch {
    pub fn new(name: &str) -> Self {
        bounds::install();
        let owner = TestDir::under(
            Path::new(env!("CARGO_TARGET_TMPDIR")).join("js-agent"),
            name,
        );
        Self {
            dir: owner.path().to_path_buf(),
            _owner: owner,
        }
    }

    pub fn path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    /// Writes `text` to the file `name` with `mode` and returns its path.
    pub fn write(&self, name: &str, text: &str, mode: u32) -> PathBuf {
        let path = self.path(name);
        fs::write(&path, text).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
        path
    }
}

/// Asserts that two scratch directories made under one name are two directories: the
/// second one's set-up does not remove the first one's file and dropping the second does
/// not remove the first. It catches a path named by the test alone, which two tests of
/// one name, or two runs of one test binary at once, would share and delete under each
/// other.
#[test]
fn scratches_of_one_name_are_separate_and_each_removes_only_itself() {
    let first = Scratch::new("same-name");
    first.write("f", "one", 0o600);
    let second = Scratch::new("same-name");
    assert_ne!(first.path("f"), second.path("f"));
    assert!(
        first.path("f").exists(),
        "a second scratch removed the first"
    );
    second.write("f", "two", 0o600);
    let kept = first.path("f");
    drop(second);
    assert_eq!(fs::read(kept).unwrap(), b"one");
}

/// The probes' command lines. Every program is named by its absolute path: the agent never
/// looks a helper up on the `PATH` it inherited.
pub const NVIDIA_CMD: &str = "/usr/bin/nvidia-smi --query-gpu=index,uuid,name,memory.total \
     --format=csv,noheader,nounits";
pub const PROFILER_CMD: &str = "/usr/sbin/system_profiler SPDisplaysDataType -json";
pub const CPU_CMD: &str = "/usr/bin/getconf _NPROCESSORS_ONLN";
pub const MEMSIZE_CMD: &str = "/usr/sbin/sysctl -n hw.memsize";
pub const OS_VERSION_CMD: &str = "/usr/sbin/sysctl -n kern.osproductversion";
pub const IOREG_CMD: &str = "/usr/sbin/ioreg -rd1 -c IOPlatformExpertDevice";

/// `nvidia-smi --query-gpu=index,uuid,name,memory.total --format=csv,noheader,nounits` on
/// a host with two A100s.
pub const NVIDIA_TWO_A100: &str =
    "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA A100-SXM4-80GB, 81920
1, GPU-77a0c2d4-5e19-4b3f-8c66-0d9e1f2a3b02, NVIDIA A100-SXM4-80GB, 81920
";

/// The same command on a host with an A100 and an H100.
pub const NVIDIA_MIXED: &str =
    "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA A100-SXM4-80GB, 81920
1, GPU-88b1d3e5-6f2a-4c40-9d77-1e0f2a3b4c03, NVIDIA H100 80GB HBM3, 81559
";

/// `system_profiler SPDisplaysDataType -json` on an Apple silicon Mac.
pub const APPLE_M2: &str = r#"{
  "SPDisplaysDataType" : [
    {
      "_name" : "Apple M2 Pro",
      "spdisplays_mtlgpufamilysupport" : "spdisplays_metal3",
      "spdisplays_ndrvs" : [
        {
          "_name" : "Color LCD",
          "_spdisplays_display-product-id" : "ae2c",
          "spdisplays_main" : "spdisplays_yes"
        }
      ],
      "spdisplays_vendor" : "sppci_vendor_Apple",
      "sppci_bus" : "spdisplays_builtin",
      "sppci_cores" : "19",
      "sppci_device_type" : "spdisplays_gpu",
      "sppci_model" : "Apple M2 Pro"
    }
  ]
}
"#;

/// The same command on an Intel Mac whose only GPU is AMD's.
pub const AMD_MAC: &str = r#"{
  "SPDisplaysDataType" : [
    {
      "_name" : "AMD Radeon Pro 5500M",
      "spdisplays_vendor" : "sppci_vendor_amd",
      "sppci_bus" : "spdisplays_pcie_device",
      "sppci_device_type" : "spdisplays_gpu",
      "sppci_model" : "AMD Radeon Pro 5500M"
    }
  ]
}
"#;

/// `/proc/meminfo` of a host with 32 GiB.
pub const MEMINFO: &str = "MemTotal:       33554432 kB
MemFree:         1048576 kB
MemAvailable:   20971520 kB
";

/// The machine id of the Linux fake host.
pub const MACHINE_ID: &str = "3f0a6c1d9e8b4a7c92d1e5f60718293a";

/// The platform UUID of the Mac fake host.
pub const PLATFORM_UUID: &str = "6B1A0C2E-1111-4222-8333-444455556666";

/// `ioreg -rd1 -c IOPlatformExpertDevice` on a Mac.
pub fn ioreg() -> String {
    format!(
        "+-o Root  <class IORegistryEntry, id 0x100000100, retain 20>
  +-o J314sAP  <class IOPlatformExpertDevice, id 0x10000020f, registered, matched, active, busy 0 (97 ms), retain 40>
    {{
      \"IOPlatformSerialNumber\" = \"XXXXXXXXXX\"
      \"IOPlatformUUID\" = \"{PLATFORM_UUID}\"
    }}
"
    )
}

/// A program's line (the program and its arguments joined with spaces) and its whole
/// environment.
pub type RanWith = (String, Vec<(String, String)>);

/// Files a program wrote, by path: what a [`FakeFiles`] that shares them reads before its own.
pub type Written = Rc<RefCell<BTreeMap<String, String>>>;

/// Programs and their recorded output. A program not listed is not found.
#[derive(Clone, Default)]
pub struct FakeCommands {
    answers: BTreeMap<String, Result<String, String>>,
    /// The file each line writes when it succeeds, as a path and its new text.
    effects: BTreeMap<String, (String, String)>,
    /// What the programs wrote ([`FakeCommands::with_effect`]).
    pub written: Written,
    pub ran: Rc<RefCell<Vec<String>>>,
    /// The environment of each program run with both streams read, by its line.
    pub envs: Rc<RefCell<Vec<RanWith>>>,
}

impl FakeCommands {
    pub fn with(mut self, line: &str, answer: Result<&str, &str>) -> Self {
        let answer = answer.map(str::to_owned).map_err(str::to_owned);
        self.answers.insert(line.to_owned(), answer);
        self
    }

    /// `line` succeeds, printing nothing, and writes `text` to the file at `path` (as
    /// `systemctl set-property` writes a cgroup's file): a [`FakeFiles`] that shares
    /// [`FakeCommands::written`] reads it from then on.
    #[cfg(target_os = "linux")]
    pub fn with_effect(mut self, line: &str, path: &str, text: &str) -> Self {
        self.answers.insert(line.to_owned(), Ok(String::new()));
        let effect = (path.to_owned(), text.to_owned());
        self.effects.insert(line.to_owned(), effect);
        self
    }
}

impl CommandRunner for FakeCommands {
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        let line = format!("{program} {}", args.join(" "));
        self.ran.borrow_mut().push(line.clone());
        if let Some((path, text)) = self.effects.get(&line) {
            self.written.borrow_mut().insert(path.clone(), text.clone());
        }
        self.answers
            .get(&line)
            .cloned()
            .unwrap_or_else(|| Err(format!("{program}: not found")))
    }

    fn run_in(
        &self,
        program: &str,
        args: &[&str],
        _env: &[(&str, &str)],
    ) -> Result<String, String> {
        self.run(program, args)
    }
}

/// [`FakeCommands`] as the agent under test runs them: a program run with both streams read
/// is answered from the same table (the answer is the standard output, the standard error
/// is empty), and its environment is recorded in [`FakeCommands::envs`].
pub struct Streaming<'a>(pub &'a FakeCommands);

impl CommandRunner for Streaming<'_> {
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        self.0.run(program, args)
    }

    fn run_in(&self, program: &str, args: &[&str], env: &[(&str, &str)]) -> Result<String, String> {
        self.0.run_in(program, args, env)
    }

    fn run_streams(
        &self,
        program: &str,
        args: &[&str],
        env: &[(&str, &str)],
        _keep: usize,
        _limit: Duration,
    ) -> Result<Streams, String> {
        let line = format!("{program} {}", args.join(" "));
        let env = env.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned()));
        self.0.envs.borrow_mut().push((line, env.collect()));
        self.0.run(program, args).map(|stdout| Streams {
            stdout: stdout.into_bytes(),
            ..Streams::default()
        })
    }
}

/// Files and their text. A file not listed does not exist.
#[derive(Clone, Default)]
pub struct FakeFiles {
    files: BTreeMap<String, String>,
    links: BTreeMap<String, String>,
    /// The names in each directory that can be listed.
    dirs: BTreeMap<PathBuf, Vec<String>>,
    /// Directories that exist and cannot be listed.
    unlistable: Vec<PathBuf>,
    /// What the files read for their owner and mode (`--host-id-from-facts`) are.
    facts: BTreeMap<String, js_agent::flags_file::FileFacts>,
    /// Paths under a prefix share a device.
    devices: Vec<(PathBuf, u64)>,
    /// Paths under a prefix cannot be looked at.
    unlooked: Vec<PathBuf>,
    disk_under: Vec<PathBuf>,
    /// Files the programs wrote, read before the ones listed ([`FakeFiles::sharing`]).
    written: Written,
}

impl FakeFiles {
    /// The files `commands` writes are read from here too, in place of the ones listed.
    #[cfg(target_os = "linux")]
    pub fn sharing(mut self, commands: &FakeCommands) -> Self {
        self.written = commands.written.clone();
        self
    }

    pub fn with(mut self, path: &str, text: &str) -> Self {
        self.files.insert(path.to_owned(), text.to_owned());
        self
    }

    /// The file at `path` is what `facts` says (as a facts file is read, with its owner and
    /// mode).
    pub fn with_facts(mut self, path: &str, facts: js_agent::flags_file::FileFacts) -> Self {
        self.facts.insert(path.to_owned(), facts);
        self
    }

    /// The directory `dir` holds the entries `names`.
    pub fn with_dir(mut self, dir: &str, names: &[&str]) -> Self {
        self.dirs.insert(
            PathBuf::from(dir),
            names.iter().map(|name| (*name).to_owned()).collect(),
        );
        self
    }

    /// The directory `dir` exists and cannot be listed (permission denied).
    pub fn with_unlistable_dir(mut self, dir: &str) -> Self {
        self.unlistable.push(PathBuf::from(dir));
        self
    }

    /// The file at `path` does not exist.
    pub fn without(mut self, path: &str) -> Self {
        self.files.remove(path);
        self
    }

    /// The link at `path` points at `target`.
    pub fn with_link(mut self, path: &str, target: &str) -> Self {
        self.links.insert(path.to_owned(), target.to_owned());
        self
    }

    /// The link at `path` cannot be read.
    #[cfg(target_os = "linux")]
    pub fn without_link(mut self, path: &str) -> Self {
        self.links.remove(path);
        self
    }

    /// Everything under `prefix` is on the device `device`; any other path is on a device
    /// of its own.
    pub fn with_device_under(mut self, prefix: &Path, device: u64) -> Self {
        self.devices.push((prefix.to_path_buf(), device));
        self
    }

    /// Everything under `prefix` is on a disk, not on a tmpfs (every other path is on one).
    pub fn disk_under(mut self, prefix: &Path) -> Self {
        self.disk_under.push(prefix.to_path_buf());
        self
    }

    /// Nothing under `prefix` can be looked at.
    pub fn unlooked_under(mut self, prefix: &Path) -> Self {
        self.unlooked.push(prefix.to_path_buf());
        self
    }
}

impl FileReader for FakeFiles {
    fn entries(&self, dir: &Path) -> std::io::Result<Vec<String>> {
        if self.unlistable.iter().any(|denied| denied == dir) {
            return Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied));
        }
        self.dirs
            .get(dir)
            .cloned()
            .ok_or_else(|| std::io::Error::from(std::io::ErrorKind::NotFound))
    }

    fn facts(&self, path: &Path) -> std::io::Result<js_agent::flags_file::FileFacts> {
        self.facts
            .get(path.to_string_lossy().as_ref())
            .cloned()
            .ok_or_else(|| std::io::Error::from(std::io::ErrorKind::NotFound))
    }

    fn read(&self, path: &str) -> Result<String, String> {
        if let Some(text) = self.written.borrow().get(path) {
            return Ok(text.clone());
        }
        self.files
            .get(path)
            .cloned()
            .ok_or_else(|| format!("{path}: No such file or directory"))
    }

    fn link(&self, path: &str) -> Result<String, String> {
        self.links
            .get(path)
            .cloned()
            .ok_or_else(|| format!("{path}: No such file or directory"))
    }

    fn is_tmpfs(&self, path: &Path) -> Result<bool, String> {
        if self.unlooked.iter().any(|prefix| path.starts_with(prefix)) {
            return Err(format!("{}: Permission denied", path.display()));
        }
        match self
            .disk_under
            .iter()
            .any(|prefix| path.starts_with(prefix))
        {
            true => Ok(false),
            false => Ok(true),
        }
    }

    fn device(&self, path: &Path) -> Result<u64, String> {
        if self.unlooked.iter().any(|prefix| path.starts_with(prefix)) {
            return Err(format!("{}: Permission denied", path.display()));
        }
        let shared = self
            .devices
            .iter()
            .find(|(prefix, _)| path.starts_with(prefix));
        Ok(shared.map_or_else(
            || {
                let mut hasher = std::hash::DefaultHasher::new();
                std::hash::Hash::hash(path, &mut hasher);
                std::hash::Hasher::finish(&hasher) | (1 << 63)
            },
            |(_, device)| *device,
        ))
    }
}

/// A machine as the probes see it.
#[derive(Clone)]
pub struct Host {
    pub platform: Platform,
    pub commands: FakeCommands,
    pub files: FakeFiles,
    /// The agent's effective user id.
    pub euid: u32,
    /// Where the check of the directories above a scratch root begins (`/` as in production).
    pub ancestors_floor: PathBuf,
    /// The owner a `--registry-credentials` file must have (root, as in production).
    pub secret_owner: u32,
    /// Where the Xcodes are looked for (`/Applications`, as in production).
    pub applications: PathBuf,
    /// Who besides root may own an Xcode app and the directories above it (root, as in
    /// production).
    pub xcode_owner: u32,
}

impl Host {
    /// Where the agent looks for the Xcodes of this host, and whose they must be.
    pub fn site(&self) -> js_agent::xcode::Site<'_> {
        js_agent::xcode::Site {
            applications: &self.applications,
            owner: self.xcode_owner,
        }
    }
}

pub fn platform(os: &str, arch: &str) -> Platform {
    Platform {
        os: os.to_owned(),
        arch: arch.to_owned(),
    }
}

/// A Linux host with 8 CPUs, 32 GiB and two A100s.
pub fn linux_host() -> Host {
    Host {
        platform: platform("linux", "x86_64"),
        commands: FakeCommands::default()
            .with(CPU_CMD, Ok("8\n"))
            .with(NVIDIA_CMD, Ok(NVIDIA_TWO_A100)),
        files: FakeFiles::default()
            .with("/proc/meminfo", MEMINFO)
            .with("/etc/machine-id", &format!("{MACHINE_ID}\n"))
            .with("/proc/2/stat", "2 (kthreadd) S 0 0 0 0")
            .with("/proc/1/cgroup", "0::/init.scope\n")
            .with_link("/proc/self/ns/pid", "pid:[4026531836]")
            .with_link("/proc/1/ns/pid", "pid:[4026531836]")
            .with_link("/proc/self/ns/mnt", "mnt:[4026531841]")
            .with_link("/proc/1/ns/mnt", "mnt:[4026531841]"),
        euid: 0,
        ancestors_floor: PathBuf::from("/"),
        secret_owner: 0,
        applications: PathBuf::from(js_agent::xcode::APPLICATIONS),
        xcode_owner: 0,
    }
}

/// An Apple silicon Mac with 10 CPUs, 16 GiB and one Apple GPU.
pub fn mac_host() -> Host {
    Host {
        platform: platform("macos", "aarch64"),
        commands: FakeCommands::default()
            .with(CPU_CMD, Ok("10\n"))
            .with(MEMSIZE_CMD, Ok("17179869184\n"))
            .with(OS_VERSION_CMD, Ok("26.1\n"))
            .with(PROFILER_CMD, Ok(APPLE_M2))
            .with(IOREG_CMD, Ok(&ioreg())),
        files: FakeFiles::default(),
        euid: 0,
        ancestors_floor: PathBuf::from("/"),
        secret_owner: 0,
        applications: PathBuf::from(js_agent::xcode::APPLICATIONS),
        xcode_owner: 0,
    }
}

/// The answer a transport gives.
pub type Reply = Result<Answer, String>;

/// An answer with `status` and a JSON `body`.
pub fn reply(status: u16, body: Value) -> Reply {
    Ok(Answer {
        status,
        body,
        retry_after: None,
    })
}

/// An answer that asks for a wait.
pub fn limited(status: u16, seconds: u64) -> Reply {
    Ok(Answer {
        status,
        body: json!({ "error": "rate-limited" }),
        retry_after: Some(Duration::from_secs(seconds)),
    })
}

/// A refusal: `{"error": code}`.
pub fn refused(status: u16, code: &str) -> Reply {
    reply(status, json!({ "error": code }))
}

/// A welcome for `epoch` with the test secret.
pub fn welcome(epoch: u64) -> Reply {
    welcome_with(epoch, 5_000, 15_000)
}

pub fn welcome_with(epoch: u64, interval_ms: u64, grace_ms: u64) -> Reply {
    welcome_speaking(epoch, interval_ms, grace_ms, 1)
}

/// A welcome that names the protocol major `protocol`.
pub fn welcome_speaking(epoch: u64, interval_ms: u64, grace_ms: u64, protocol: u64) -> Reply {
    reply(
        200,
        json!({
            "protocol": protocol,
            "epoch": epoch,
            "heartbeat_interval_ms": interval_ms,
            "grace_ms": grace_ms,
            "pool": POOL,
            "session": SECRET,
        }),
    )
}

/// An accepted heartbeat with nothing to say.
pub fn beat_ok() -> Reply {
    reply(
        200,
        json!({ "commands": [], "result_acks": [], "taint_ack": false }),
    )
}

/// What a transport was sent: path and body, in order.
pub type Sent = Rc<RefCell<Vec<(String, Value)>>>;

/// A transport that answers from a list and records what it was sent. When the list is
/// used up every post fails as if the server were down. It panics when it is sent more than
/// [`SENT_LIMIT`] messages: a loop that does not end would otherwise record its heartbeats
/// until the machine is out of memory.
pub struct Script {
    replies: VecDeque<Reply>,
    sent: Sent,
    limit: usize,
}

impl Script {
    pub fn new(replies: Vec<Reply>) -> (Self, Sent) {
        Self::capped(replies, SENT_LIMIT)
    }

    /// A script that panics when it is sent more than `limit` messages.
    pub fn capped(replies: Vec<Reply>, limit: usize) -> (Self, Sent) {
        bounds::install();
        let sent = Sent::default();
        let script = Self {
            replies: replies.into(),
            sent: sent.clone(),
            limit,
        };
        (script, sent)
    }
}

impl Transport for Script {
    fn post(&mut self, path: &str, body: &Value) -> Result<Answer, String> {
        let mut sent = self.sent.borrow_mut();
        assert!(
            sent.len() < self.limit,
            "the transport was sent more than {} messages: the loop that sends them does not end",
            self.limit
        );
        sent.push((path.to_owned(), body.clone()));
        drop(sent);
        self.replies
            .pop_front()
            .unwrap_or_else(|| Err("the script is used up".to_owned()))
    }
}

/// Hands out one transport.
pub struct ScriptConnector(pub RefCell<Option<Script>>);

impl ScriptConnector {
    pub fn of(script: Script) -> Self {
        Self(RefCell::new(Some(script)))
    }
}

impl Connector for ScriptConnector {
    fn connect(
        &self,
        _server: &str,
        _login: &Login,
        _ca_cert: Option<&Path>,
    ) -> Result<Box<dyn Transport>, ClientError> {
        let script = self.0.borrow_mut().take().expect("connected once");
        Ok(Box::new(script))
    }
}

/// Counts the waits and stops the loop at the `stop_at`th (1 is the first).
pub struct CountingSleeper {
    pub waits: Rc<RefCell<Vec<Duration>>>,
    stop_at: usize,
    budget: WakeBudget,
}

impl CountingSleeper {
    pub fn stopping_at(stop_at: usize) -> Self {
        Self {
            waits: Rc::default(),
            stop_at,
            budget: WakeBudget::new(),
        }
    }
}

impl Sleeper for CountingSleeper {
    fn sleep(&mut self, duration: Duration) -> Wake {
        self.budget.spend();
        let mut waits = self.waits.borrow_mut();
        waits.push(duration);
        match waits.len() >= self.stop_at {
            true => Wake::Stop,
            false => Wake::Elapsed,
        }
    }
}

/// The longest jitter every time.
pub struct Highest;

impl Jitter for Highest {
    fn up_to(&mut self, max: u64) -> u64 {
        max
    }
}

/// No jitter.
pub struct Lowest;

impl Jitter for Lowest {
    fn up_to(&mut self, _max: u64) -> u64 {
        0
    }
}

/// A jitter that lives as long as the test needs it (it holds nothing, so leaking it
/// costs nothing).
pub fn lowest() -> &'static mut Lowest {
    Box::leak(Box::new(Lowest))
}

/// A valid hello for `host` in the test pool.
pub fn hello(host: &str) -> Hello {
    Hello {
        agent_process: None,
        protocol: ProtocolRange::THIS,
        host_id: host.to_owned(),
        pool: POOL.to_owned(),
        agent_version: "0.1.0".to_owned(),
        swap_bytes: None,
        agent_start_secs: None,
        instance: None,
        shape: WireShape {
            cpu_millis: 8000,
            memory_bytes: 1 << 34,
            gpus: 0,
            disk_bytes: 0,
            gpu_class: None,
            max_leases: None,
            accelerator: None,
        },
        capabilities: BTreeMap::new(),
        gpu_devices: Vec::new(),
        labels: BTreeMap::new(),
        phase: Phase::Serving,
        held: Vec::new(),
        identity: None,
    }
}

/// What a run of the program printed and how it ended.
pub struct Ran {
    pub status: ExitCode,
    pub out: String,
    pub err: String,
}

/// The `Debug` text of an exit status, which `ExitCode` offers as the only way to read it.
pub fn code(status: u8) -> String {
    format!("{:?}", ExitCode::from(status))
}

impl Ran {
    pub fn status(&self) -> String {
        format!("{:?}", self.status)
    }
}

/// Runs the program on `args` against `host`, with a machine whose runtime lives in memory.
pub fn run(
    args: &[&str],
    host: &Host,
    connector: &dyn Connector,
    sleeper: &mut dyn Sleeper,
    jitter: &mut dyn Jitter,
) -> Ran {
    let machine = Arc::new(FakeMachine::new());
    run_on(args, host, connector, sleeper, jitter, (machine, None))
}

/// The machine the jobs run on and the hook that is told of their worker.
pub type Jobs<'a> = (Arc<dyn Machine>, Option<&'a dyn Fn(Handle)>);

/// The bound of the rescue in the tests that run the whole agent: a regression that hangs
/// in the rescue ends the test in seconds, not at the bound of a host.
pub const RESCUE_TEST_BOUND: Duration = Duration::from_secs(30);

/// Runs the program on `args` against `host`, with the machine and the worker hook given.
pub fn run_on(
    args: &[&str],
    host: &Host,
    connector: &dyn Connector,
    sleeper: &mut dyn Sleeper,
    jitter: &mut dyn Jitter,
    jobs: Jobs<'_>,
) -> Ran {
    run_with_store(
        args,
        host,
        connector,
        sleeper,
        jitter,
        jobs,
        FakeHost::new(),
    )
}

/// `--no-jobs` for the arguments of an agent start that names no runtime of this build: no
/// `--no-jobs`, no `--allow-container-engine` or `--container-bin` (Linux), no `--native-*`
/// flag (macOS), and no removed `--runtime` (a verb, which comes first, gets nothing). A Linux
/// agent given none of them runs `crun`, its build's runtime, and a macOS one needs the native
/// socket; the tests written for the agent that runs no job name that agent with `--no-jobs`,
/// and the tests of the build's runtime go through `run_defaulted` (built on Linux only) or
/// [`run_on_defaulted`], which add nothing.
pub fn no_job_runtime(args: &[&str]) -> &'static [&'static str] {
    let start = args.first().is_some_and(|first| first.starts_with("--"));
    let names = args.iter().any(|arg| {
        [
            "--no-jobs",
            "--allow-container-engine",
            "--container-bin",
            "--native-",
            "--runtime",
        ]
        .iter()
        .any(|flag| arg.starts_with(flag))
    });
    if start && !names { &["--no-jobs"] } else { &[] }
}

/// [`run_on`] with the bundle store's host given.
pub fn run_with_store(
    args: &[&str],
    host: &Host,
    connector: &dyn Connector,
    sleeper: &mut dyn Sleeper,
    jitter: &mut dyn Jitter,
    jobs: Jobs<'_>,
    store: Arc<FakeHost>,
) -> Ran {
    let named: Vec<&str> = no_job_runtime(args).iter().chain(args).copied().collect();
    run_exactly(&named, host, connector, sleeper, jitter, jobs, store)
}

/// [`run_on`] with `args` exactly as given: a start with no `--runtime` is the default
/// runtime's (`crun` on Linux).
pub fn run_on_defaulted(
    args: &[&str],
    host: &Host,
    connector: &dyn Connector,
    sleeper: &mut dyn Sleeper,
    jitter: &mut dyn Jitter,
    jobs: Jobs<'_>,
) -> Ran {
    run_exactly(
        args,
        host,
        connector,
        sleeper,
        jitter,
        jobs,
        FakeHost::new(),
    )
}

/// [`run`] with `args` exactly as given, as [`run_on_defaulted`].
#[cfg(target_os = "linux")]
pub fn run_defaulted(
    args: &[&str],
    host: &Host,
    connector: &dyn Connector,
    sleeper: &mut dyn Sleeper,
    jitter: &mut dyn Jitter,
) -> Ran {
    let machine = Arc::new(FakeMachine::new());
    run_on_defaulted(args, host, connector, sleeper, jitter, (machine, None))
}

fn run_exactly(
    args: &[&str],
    host: &Host,
    connector: &dyn Connector,
    sleeper: &mut dyn Sleeper,
    jitter: &mut dyn Jitter,
    jobs: Jobs<'_>,
    store: Arc<FakeHost>,
) -> Ran {
    // These tests' servers never say `dispatch_poll`, so the poller never makes a transport.
    let dispatch = &Dialer;
    run_polling(
        args,
        host,
        (connector, dispatch),
        (sleeper, jitter),
        jobs,
        (store, &|_| {
            std::io::Error::other("these tests run nothing again")
        }),
    )
}

/// What runs the command line again in a test: it is given the arguments and returns the
/// error that says it did not.
pub type Again<'a> = &'a dyn Fn(&[std::ffi::OsString]) -> std::io::Error;

/// [`run_on`] with the program that runs the command line again after a handover in place
/// given, and the arguments exactly as given. Linux only, as its tests are (they run jobs).
#[cfg(target_os = "linux")]
pub fn run_in_place(
    args: &[&str],
    host: &Host,
    connector: &dyn Connector,
    sleeper: &mut dyn Sleeper,
    jobs: Jobs<'_>,
    again: Again<'_>,
) -> Ran {
    run_polling(
        args,
        host,
        (connector, &Dialer),
        (sleeper, &mut Lowest),
        jobs,
        (FakeHost::new(), again),
    )
}

/// [`run_on`] with the connector of the dispatch poll's transports given: the one the
/// heartbeat loop uses is `connector`, and the poller makes its own through `dispatch`.
pub fn run_on_polling(
    args: &[&str],
    host: &Host,
    connectors: (&dyn Connector, &(dyn Connector + Sync)),
    sleeper: &mut dyn Sleeper,
    jobs: Jobs<'_>,
) -> Ran {
    let named: Vec<&str> = no_job_runtime(args).iter().chain(args).copied().collect();
    run_polling(
        &named,
        host,
        connectors,
        (sleeper, &mut Lowest),
        jobs,
        (FakeHost::new(), &|_| {
            std::io::Error::other("these tests run nothing again")
        }),
    )
}

fn run_polling(
    args: &[&str],
    host: &Host,
    connectors: (&dyn Connector, &(dyn Connector + Sync)),
    waiting: (&mut dyn Sleeper, &mut dyn Jitter),
    jobs: Jobs<'_>,
    (store, again): (Arc<FakeHost>, Again<'_>),
) -> Ran {
    let ((connector, dispatch), (sleeper, jitter)) = (connectors, waiting);
    let (mut out, mut err) = (Capped::new(), Capped::new());
    let commands = Streaming(&host.commands);
    let mut services = Services {
        platform: host.platform.clone(),
        commands: &commands,
        files: &host.files,
        connector,
        dispatch,
        jitter,
        sleeper,
        machine: jobs.0,
        long_bundle_values: store.get(|s| s.long_values),
        bundle: store,
        worker_hook: jobs.1,
        rescue_bound: Some(RESCUE_TEST_BOUND),
        euid: host.euid,
        ancestors_floor: &host.ancestors_floor,
        secret_owner: host.secret_owner,
        xcode_site: host.site(),
    };
    let argv = std::iter::once("js-agent").chain(args.iter().copied());
    let argv = argv.map(Into::into).collect();
    let status = run_with_exec(argv, &mut out, &mut err, &mut services, again);
    Ran {
        status,
        out: out.text(),
        err: err.text(),
    }
}

/// The flags every run needs: a loopback server, a pool, and the host's certificate and key,
/// which are paths the scripted connector never reads.
pub fn flags<'a>(extra: &[&'a str]) -> Vec<&'a str> {
    let mut all = vec![
        "--server",
        "http://127.0.0.1:1",
        "--host-cert",
        "/nonexistent/host.crt",
        "--host-key",
        "/nonexistent/host.key",
        "--pool",
        POOL,
    ];
    all.extend_from_slice(extra);
    all
}

/// Runs the program with the scripted transport until its `stop_at`th wait; returns what
/// it printed and what the transport was sent.
pub fn run_scripted(
    extra: &[&str],
    host: &Host,
    replies: Vec<Reply>,
    stop_at: usize,
) -> (Ran, Sent, Vec<Duration>) {
    let (script, sent) = Script::new(replies);
    let mut sleeper = CountingSleeper::stopping_at(stop_at);
    let waits = sleeper.waits.clone();
    let ran = run(
        &flags(extra),
        host,
        &ScriptConnector::of(script),
        &mut sleeper,
        &mut Lowest,
    );
    let waited = waits.borrow().clone();
    (ran, sent, waited)
}
