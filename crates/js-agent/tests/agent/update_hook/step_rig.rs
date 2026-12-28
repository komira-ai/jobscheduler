//! What the tests of `prepare` and `cleanup` share: a directory tree with a state directory,
//! the staged and the previous release, the fakes' world, and a [`Spy`] that is every port at
//! once, keeps the call log and can fail a call or act at a pause.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeSet, VecDeque};
use std::fs;
use std::io;
use std::os::fd::BorrowedFd;
use std::os::unix::fs::MetadataExt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::Duration;

use js_agent::CommandRunner;
use js_agent::lifecycle::StateRoot;
use js_agent::update_hook::step::{self, Env, LookFn, PathFacts, TokenFacts, TokenFn};
use js_agent::update_hook::{
    Clock, Cordoned, DirStat, Done, HostReading, LAUNCHCTL, Lease, LeaseError, Link, Manager,
    Params, PortError, Ports, Record, SYSTEMCTL, StateView, Uncordoned, UnitState, Units,
    UpdateInfo, agent_in,
};
use js_agent_wire::Taint;
use js_client::HostIdentity;
use js_mac_provision::daemon::PF_ANCHOR_VERB;
use js_testkit::dir::TestDir;
use sha2::{Digest, Sha256};

use super::fake_mac::FakeMac;
use super::fakes::{START_MS, World};
pub use super::step_rig_state::{end_state, marks, pre_stop};

pub const UNIT: &str = "js-agent-crun.service";
/// The launchd label of the agent on a Mac: the service's name, as hostkeeper requires.
pub const MAC_UNIT: &str = "js-agent";
/// The launchd label of the root helper job that releases before the one-program agent carried.
pub const MAC_RETIRED: &str = "js-agent.session";
/// The launchd label of the job that keeps the pool's pf anchor loaded on a Mac.
pub const MAC_PF: &str = "js-agent.pf-pool";
pub const HOST: &str = "burst-1";
pub const LEASE_SECS: u64 = 300;
pub const MAX_SECS: u64 = 17_355;
/// The bound of the drain wait and the poll interval the steps use.
pub const DRAIN_WAIT_SECS: u64 = 3600;

/// What a prepare of a host whose previous agent lists no `handover` says of why it drains.
pub const DRAINS_NO_HANDOVER: &str = "the cutover drains the host first: the previous release's \
     agent does not hand its jobs over (no `handover` on its `stops:` line, or it could not be run)";
pub const POLL_SECS: u64 = 10;
/// The retry hint a deferred `prepare` gives.
pub const RETRY_AFTER_SECS: u64 = 300;
/// What the staged `bin/js-agent` file holds: the digest in the record is the hash of it.
pub const BINARY: &[u8] = b"not really an agent";
/// The unit file the staged and the previous release carry.
pub const UNIT_TEXT: &str =
    "[Unit]\nDescription=agent\n\n[Service]\nExecStart=/opt/agent --pool farm\nDelegate=yes\n";
/// A unit file with another `ExecStart` and a new `DelegateSubgroup`.
pub const NEW_UNIT_TEXT: &str = "[Unit]\nDescription=agent\n\n[Service]\nExecStart=/opt/agent --pool farm --new\nDelegate=yes\nDelegateSubgroup=supervisor\n";
/// The plist of the agent's job on a Mac, and a changed one.
pub const PLIST_TEXT: &str = "<plist><dict><key>Label</key><string>x</string></dict></plist>\n";
/// See [`PLIST_TEXT`].
pub const NEW_PLIST_TEXT: &str = "<plist><dict><key>Label</key><string>y</string></dict></plist>\n";

mod agent;
mod kill;
mod systemctl;
pub use agent::RigAgent;
use kill::Shared;
pub use kill::{Kill, as_root};
pub use systemctl::{OnSignal, SYSTEMD_255, SYSTEMD_257, SYSTEMD_258, UNIT_CGROUP};

/// What a Mac's release directories carry.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Tree {
    /// An archive release (`units/`, `bin/`): the layout of the Linux tests.
    Archive,
    /// A native package tree (`tree/`) with the agent's plist only.
    Agent,
    /// A native package tree with the agent's plist and the pf job's, which the params name.
    AgentAndPf,
    /// Native package trees; the previous release's carries the retired helper's plist besides
    /// the agent's, the staged release's does not.
    PreviousHasHelper,
    /// As `PreviousHasHelper`, and both releases carry the pf job's plist, which the params name.
    PreviousHasHelperAndPf,
}

/// The tree of one test.
pub struct Rig {
    pub tmp: TestDir,
    pub kill: Rc<Kill>,
    pub world: World,
    pub params: Params,
    /// The text `params` was read from, as the params file the updater writes.
    pub params_text: String,
    pub link: PathBuf,
    /// The unit the params name.
    pub unit: String,
    /// The unit manager the unit is under.
    pub manager: Manager,
}

impl Rig {
    /// An update from 1.3.0 to 1.4.0 on a host that holds no lease.
    pub fn new(name: &str) -> Rig {
        Rig::build(name, true, LEASE_SECS, MAX_SECS)
    }

    /// The first install: no previous release, no host the server knows.
    pub fn first_install(name: &str) -> Rig {
        Rig::build(name, false, LEASE_SECS, MAX_SECS)
    }

    /// An update with the cordon's lease and cap set.
    pub fn with_cordon(name: &str, lease_secs: u64, max_secs: u64) -> Rig {
        Rig::build(name, true, lease_secs, max_secs)
    }

    /// The same update on a Mac: the launchd label for the unit, the params naming the
    /// `native` runtime, and an agent whose hello says `sandbox-exec`.
    pub fn mac(name: &str) -> Rig {
        Rig::mac_tree(name, true, Tree::Archive)
    }

    /// The same update on a Mac whose package is a native tree (`tree/`) carrying the agent's
    /// plist only, as the one-program package does.
    pub fn mac_package(name: &str) -> Rig {
        Rig::mac_tree(name, true, Tree::Agent)
    }

    /// The same update on a Mac whose package carries the job that keeps the pool's pf anchor
    /// loaded beside the agent's, as the macOS package does: the params name it.
    pub fn mac_with_pf(name: &str) -> Rig {
        Rig::mac_tree(name, true, Tree::AgentAndPf)
    }

    /// The same update on a Mac whose running release is one from before the one-program agent:
    /// its tree carries the plist of the root helper job beside the agent's, and the staged
    /// release's tree does not.
    pub fn mac_from_two_daemon_release(name: &str) -> Rig {
        Rig::mac_tree(name, true, Tree::PreviousHasHelper)
    }

    /// The same update on a Mac whose running release carries the retired helper's plist, and
    /// whose releases both carry the pf job's.
    pub fn mac_from_two_daemon_release_with_pf(name: &str) -> Rig {
        Rig::mac_tree(name, true, Tree::PreviousHasHelperAndPf)
    }

    /// The first install on a Mac whose package is a native tree carrying the agent's plist only.
    pub fn mac_first_install_package(name: &str) -> Rig {
        Rig::mac_tree(name, false, Tree::Agent)
    }

    /// The first install on a Mac whose package carries the pf job too.
    pub fn mac_first_install_with_pf(name: &str) -> Rig {
        Rig::mac_tree(name, false, Tree::AgentAndPf)
    }

    /// The first install on a Mac.
    pub fn mac_first_install(name: &str) -> Rig {
        Rig::mac_tree(name, false, Tree::Archive)
    }

    /// An update on a Mac with the default cordon times, its releases laid out as `tree` says.
    fn mac_tree(name: &str, previous: bool, tree: Tree) -> Rig {
        Rig::build_for(name, previous, LEASE_SECS, MAX_SECS, Some(MAC_UNIT), tree)
    }

    fn build(name: &str, previous: bool, lease_secs: u64, max_secs: u64) -> Rig {
        Rig::build_for(name, previous, lease_secs, max_secs, None, Tree::Archive)
    }

    fn build_for(
        name: &str,
        previous: bool,
        lease_secs: u64,
        max_secs: u64,
        mac: Option<&str>,
        tree: Tree,
    ) -> Rig {
        let tmp = TestDir::under(env!("CARGO_TARGET_TMPDIR"), name);
        let root = tmp.path().to_owned();
        let (staged, old) = (root.join("releases/1.4.0"), root.join("releases/1.3.0"));
        let manager = if mac.is_some() {
            Manager::Launchd
        } else {
            Manager::Systemd
        };
        let unit = mac.unwrap_or(UNIT);
        let text = if mac.is_some() { PLIST_TEXT } else { UNIT_TEXT };
        for release in [&staged, &old] {
            if tree != Tree::Archive {
                let jobs = release.join("tree/Library/LaunchDaemons");
                fs::create_dir_all(&jobs).unwrap();
                fs::write(jobs.join(manager.file_name(unit)), text).unwrap();
                if matches!(tree, Tree::PreviousHasHelper | Tree::PreviousHasHelperAndPf)
                    && release == &old
                {
                    fs::write(jobs.join(manager.file_name(MAC_RETIRED)), text).unwrap();
                }
                if matches!(tree, Tree::AgentAndPf | Tree::PreviousHasHelperAndPf) {
                    fs::write(jobs.join(manager.file_name(MAC_PF)), text).unwrap();
                }
            } else {
                fs::create_dir_all(release.join("bin")).unwrap();
                fs::create_dir_all(release.join("units")).unwrap();
                fs::write(release.join("units").join(manager.file_name(unit)), text).unwrap();
            }
        }
        let binary = agent_in(manager, &staged);
        fs::create_dir_all(binary.parent().unwrap()).unwrap();
        fs::write(binary, BINARY).unwrap();
        fs::create_dir_all(root.join("state")).unwrap();
        let runtime = if mac.is_some() { "native" } else { "crun" };
        let mut jobs_line = String::new();
        if matches!(tree, Tree::AgentAndPf | Tree::PreviousHasHelperAndPf) {
            jobs_line.push_str(&format!("pf_unit = \"{MAC_PF}\"\n"));
        }
        let previous = if previous {
            format!(
                "\"updater.previous_release\" = \"{}\"\n\"updater.previous_version\" = \"1.3.0\"\n",
                old.display()
            )
        } else {
            String::new()
        };
        let link = root.join("control/link/current");
        let release_link = format!("\"release_link\" = \"{}\"\n", link.display());
        let params_text = format!(
            concat!(
                "cordon_lease_secs = {lease}\ncordon_max_secs = {max}\n{release_link}",
                "drain_wait_secs = {wait}\ndefer_retry_secs = {retry}\n",
                "unit = \"{unit}\"\n{jobs_line}state_dir = \"{root}/state\"\nruntime = \"{runtime}\"\n",
                "flags_file = \"{root}/flags\"\n",
                "state_root = \"{root}/world/state\"\n",
                "prepare_timeout_secs = 3900\ncutover_timeout_secs = 4320\n",
                "verify_timeout_secs = 615\nrollback_timeout_secs = 8220\n",
                "cleanup_timeout_secs = 120\nverify_deadline_secs = 9000\n",
                "\"updater.artifact_digest\" = \"{digest}\"\n",
                "\"updater.staged_release\" = \"{staged}\"\n",
                "\"updater.target_version\" = \"1.4.0\"\n{previous}"
            ),
            lease = lease_secs,
            max = max_secs,
            wait = DRAIN_WAIT_SECS.min(max_secs),
            retry = RETRY_AFTER_SECS,
            digest = digest(),
            staged = staged.display(),
            previous = previous,
            release_link = release_link,
            unit = unit,
            jobs_line = jobs_line,
            root = root.display(),
            runtime = runtime,
        );
        let params = Params::parse(&params_text).unwrap();
        let kill = Rc::new(Kill::default());
        let world = World::new(
            &root.join("world"),
            &root.join("control"),
            Box::new(Shared(Rc::clone(&kill))),
        );
        if mac.is_some() {
            world.set_exec_mode("sandbox-exec");
        }
        world.seed_update(&link, HOST, &params);
        Rig {
            tmp,
            kill,
            world,
            params,
            params_text,
            link,
            unit: unit.to_owned(),
            manager,
        }
    }

    /// Where the retired helper job's plist lies in the system's launch daemons directory, in the
    /// rig's tree (nothing is made there until [`Rig::leave_retired_plist`]).
    pub fn retired_plist(&self) -> PathBuf {
        self.tmp
            .path()
            .join("Library/LaunchDaemons/js-agent.session.plist")
    }

    /// The host has the retired helper job's plist in its launch daemons directory, as a host
    /// that ran a release with the helper does.
    pub fn leave_retired_plist(&self) {
        let plist = self.retired_plist();
        fs::create_dir_all(plist.parent().unwrap()).unwrap();
        fs::write(plist, PLIST_TEXT).unwrap();
    }

    pub fn state_dir(&self) -> PathBuf {
        self.tmp.path().join("state")
    }

    /// The updater's act before `cutover`: the release link is moved to the staged release.
    pub fn updater_links_staged(&self) {
        self.world.set_link(&self.link, &self.params.staged_release);
    }

    /// The updater's act before `rollback`: the release link is moved back to the previous
    /// release (an update only; a first install has none).
    pub fn updater_links_previous(&self) {
        if let Some(previous) = &self.params.previous_release {
            self.world.set_link(&self.link, previous);
        }
    }

    /// The unit file `release` carries.
    pub fn unit_file(&self, release: &Path) -> PathBuf {
        self.manager.path_in(release, &self.unit)
    }

    /// The staged release carries another unit.
    pub fn stage_changed_unit(&self) {
        let text = match self.manager {
            Manager::Systemd => NEW_UNIT_TEXT,
            Manager::Launchd => NEW_PLIST_TEXT,
        };
        fs::write(self.unit_file(&self.params.staged_release), text).unwrap();
    }

    pub fn record_path(&self) -> PathBuf {
        self.state_dir().join("record.json")
    }

    /// The record on disk, `None` if there is none.
    pub fn record(&self) -> Option<Record> {
        self.record_bytes()
            .map(|bytes| serde_json::from_slice(&bytes).unwrap())
    }

    pub fn record_bytes(&self) -> Option<Vec<u8>> {
        fs::read(self.record_path()).ok()
    }

    /// Puts a record in place, as an earlier step would have left it.
    pub fn put_record(&self, record: &Record) {
        fs::write(
            self.record_path(),
            serde_json::to_vec_pretty(record).unwrap(),
        )
        .unwrap();
    }

    /// The record a `prepare` of this update starts from.
    pub fn fresh_record(&self) -> Record {
        Record::new(UpdateInfo {
            target: self.params.target_version.clone(),
            previous: self.params.previous_version.clone(),
            staged: self.params.staged_release.clone(),
            previous_target: self.params.previous_release.clone(),
            unit: self.unit.clone(),
            artifact_digest: self.params.artifact_digest.clone(),
        })
    }

    /// The host as the server has it now.
    pub fn host(&self) -> HostReading {
        self.world.host().unwrap()
    }

    pub fn cordon_expiry(&self) -> Option<u64> {
        self.world.host().ok()?.cordon.map(|c| c.expires_at_ms)
    }

    /// Runs (or stops) the leases of the host.
    pub fn set_leases(&self, leases: u64) {
        self.world.alter_host(|host| {
            host.leases = leases;
            host.lease = (leases > 0).then(|| "lease-1".to_owned());
        });
    }

    /// The agent's state root.
    pub fn state_root(&self) -> StateRoot {
        self.world.state_root()
    }

    pub fn taint(&self) {
        self.taint_with("residue", None);
    }

    /// The marker holds a taint of `reason`, found by the check `check` (none for a taint no
    /// check found).
    pub fn taint_with(&self, reason: &str, check: Option<&str>) {
        self.state_root()
            .write(&Taint {
                reason: reason.to_owned(),
                run_id: None,
                check: check.map(str::to_owned),
            })
            .unwrap();
    }

    /// The server sees the operator's cordon, for 900 s.
    pub fn operator_cordons(&self) -> u64 {
        self.world
            .cordon(900)
            .unwrap()
            .host
            .cordon
            .unwrap()
            .expires_at_ms
    }
}

/// The digest the record holds for the staged release these tests make.
pub fn digest() -> String {
    format!("sha256:{}", hex::encode(Sha256::digest(BINARY)))
}

/// The last line of a step, parsed.
pub fn line(done: &Done) -> serde_json::Value {
    serde_json::from_str(&done.report.to_line()).unwrap()
}

type PauseHook<'a> = Box<dyn FnMut(&Spy<'a>, usize) + 'a>;

/// A change to the unit or the link, with the record's marks (`stop_begun`, `link_moved`,
/// `start_issued`) as they were on disk when the step reached it and the kill points it had
/// passed: killing at `points` ends the step just before the act.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Act {
    pub call: String,
    pub marks: [bool; 3],
    /// `rb.drained`, `rb.stop_begun`, `rb.link_restored`, `rb.start_issued`, `rb.hello_ok`.
    pub rb: [bool; 5],
    pub points: u32,
}

/// Every port at once, over the fakes, with the log of what was done.
pub struct Spy<'a> {
    pub world: &'a World,
    pub kill: &'a Kill,
    state: StateRoot,
    pub log: RefCell<Vec<String>>,
    on_pause: RefCell<Option<PauseHook<'a>>>,
    /// The calls that fail, by name: `host`, `cordon`, `uncordon`, `owed`.
    pub fail: RefCell<BTreeSet<&'static str>>,
    /// The checks of this run fail just before the next listing of the owed records: the agent
    /// writes a taint a restart does not re-check (`unchecked`, `processes-unreadable`) and then
    /// removes the run's record, so the listing no longer shows it.
    pub check_fails_at_list: Cell<Option<&'static str>>,
    /// The operator cordons just before the next cordon call reaches the server.
    pub operator_races: Cell<bool>,
    /// The code the server refuses a reading of the host with (`LeaseError::Refused`), while set.
    pub host_refuses: Cell<Option<&'static str>>,
    /// What the staged agent prints to `--version`; the previous release's agent too, unless
    /// `previous_version` is set.
    pub version: RefCell<Result<String, String>>,
    /// What the previous release's agent prints to `--version` instead of `version`, while set.
    pub previous_version: RefCell<Option<Result<String, String>>>,
    /// The previous release's agent binary, as the hook runs it; none for a first install.
    previous_agent: Option<String>,
    /// The changes made to the unit and the link, in order.
    pub acts: RefCell<Vec<Act>>,
    /// The unit state a stop leaves behind instead of `inactive`, `(ActiveState, SubState)`.
    pub stop_leaves: RefCell<Option<(&'static str, &'static str)>>,
    /// The unit state a start leaves behind instead of `active`.
    pub start_leaves: RefCell<Option<(&'static str, &'static str)>>,
    /// The host certificate and key the flags file names ([`HOST_CERT_PATH`] and
    /// [`HOST_KEY_PATH`]), as the hook reads them; a test whose flags file names neither sets
    /// none.
    pub host_identity: Option<HostIdentity>,
    /// Whether the host's flags set an egress ceiling, as the hook reads them (`Env::egress`).
    pub egress: Cell<bool>,
    /// Whether the host's flags turn the VM backend on, as the hook reads them (`Env::vms`).
    pub vms: Cell<bool>,
    /// What the host certificate file shows. A good one by default.
    pub identity_cert: Rc<Cell<TokenFile>>,
    /// What the host key file shows. A good one by default.
    pub identity_key: Rc<Cell<TokenFile>>,
    token_fn: Box<TokenFn>,
    /// What `systemctl show --property=TasksCurrent` prints for the next calls, in order; once
    /// they are used up it prints `0`.
    pub tasks: RefCell<VecDeque<Result<String, String>>>,
    /// What `systemctl show --property=ControlGroup` prints; [`UNIT_CGROUP`] by default.
    pub control_group: RefCell<Result<String, String>>,
    /// What `systemctl --version` prints; [`SYSTEMD_257`] by default.
    pub systemd: RefCell<Result<String, String>>,
    /// What the agent does when the signal of the in-place request reaches it.
    pub on_signal: Cell<OnSignal>,
    /// The agent a stop of its unit reaches, when a test gives the rig one.
    pub agent: RefCell<Option<RigAgent>>,
    /// The state (`ActiveState`, `SubState`) a signal the unit manager refuses leaves the unit
    /// in, as a unit whose agent had ended before the signal reads after it; `None` leaves it.
    pub kill_refused_leaves: RefCell<Option<(&'static str, &'static str)>>,
    record_path: PathBuf,
    /// The Mac the host setup's commands and looks go to, once [`Spy::on_mac`] names one; until
    /// then a look is at the file system as it is.
    mac: Rc<RefCell<Option<Rc<FakeMac>>>>,
    look_fn: Box<LookFn>,
    /// The copy of the file system table an earlier release's host setup left, which the host
    /// setup removes: `etc/fstab.js-agent` in the rig's tree (no `etc` is made).
    pub fstab_leftover: PathBuf,
    /// The retired helper job's plist in the launch daemons directory, which a Mac's cutover
    /// removes: [`Rig::retired_plist`].
    pub retired_plist: PathBuf,
}

/// The certificate file a flags file names in the tests that give the host an identity.
pub const HOST_CERT_PATH: &str = "/run/hostkeeper/host.pem";

/// The key file a flags file names in the tests that give the host an identity.
pub const HOST_KEY_PATH: &str = "/run/hostkeeper/host.key";

/// What looking at a file of the host identity, the certificate or the key, shows.
#[derive(Clone, Copy, Debug)]
pub enum TokenFile {
    /// Nothing is there.
    Missing,
    /// The file cannot be looked at (permission denied).
    Unreadable,
    /// The file is there, as `TokenFacts` say.
    Facts(TokenFacts),
}

/// The user the tests run as: who owns the host key the hook accepts.
pub fn euid() -> u32 {
    rustix::process::geteuid().as_raw()
}

/// A file of the host identity as hostkeeper places it: regular, mode 0600, the hook's user's.
pub fn good_file() -> TokenFacts {
    TokenFacts {
        regular: true,
        mode: 0o600,
        uid: euid(),
    }
}

impl<'a> Spy<'a> {
    pub fn new(rig: &'a Rig) -> Spy<'a> {
        let identity_cert = Rc::new(Cell::new(TokenFile::Facts(good_file())));
        let identity_key = Rc::new(Cell::new(TokenFile::Facts(good_file())));
        let (seen_cert, seen_key) = (Rc::clone(&identity_cert), Rc::clone(&identity_key));
        let mac: Rc<RefCell<Option<Rc<FakeMac>>>> = Rc::new(RefCell::new(None));
        let seen_mac = Rc::clone(&mac);
        Spy {
            mac,
            look_fn: Box::new(move |path| match &*seen_mac.borrow() {
                Some(mac) => mac.look(path),
                None => {
                    let meta = fs::metadata(path)?;
                    Ok(PathFacts {
                        device: meta.dev(),
                        uid: meta.uid(),
                    })
                }
            }),
            fstab_leftover: rig.tmp.path().join("etc/fstab.js-agent"),
            retired_plist: rig.retired_plist(),
            host_identity: Some(HostIdentity::new(HOST_CERT_PATH, HOST_KEY_PATH)),
            egress: Cell::new(false),
            vms: Cell::new(false),
            identity_cert,
            identity_key,
            token_fn: Box::new(move |path| {
                let shown = if path == Path::new(HOST_CERT_PATH) {
                    seen_cert.get()
                } else if path == Path::new(HOST_KEY_PATH) {
                    seen_key.get()
                } else {
                    TokenFile::Missing
                };
                match shown {
                    TokenFile::Missing => Err(io::Error::from(io::ErrorKind::NotFound)),
                    TokenFile::Unreadable => Err(io::Error::from(io::ErrorKind::PermissionDenied)),
                    TokenFile::Facts(facts) => Ok(facts),
                }
            }),
            tasks: RefCell::new(VecDeque::new()),
            control_group: RefCell::new(Ok(format!("{UNIT_CGROUP}\n"))),
            systemd: RefCell::new(Ok(SYSTEMD_257.to_owned())),
            on_signal: Cell::new(OnSignal::Takes),
            agent: RefCell::new(None),
            kill_refused_leaves: RefCell::new(None),
            world: &rig.world,
            kill: &rig.kill,
            state: rig.world.state_root(),
            log: RefCell::new(Vec::new()),
            on_pause: RefCell::new(None),
            fail: RefCell::new(BTreeSet::new()),
            check_fails_at_list: Cell::new(None),
            operator_races: Cell::new(false),
            host_refuses: Cell::new(None),
            version: RefCell::new(Ok(format!("js-agent {}\n", rig.params.target_version))),
            previous_version: RefCell::new(None),
            previous_agent: rig.params.previous_release.as_deref().map(|release| {
                agent_in(rig.manager, release)
                    .to_string_lossy()
                    .into_owned()
            }),
            acts: RefCell::new(Vec::new()),
            stop_leaves: RefCell::new(None),
            start_leaves: RefCell::new(None),
            record_path: rig.record_path(),
        }
    }

    /// The host setup's commands and looks go to `mac` from now on.
    pub fn on_mac(&self, mac: &Rc<FakeMac>) {
        *self.mac.borrow_mut() = Some(Rc::clone(mac));
    }

    /// Calls `hook(spy, ticks)` after each pause, `ticks` being the pauses so far.
    pub fn on_pause(&self, hook: impl FnMut(&Spy<'a>, usize) + 'a) {
        *self.on_pause.borrow_mut() = Some(Box::new(hook));
    }

    pub fn fail(&self, call: &'static str) {
        self.fail.borrow_mut().insert(call);
    }

    pub fn heal(&self, call: &'static str) {
        self.fail.borrow_mut().remove(call);
    }

    pub fn log(&self) -> Vec<String> {
        self.log.borrow().clone()
    }

    fn push(&self, entry: impl Into<String>) {
        self.log.borrow_mut().push(entry.into());
    }

    /// Logs a change to the unit or the link, with the marks on disk at this moment.
    fn act(&self, call: String) {
        let record = fs::read(&self.record_path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Record>(&bytes).ok());
        let marks = record
            .as_ref()
            .map_or([false; 3], |r| [r.stop_begun, r.link_moved, r.start_issued]);
        let rb = record.as_ref().map_or([false; 5], |r| {
            let rb = r.rb;
            [
                rb.drained,
                rb.stop_begun,
                rb.link_restored,
                rb.start_issued,
                rb.hello_ok,
            ]
        });
        self.acts.borrow_mut().push(Act {
            call: call.clone(),
            marks,
            rb,
            points: self.kill.points(),
        });
        self.push(call);
    }

    /// The acts made so far, by name.
    pub fn act_names(&self) -> Vec<String> {
        self.acts.borrow().iter().map(|a| a.call.clone()).collect()
    }

    /// Fails a call of the unit manager or the link that is set to fail.
    fn port_check(&self, call: &'static str) -> Result<(), PortError> {
        if self.fail.borrow().contains(call) {
            Err(PortError::Command(format!("{call} is down")))
        } else {
            Ok(())
        }
    }

    fn check(&self, call: &'static str) -> Result<(), LeaseError> {
        if self.fail.borrow().contains(call) {
            Err(LeaseError::Unreachable(format!("{call} is down")))
        } else {
            Ok(())
        }
    }

    pub fn env<'b>(
        &'b self,
        rig: &'b Rig,
        stat: &'b dyn Fn(&Path, BorrowedFd<'_>) -> io::Result<DirStat>,
    ) -> Env<'b> {
        Env {
            ports: Ports {
                units: self,
                link: self,
                lease: self,
                state: self,
                clock: self,
                gate: self.kill,
            },
            runner: self,
            manager: rig.manager,
            euid: euid(),
            token: &*self.token_fn,
            host_identity: self.host_identity.as_ref(),
            egress: self.egress.get(),
            vms: self.vms.get(),
            stat,
            look: &*self.look_fn,
            fstab_leftover: &self.fstab_leftover,
            retired_helper_plist: &self.retired_plist,
            neighbours: None,
            host_root: rig.tmp.path(),
        }
    }

    pub fn prepare(&self, rig: &Rig) -> Done {
        step::prepare(&self.env(rig, &as_root), &rig.params)
    }

    pub fn cleanup(&self, rig: &Rig) -> Done {
        step::cleanup(&self.env(rig, &as_root), &rig.params)
    }

    /// `cutover`, run as hostkeeper runs it: the release link is on the staged release.
    pub fn cutover(&self, rig: &Rig) -> Done {
        rig.updater_links_staged();
        self.cutover_as_is(rig)
    }

    /// `cutover` with the release link wherever it is.
    pub fn cutover_as_is(&self, rig: &Rig) -> Done {
        step::cutover(&self.env(rig, &as_root), &rig.params)
    }

    pub fn verify(&self, rig: &Rig) -> Done {
        step::verify(&self.env(rig, &as_root), &rig.params)
    }

    /// `rollback`, run as hostkeeper runs it: the release link is back on the previous
    /// release.
    pub fn rollback(&self, rig: &Rig) -> Done {
        rig.updater_links_previous();
        self.rollback_as_is(rig)
    }

    /// `rollback` with the release link wherever it is.
    pub fn rollback_as_is(&self, rig: &Rig) -> Done {
        step::rollback(&self.env(rig, &as_root), &rig.params)
    }
}

impl Units for Spy<'_> {
    fn show(&self, unit: &str) -> Result<UnitState, PortError> {
        self.push(format!("units.show({unit})"));
        self.port_check("show")?;
        self.world.show(unit)
    }

    fn stop_no_block(&self, unit: &str) -> Result<(), PortError> {
        self.act(format!("units.stop({unit})"));
        self.port_check(match unit {
            MAC_RETIRED => "stop-retired",
            MAC_PF => "stop-pf",
            _ => "stop",
        })?;
        if self.agent_stops(unit) {
            return Ok(());
        }
        match *self.stop_leaves.borrow() {
            Some((active, sub)) => {
                self.world.seed_unit(unit, active, sub);
                Ok(())
            }
            None => self.world.stop_no_block(unit),
        }
    }

    fn start(&self, unit: &str) -> Result<(), PortError> {
        self.act(format!("units.start({unit})"));
        if unit == MAC_RETIRED {
            // The helper of a release that had one says no hello: it only runs (or does not,
            // when the test says so).
            self.port_check("start")?;
            self.world.seed_unit(unit, "active", "running");
            return Ok(());
        }
        let leaves = *self.start_leaves.borrow();
        if let Some((active, sub)) = leaves {
            self.world.seed_unit(unit, active, sub);
        }
        self.port_check("start")?;
        match leaves {
            Some(_) => Ok(()),
            None => self.world.start(unit),
        }
    }

    fn is_active(&self, unit: &str) -> Result<bool, PortError> {
        self.push(format!("units.is_active({unit})"));
        self.world.is_active(unit)
    }
}

impl Link for Spy<'_> {
    fn target(&self, link: &Path) -> Result<Option<PathBuf>, PortError> {
        self.world.target(link)
    }

    /// The updater moves the release link; the hook never does.
    fn relink(&self, link: &Path, target: &Path) -> Result<(), PortError> {
        panic!(
            "the hook moved the release link {} to {}",
            link.display(),
            target.display()
        );
    }

    fn real(&self, path: &Path) -> Result<Option<PathBuf>, PortError> {
        self.world.real(path)
    }
}

impl Lease for Spy<'_> {
    fn cordon(&self, lease_secs: u64) -> Result<Cordoned, LeaseError> {
        self.check("cordon")?;
        if self.operator_races.replace(false) {
            self.world.cordon(900)?;
        }
        self.push(format!("cordon({lease_secs})"));
        self.world.cordon(lease_secs)
    }

    fn uncordon(&self) -> Result<Uncordoned, LeaseError> {
        self.check("uncordon")?;
        self.push("uncordon");
        self.world.uncordon()
    }

    fn host(&self) -> Result<HostReading, LeaseError> {
        self.check("host")?;
        if let Some(code) = self.host_refuses.get() {
            return Err(LeaseError::Refused(code.to_owned()));
        }
        self.world.host()
    }
}

impl StateView for Spy<'_> {
    fn taint(&self) -> Option<Taint> {
        StateView::taint(&self.state)
    }

    fn restored_rechecks(&self, taint: &Taint) -> bool {
        StateView::restored_rechecks(&self.state, taint)
    }

    fn owed(&self) -> Result<Vec<String>, PortError> {
        if self.fail.borrow().contains("owed") {
            return Err(PortError::Io("the state root cannot be listed".to_owned()));
        }
        if let Some(run) = self.check_fails_at_list.take() {
            self.state
                .write(&Taint {
                    reason: "unchecked".to_owned(),
                    run_id: Some(run.to_owned()),
                    check: Some("processes-unreadable".to_owned()),
                })
                .unwrap();
            self.state.settle(run).unwrap();
        }
        StateView::owed(&self.state)
    }

    fn request_handover(&self) -> Result<(), PortError> {
        self.act("handover.request".to_owned());
        self.port_check("handover")?;
        StateView::request_handover(&self.state)
    }

    fn request_handover_stopping_vms(&self) -> Result<(), PortError> {
        self.act("handover.request".to_owned());
        self.port_check("handover")?;
        StateView::request_handover_stopping_vms(&self.state)
    }

    fn withdraw_handover(&self) -> Result<(), PortError> {
        self.act("handover.withdraw".to_owned());
        self.port_check("withdraw")?;
        StateView::withdraw_handover(&self.state)
    }

    fn handover_pending(&self) -> Result<bool, PortError> {
        self.port_check("pending")?;
        StateView::handover_pending(&self.state)
    }

    fn request_drain_bound(&self, secs: u64) -> Result<(), PortError> {
        self.act(format!("drain_bound.request({secs})"));
        self.port_check("drain-bound")?;
        StateView::request_drain_bound(&self.state, secs)
    }

    fn withdraw_drain_bound(&self) -> Result<(), PortError> {
        self.act("drain_bound.withdraw".to_owned());
        StateView::withdraw_drain_bound(&self.state)
    }
}

impl Clock for Spy<'_> {
    fn now_ms(&self) -> u64 {
        self.world.now_ms()
    }

    fn pause(&self, span: Duration) {
        self.world.pause(span);
        self.agent_steps();
        let ticks = self.world.ticks();
        // Taken out while it runs, so that it may change the spy.
        let hook = self.on_pause.borrow_mut().take();
        if let Some(mut hook) = hook {
            hook(self, ticks);
            *self.on_pause.borrow_mut() = Some(hook);
        }
    }
}

impl CommandRunner for Spy<'_> {
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        self.push(format!("run({program} {})", args.join(" ")));
        let mac = self.mac.borrow().clone();
        if let Some(answer) = mac.and_then(|mac| mac.run(program, args)) {
            return answer;
        }
        if program == LAUNCHCTL {
            // Only the bootstraps of the pf job and of a previous release's helper are run
            // through the runner: the plist is the file the release carries, and the job is
            // loaded (not yet running) when it is bootstrapped.
            let plist = args.last().copied().unwrap_or("");
            self.act(format!("launchctl.bootstrap({plist})"));
            let call = if plist.ends_with(&format!("/{MAC_PF}.plist")) {
                "bootstrap-pf"
            } else {
                "bootstrap"
            };
            if self.fail.borrow().contains(call) {
                return Err(format!("{call} is down"));
            }
            return Ok(String::new());
        }
        if args.first() == Some(&PF_ANCHOR_VERB) {
            // The staged release's agent run with the pf verb, which loads the pool's pf anchor.
            self.act(format!("pf.{} {}", args.join(" "), program));
            if self.fail.borrow().contains("pf-install") {
                return Err("pf-install is down".to_owned());
            }
            return Ok("installed com.apple/com.komira.js.pool for uids 600-699\n".to_owned());
        }
        if program == SYSTEMCTL {
            return self.systemctl(args);
        }
        let previous = self.previous_version.borrow();
        if let (Some(answer), true) = (
            previous.as_ref(),
            self.previous_agent.as_deref() == Some(program),
        ) {
            return answer.clone();
        }
        self.version.borrow().clone()
    }

    fn run_in(&self, program: &str, _: &[&str], _: &[(&str, &str)]) -> Result<String, String> {
        Err(format!("{program}: run_in is not used by the hook"))
    }
}

/// Runs `work`, which may be killed at a kill point: `None` when it was.
pub fn killable<T>(work: impl FnOnce() -> T) -> Option<T> {
    catch_unwind(AssertUnwindSafe(work)).ok()
}

/// The time the fakes' world starts at.
pub const START: u64 = START_MS;

/// The host as `prepare` leaves it for `cutover`: the agent running on the previous release,
/// the cordon ours and the record written.
pub fn running(rig: Rig) -> Rig {
    rig.world.seed_unit(&rig.unit, "active", "running");
    let done = Spy::new(&rig).prepare(&rig);
    assert!(
        done.report.reason.is_none(),
        "prepare of the setup: {done:?}"
    );
    // The setup passed kill points; the count is of the step's.
    rig.kill.disarm();
    rig
}
