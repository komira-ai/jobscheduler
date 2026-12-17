//! A jobs-mode host made of the guest, with every program the agent talks to stood in for in the
//! driver's process: the harness a jobs-mode suite drives (tests/bin/agent_jobs_mode.rs), kept apart
//! from its cases so another suite in a VM can build on it. It decides nothing of a case: it
//! makes the host, places, lets go and stops jobs, scripts and restarts the provider, and reports
//! what the stand-ins heard.
//!
//! - The package installed (guest/system.rs), and its scratch root an XFS file system with
//!   project quota, as a farm host's scratch disk (a crun agent starts no job without one): a
//!   disk image on a tmpfs of its own, so the guest's root keeps its space.
//! - The provider's roots: `/trees`, a FUSE file system in tierstore's place (guest/fuse_root.rs),
//!   whose root refuses to be listed as tierstore's does, and `/put`, a tmpfs a job's put
//!   directories are made in, each on a file system of its own.
//! - The stand-in mount provider on the agent's socket, `FakeProvider`, which a case scripts and
//!   which can be stopped (its socket gone) and started again with nothing prepared.
//! - A registry on the loopback serving the jobs' image (guest/image.rs: the driver's program,
//!   whose `job` mode is guest/job.rs).
//! - The stand-in in the job service's place (guest/standin.rs), and the package's unit started
//!   against it with the flags of the provider's roots and socket.
//!
//! Each job has a tree in the FUSE root at the path the provider answers for its first source
//! (`<agent>/js.<job>/0`), holding [`TREE_FILE`] with its line, and a put directory
//! `/put/<job>` with the FIFO `go` its program waits on: both owned by the job's one id, the
//! subordinate id the container's uid 1000 maps to, and mode 0700, as tierstore presents them.

use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use js_blackbox::Seen;
use js_blackbox::fuse::{Health, Owner};
use js_blackbox::jobs_mode::{
    PROVIDER, PROVIDER_WAIT_SECS, PUT_TARGET, TREE_FILE, TREE_TARGET, job_start, tree_line,
    unstarted,
};
use js_testkit::mount_provider::{FakeProvider, Kind, Seen as Call};
use js_testkit::oci_registry::{Artifact, Fixture};
use nix::mount::{MsFlags, mount};
use serde_json::{Value, json};
use tokio::runtime::Runtime;

use crate::agent::{self, HOST_ID};
use crate::fuse_root::Root;
use crate::standin::Standin;
use crate::{image, job, system};

/// The FUSE root's mount point: the agent's `--mount-root-ro=trees=`.
const TREES: &str = "/trees";

/// The put directories' root: the agent's `--mount-root=put=`.
const PUTS: &str = "/put";

/// The directory of the provider's socket (root's, 0755, as the agent requires).
const PROVIDER_DIR: &str = "/run/js-blackbox-provider";

/// Where a provider that comes back is started before its socket is moved into place.
const PROVIDER_NEXT: &str = "/run/js-blackbox-provider-next";

/// The socket's name in its directory (js-testkit's `FakeProvider` binds `mp.sock`).
const SOCKET: &str = "mp.sock";

/// The tmpfs that holds the scratch disk's image.
const DISK_DIR: &str = "/run/js-blackbox-disk";

/// The scratch disk's image, sparse.
const DISK: &str = "/run/js-blackbox-disk/scratch.xfs";

/// The scratch disk's size.
const DISK_BYTES: u64 = 1 << 30;

/// The package's scratch mount point (`ConditionPathIsMountPoint=` of its unit).
const SCRATCH: &str = "/var/lib/js-agent/scratch";

/// The package's job user, whose first subordinate range the agent maps a job's ids into.
const JOB_USER: &str = "jsjob";

/// The id a job runs as in its container.
const CONTAINER_ID: u32 = 1000;

/// The repository the jobs' image is served under.
const REPOSITORY: &str = "blackbox/jobs";

/// How long a job placed has to start (its image pulled the first time) and write `started`.
pub const START_WITHIN: Duration = Duration::from_secs(300);

/// How long a job let go, or a start refused at once, has to be listed ended.
pub const END_WITHIN: Duration = Duration::from_secs(180);

/// How long a start the provider never serves has to end: the agent's wait, and room.
pub const WAITED_WITHIN: Duration = Duration::from_secs(PROVIDER_WAIT_SECS as u64 + 180);

/// The guest made a jobs-mode host: the stand-ins and the agent.
pub struct JobsHost {
    /// The stand-in in the job service's place.
    pub standin: Standin,
    /// The FUSE root at [`TREES`].
    pub root: Root,
    /// The provider, `None` while it is stopped.
    provider: Mutex<Option<FakeProvider>>,
    /// The ids a job runs as on the host (the container's uid 1000 mapped), the owner of its
    /// tree and put directory.
    job_ids: (u32, u32),
    /// The image every job names.
    image: String,
    /// The FIFO `go` of each job not let go yet, held open to write.
    gates: Mutex<BTreeMap<String, File>>,
    /// Every job placed, with its attempt, since the host was last settled.
    placed: Mutex<Vec<(String, u32)>>,
    // Dropped before its runtime.
    _registry: Fixture,
    _runtime: Runtime,
}

impl JobsHost {
    /// Makes the guest a host and starts the stand-ins and the agent, then waits for its hello.
    ///
    /// # Errors
    ///
    /// A line naming the step that failed.
    pub fn start(root: &Path) -> Result<JobsHost, String> {
        system::install(root)?;
        scratch_disk()?;
        tmpfs(Path::new(PUTS), "size=64m,mode=0755")?;
        let job_ids = (
            first_id("/etc/subuid")? + CONTAINER_ID,
            first_id("/etc/subgid")? + CONTAINER_ID,
        );
        let fuse = Root::mount(Path::new(TREES))?;
        for dir in [PROVIDER_DIR, PROVIDER_NEXT] {
            fs::create_dir_all(dir).map_err(|e| format!("make {dir}: {e}"))?;
            fs::set_permissions(dir, fs::Permissions::from_mode(0o755))
                .map_err(|e| format!("chmod {dir}: {e}"))?;
        }
        let provider = FakeProvider::start(Path::new(PROVIDER_DIR))
            .map_err(|e| format!("the stand-in provider in {PROVIDER_DIR}: {e}"))?;

        let runtime = Runtime::new().map_err(|e| format!("the registry's runtime: {e}"))?;
        let registry = runtime.block_on(Fixture::start_plain());
        let (layer, diff_id) = image::layer()?;
        let config = json!({
            "architecture": "amd64",
            "os": "linux",
            "config": {},
            "rootfs": {"type": "layers", "diff_ids": [diff_id]},
        })
        .to_string();
        let artifact = Artifact::image(vec![layer], &config);
        registry.publish(&artifact);
        let at = registry.at("127.0.0.1");

        let standin = Standin::start()?;
        agent::start(
            &standin,
            &[
                format!("--image-allow-loopback={at}/blackbox/"),
                format!("--mount-root-ro=trees={TREES}"),
                format!("--mount-root=put={PUTS}"),
                format!("--mount-provider={PROVIDER}={PROVIDER_DIR}/{SOCKET}"),
                format!("--mount-provider-wait={PROVIDER_WAIT_SECS}"),
            ],
        )?;
        agent::hello(&standin)?;
        Ok(JobsHost {
            standin,
            root: fuse,
            provider: Mutex::new(Some(provider)),
            job_ids,
            image: format!("{at}/{REPOSITORY}@{}", artifact.digest),
            gates: Mutex::new(BTreeMap::new()),
            placed: Mutex::new(Vec::new()),
            _registry: registry,
            _runtime: runtime,
        })
    }

    /// The provider, `None` while it is stopped.
    pub fn provider(&self) -> MutexGuard<'_, Option<FakeProvider>> {
        self.provider.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Runs `script` on the provider.
    ///
    /// # Errors
    ///
    /// A line, when the provider is stopped.
    pub fn with_provider<T>(&self, script: impl FnOnce(&FakeProvider) -> T) -> Result<T, String> {
        self.provider()
            .as_ref()
            .map(script)
            .ok_or_else(|| "the stand-in provider is stopped".to_owned())
    }

    /// Stops the provider as a restart does: its socket closed and gone, every call it held
    /// broken off. Gives every request it received.
    ///
    /// # Errors
    ///
    /// A line, when it was stopped already or its socket cannot be removed.
    pub fn stop_provider(&self) -> Result<Vec<Call>, String> {
        let provider = self
            .provider()
            .take()
            .ok_or_else(|| "the stand-in provider is stopped already".to_owned())?;
        let seen = provider.requests();
        drop(provider);
        let socket = format!("{PROVIDER_DIR}/{SOCKET}");
        fs::remove_file(&socket).map_err(|e| format!("remove {socket}: {e}"))?;
        Ok(seen)
    }

    /// Starts a provider again, with nothing prepared: `script` sets it up before its socket is
    /// where the agent connects (it is started beside it, then its socket is moved into place).
    ///
    /// # Errors
    ///
    /// A line, when it is running already, cannot be bound, or its socket cannot be moved.
    pub fn start_provider(&self, script: impl FnOnce(&FakeProvider)) -> Result<(), String> {
        let mut slot = self.provider();
        if slot.is_some() {
            return Err("the stand-in provider is running already".to_owned());
        }
        let provider = FakeProvider::start(Path::new(PROVIDER_NEXT))
            .map_err(|e| format!("the stand-in provider in {PROVIDER_NEXT}: {e}"))?;
        script(&provider);
        let (from, to) = (
            format!("{PROVIDER_NEXT}/{SOCKET}"),
            format!("{PROVIDER_DIR}/{SOCKET}"),
        );
        fs::rename(&from, &to).map_err(|e| format!("move {from} to {to}: {e}"))?;
        *slot = Some(provider);
        Ok(())
    }

    /// The ref of the tree of `job`.
    pub fn tree_ref(job: &str) -> String {
        format!("tree-{job}")
    }

    /// The ref of the put directory of `job`.
    pub fn put_ref(job: &str) -> String {
        format!("put-{job}")
    }

    /// The path of the tree of `job` in the FUSE root: what the provider answers for the job's
    /// first source by default (js-testkit's `mount_path`), relative to [`TREES`].
    pub fn tree_path(job: &str) -> String {
        format!("{HOST_ID}/js.{job}/0")
    }

    /// The put directory of `job`.
    pub fn put_dir(job: &str) -> PathBuf {
        Path::new(PUTS).join(job)
    }

    /// The owner tierstore gives a tree and a put directory: the job's one id, mode 0700.
    pub fn owner(&self) -> Owner {
        Owner {
            uid: self.job_ids.0,
            gid: self.job_ids.1,
            mode: 0o700,
        }
    }

    /// Makes what `job` names: its tree at `tree` in the FUSE root (relative to [`TREES`]) with
    /// its line, its put directory with the FIFO `go` (held open to write), and the provider's
    /// answer of the put directory for its ref.
    ///
    /// # Errors
    ///
    /// A line naming the step that failed.
    pub fn prepare_at(&self, job: &str, tree: &str) -> Result<(), String> {
        let line = tree_line(job);
        self.root
            .add_tree(tree, &self.owner(), (TREE_FILE, line.as_bytes()))?;
        let put = Self::put_dir(job);
        let fifo = put.join("go");
        fs::create_dir(&put).map_err(|e| format!("make {}: {e}", put.display()))?;
        nix::unistd::mkfifo(&fifo, nix::sys::stat::Mode::from_bits_truncate(0o600))
            .map_err(|e| format!("mkfifo {}: {e}", fifo.display()))?;
        let (uid, gid) = self.job_ids;
        for path in [&put, &fifo] {
            std::os::unix::fs::chown(path, Some(uid), Some(gid))
                .map_err(|e| format!("chown {}: {e}", path.display()))?;
        }
        fs::set_permissions(&put, fs::Permissions::from_mode(0o700))
            .map_err(|e| format!("chmod {}: {e}", put.display()))?;
        // Opened to read and write, so the open does not wait for a reader, and the job's open
        // to read does not wait for a writer.
        let gate = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&fifo)
            .map_err(|e| format!("open {}: {e}", fifo.display()))?;
        self.gates
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(job.to_owned(), gate);
        let put_path = put.display().to_string();
        self.with_provider(|p| p.mount_at(&Self::put_ref(job), &put_path))
    }

    /// [`JobsHost::prepare_at`] with the tree where the provider answers it by default.
    ///
    /// # Errors
    ///
    /// A line naming the step that failed.
    pub fn prepare(&self, job: &str) -> Result<(), String> {
        self.prepare_at(job, &Self::tree_path(job))
    }

    /// Places `job` under the allocation `<job>-<attempt>` in the next heartbeat's answer: its
    /// program reads its tree's [`TREE_FILE`].
    pub fn place(&self, job: &str, attempt: u32) {
        self.place_reading(job, attempt, TREE_FILE);
    }

    /// [`JobsHost::place`], the program reading the file `file` of its tree instead.
    pub fn place_reading(&self, job: &str, attempt: u32, file: &str) {
        let command = job::command(&format!("{TREE_TARGET}/{file}"), PUT_TARGET);
        self.placed
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push((job.to_owned(), attempt));
        self.standin.queue(job_start(
            (job, &allocation(job, attempt)),
            &self.image,
            &command,
            (&Self::tree_ref(job), &Self::put_ref(job)),
        ));
    }

    /// Lets `job` go: writes a byte to its FIFO and closes it.
    ///
    /// # Errors
    ///
    /// A line, when it has no FIFO held or the write fails.
    pub fn release(&self, job: &str) -> Result<(), String> {
        let mut gate = self
            .gates
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(job)
            .ok_or_else(|| format!("no FIFO of {job} is held"))?;
        gate.write_all(b"g")
            .map_err(|e| format!("let {job} go: {e}"))
    }

    /// Stops `job` in the next heartbeat's answer, as the job service stops a job its client
    /// cancelled (a stop with no reason).
    pub fn stop(&self, job: &str) {
        self.standin
            .queue(json!({"type": "job_stop", "job_id": job}));
    }

    /// The result the agent listed for `job` under the allocation of `attempt`, if it came.
    pub fn end_of(&self, job: &str, attempt: u32) -> Option<Value> {
        let allocation = allocation(job, attempt);
        self.standin
            .heard()
            .ends
            .iter()
            .find(|end| end["job_id"] == job && end["allocation_id"] == allocation.as_str())
            .cloned()
    }

    /// Waits until each of `jobs` (each under the allocation of attempt `attempt`) has written
    /// `started` or ended; then names each that ended without starting, or, when the wait ran
    /// out, each that did neither.
    ///
    /// # Errors
    ///
    /// A line naming the jobs that did not start, with what the agent said of them.
    pub fn wait_started(&self, jobs: &[&str], attempt: u32) -> Result<(), String> {
        let started = |job: &str| Self::put_dir(job).join("started").exists();
        let waiting = || -> Vec<String> {
            jobs.iter()
                .filter(|job| !started(job) && self.end_of(job, attempt).is_none())
                .map(|job| {
                    let state = self.standin.heard().states.get(*job).cloned();
                    format!("{job} (state {state:?})")
                })
                .collect()
        };
        let waited = agent::wait("the jobs' start", START_WITHIN, &mut || {
            let left = waiting();
            if left.is_empty() {
                Seen::Yes
            } else {
                Seen::No(left.join("; "))
            }
        });
        let ended: Vec<String> = jobs
            .iter()
            .filter(|job| !started(job))
            .filter_map(|job| self.end_of(job, attempt).map(|end| unstarted(job, &end)))
            .collect();
        match (waited, ended.is_empty()) {
            (Ok(()), true) => Ok(()),
            (Ok(()), false) => Err(ended.join("; ")),
            (Err(why), true) => Err(why),
            (Err(why), false) => Err(format!("{}; {why}", ended.join("; "))),
        }
    }

    /// Puts the host back as a case found it, whatever the case left: the root serving, the
    /// provider running and holding no kind of call, and every job placed since the last settling
    /// ended (let go, its FIFO closed, and stopped when the stand-in has no end of it), so a case
    /// that failed leaves no job holding a slot or its booking for the next. Gives what could not
    /// be put back: the provider that would not start, and the jobs that did not end in time.
    pub fn settle(&self) -> Vec<String> {
        let mut left_over = Vec::new();
        self.root.set_health(Health::Serves);
        let running = self.provider().is_some();
        if running {
            let _ = self.with_provider(|p| {
                for kind in [Kind::Prepare, Kind::Mount, Kind::Release, Kind::Sweep] {
                    p.unhold(kind);
                }
            });
        } else if let Err(why) = self.start_provider(|_| {}) {
            left_over.push(why);
        }
        self.gates
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        let placed =
            std::mem::take(&mut *self.placed.lock().unwrap_or_else(PoisonError::into_inner));
        let open: Vec<(String, u32)> = placed
            .into_iter()
            .filter(|(job, attempt)| self.end_of(job, *attempt).is_none())
            .collect();
        for (job, _) in &open {
            self.stop(job);
        }
        let left = || -> Vec<String> {
            open.iter()
                .filter(|(job, attempt)| self.end_of(job, *attempt).is_none())
                .map(|(job, _)| job.clone())
                .collect()
        };
        let _late = agent::wait(
            "the ends of the jobs left",
            END_WITHIN,
            &mut || match left().as_slice() {
                [] => Seen::Yes,
                jobs => Seen::No(jobs.join(", ")),
            },
        );
        left_over.extend(left().into_iter().map(|job| format!("{job} did not end")));
        left_over
    }

    /// Waits for the result of `job` under the allocation of `attempt`, for at most `within`.
    ///
    /// # Errors
    ///
    /// A line, when none came.
    pub fn wait_end(&self, job: &str, attempt: u32, within: Duration) -> Result<Value, String> {
        let mut end = None;
        agent::wait(&format!("the end of {job}"), within, &mut || {
            end = self.end_of(job, attempt);
            match &end {
                Some(_) => Seen::Yes,
                None => Seen::No(format!("state {:?}", self.standin.heard().states.get(job))),
            }
        })?;
        end.ok_or_else(|| format!("no end of {job}"))
    }

    /// Places `job`, waits for it to start, lets it go and gives its end.
    ///
    /// # Errors
    ///
    /// A line, when it did not start or end in time.
    pub fn run(&self, job: &str, attempt: u32) -> Result<Value, String> {
        self.place(job, attempt);
        self.wait_started(&[job], attempt)?;
        self.release(job)?;
        self.wait_end(job, attempt, END_WITHIN)
    }

    /// What the job `job` wrote into its put directory as `seen`.
    pub fn seen(job: &str) -> String {
        fs::read_to_string(Self::put_dir(job).join("seen")).unwrap_or_default()
    }

    /// Everything the agent's unit logged (all of it, where guest/system.rs's `journal` gives the
    /// last lines, for a failure's message): a case counts the agent's findings in it.
    pub fn journal() -> String {
        system::run(
            "journalctl",
            &["--unit", system::UNIT, "--no-pager", "--output", "cat"],
        )
        .unwrap_or_else(|why| why)
    }
}

/// The allocation of attempt `attempt` of `job`.
fn allocation(job: &str, attempt: u32) -> String {
    format!("{job}-{attempt}")
}

/// The first id of the job user's first range in `file` (`/etc/subuid` or `/etc/subgid`) that
/// holds at least 65536 ids, as the agent takes it.
fn first_id(file: &str) -> Result<u32, String> {
    let text = fs::read_to_string(file).map_err(|e| format!("read {file}: {e}"))?;
    text.lines()
        .filter_map(|line| {
            let mut fields = line.trim().split(':');
            let (owner, first, count) = (fields.next()?, fields.next()?, fields.next()?);
            let (first, count) = (first.parse::<u32>().ok()?, count.parse::<u64>().ok()?);
            (owner == JOB_USER && count >= 65_536).then_some(first)
        })
        .next()
        .ok_or_else(|| format!("{file} gives {JOB_USER} no range of 65536 ids"))
}

/// Mounts a tmpfs with the options `options` at `at`, made when missing.
fn tmpfs(at: &Path, options: &str) -> Result<(), String> {
    fs::create_dir_all(at).map_err(|e| format!("make {}: {e}", at.display()))?;
    mount(
        Some("tmpfs"),
        at,
        Some("tmpfs"),
        MsFlags::MS_NOSUID | MsFlags::MS_NODEV,
        Some(options),
    )
    .map_err(|e| format!("mount a tmpfs at {}: {e}", at.display()))
}

/// Gives the package's scratch mount point an XFS file system mounted with project quota, on a
/// sparse image in a tmpfs of its own, and makes the package's directories on it again.
fn scratch_disk() -> Result<(), String> {
    tmpfs(Path::new(DISK_DIR), "size=1200m,mode=0700")?;
    File::create(DISK)
        .and_then(|disk| disk.set_len(DISK_BYTES))
        .map_err(|e| format!("make {DISK}: {e}"))?;
    system::run("/usr/sbin/mkfs.xfs", &["-q", DISK])?;
    system::run(
        "/usr/bin/mount",
        &["-t", "xfs", "-o", "loop,prjquota", DISK, SCRATCH],
    )?;
    system::run(
        "systemd-tmpfiles",
        &["--create", "/usr/lib/tmpfiles.d/js-agent-crun.conf"],
    )
    .map(|_| ())
}
