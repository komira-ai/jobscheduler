//! What the lease code asks of [`Oci`], answered with a bundle, `crun run` and helper
//! containers: whether the image is usable, who may write the lease's directories,
//! making and starting the container, how it ended, signalling it, removing what it left.

use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use super::crun::{RunEnd, log_path};
use super::image::{ImageCheckError, PinnedImage, hex_of};
use super::logs::{self, Capture, Launch};
use super::words::{crun_words, init_words};
use super::{JobError, Mapping, Oci, at, helper, init, mounts, spec};
use crate::container::{
    ActionUser, ContainerSpec, DAEMON_OWNER, Dirs, Ended, Isolation, own_nproc_hard_limit,
};
use crate::running::Running;

/// The files in which `crun` and the container's init say why a container did not run.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Reports {
    /// `crun`'s JSON log: read its error records with [`crun_words`].
    pub log: PathBuf,
    /// The init's report, written only when it could not start the program: read it
    /// with [`init_words`].
    pub init: PathBuf,
}

/// The mode of the lease directory and of the small files in it the container reads:
/// the container's ids are not the daemon user's, so they reach them as "others".
const OPEN_DIR: u32 = 0o755;
const OPEN_FILE: u32 = 0o644;

/// The `hosts` file of every job's container: loopback only, as `--network=none`.
const HOSTS: &str = "127.0.0.1 localhost\n::1 localhost\n";

/// The `resolv.conf` of every job's container: the one nameserver a namespace with
/// loopback only has, 127.0.0.1, which nothing listens on. A name that is not in `hosts`
/// then fails at once with a refused query, which glibc reports as `EAI_AGAIN` (a
/// transient failure, as a node without a reachable resolver gives), never as `EAI_NONAME`
/// (no such host) and never as a wait for a timeout. glibc fails at once on the refused
/// query; musl sends on an unconnected socket and would wait out its default 5 s twice per
/// lookup, which `timeout:1 attempts:1` bounds. The image's own file, if it ships one, is
/// covered.
pub const RESOLV_CONF: &str = "nameserver 127.0.0.1\noptions timeout:1 attempts:1\n";

/// Writes `bytes` to `path`, readable by others.
async fn write_open(path: &Path, bytes: &[u8]) -> Result<(), JobError> {
    at(path, tokio::fs::write(path, bytes).await)?;
    let mode = std::fs::Permissions::from_mode(OPEN_FILE);
    at(path, tokio::fs::set_permissions(path, mode).await)
}

/// Makes `path` (and its parents), searchable by others.
async fn open_dir(path: &Path) -> Result<(), JobError> {
    at(path, tokio::fs::create_dir_all(path).await)?;
    let mode = std::fs::Permissions::from_mode(OPEN_DIR);
    at(path, tokio::fs::set_permissions(path, mode).await)
}

/// Who owns a directory of a lease while its container may run, for a daemon that makes
/// the directories itself (a root daemon with a job user).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Owner {
    /// The job user: the account `crun` runs as, which writes the lease's state and log.
    Job,
    /// The job's own id in the container ([`Oci::container_ids`] of its slot), which the
    /// job writes as.
    Container,
}

/// The directories of one lease.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LeaseDirs {
    /// The lease directory, named by the container.
    pub dir: PathBuf,
    /// The input root, the overlay's lower layer.
    pub root: PathBuf,
    /// The overlay's upper layer.
    pub upper: PathBuf,
    /// The overlay's work directory.
    pub work: PathBuf,
    /// The directory behind the job's home directory.
    pub home: PathBuf,
}

impl LeaseDirs {
    /// Every directory to make, parents first, each `0755`, with its owner.
    pub fn to_make(&self) -> Vec<(PathBuf, Owner)> {
        let writable = self.dir.join(spec::WRITABLE_DIR);
        vec![
            (self.dir.clone(), Owner::Job),
            (self.root.clone(), Owner::Container),
            (self.upper.clone(), Owner::Container),
            (self.work.clone(), Owner::Container),
            (writable, Owner::Job),
            (self.home.clone(), Owner::Container),
        ]
    }
}

impl Oci {
    /// The directories of the lease `name`, none made.
    pub fn lease_dirs(&self, name: &str) -> LeaseDirs {
        let dir = self.lease(name);
        let home = spec::WRITABLE[0].0;
        LeaseDirs {
            root: dir.join("root"),
            upper: dir.join("upper"),
            work: dir.join("work"),
            home: dir.join(spec::WRITABLE_DIR).join(home),
            dir,
        }
    }

    /// The directory of `image` in the store (its unpacked root is in it), which a caller
    /// that finds the image unfit removes to have it fetched again.
    pub fn image_dir(&self, image: &PinnedImage) -> PathBuf {
        self.images.dir_of(&image.digest)
    }

    /// The job user's uid and gid: the owner of the lease directory ([`Owner::Job`]).
    pub fn job_ids(&self) -> (u32, u32) {
        (self.ids.uid, self.ids.gid)
    }

    /// The host uid and gid the job of `user` runs as: its id in the container
    /// ([`ActionUser::id`], `ACTION_ID` plus its slot) is that id of the job user's
    /// subordinate range, `sub_uid + ACTION_ID + slot`. The owner of what the job writes
    /// ([`Owner::Container`]); the jobs of two slots are two host users.
    pub fn container_ids(&self, user: ActionUser) -> (u32, u32) {
        (self.ids.sub_uid + user.id(), self.ids.sub_gid + user.id())
    }

    /// The directories of `dirs` to hand over and the `rw` directory among them.
    async fn hand_over(&self, owner: &str, dirs: &Dirs<'_>) -> Result<(), JobError> {
        let rw = dirs.lease.join(spec::WRITABLE_DIR);
        // The directories are the daemon's to make and open until they are given to the
        // container (any slot's owner); given back, they are the container's ids' until the
        // clean.
        if owner != DAEMON_OWNER {
            open_dir(dirs.lease).await?;
            open_dir(&rw).await?;
            for (name, _) in spec::WRITABLE {
                open_dir(&rw.join(name)).await?;
            }
        }
        let mut whole = vec![dirs.upper, dirs.work, rw.as_path()];
        // With the cache the input root's files are links to its entries: only its
        // directories are given. Without, everything.
        let only_dirs = dirs.helper.is_some().then_some(dirs.root);
        if only_dirs.is_none() {
            whole.insert(0, dirs.root);
        }
        let job = helper::give_job(&self.modes, &self.daemon, owner, only_dirs, &whole);
        self.run_jobs("give", Mapping::Setup, &[job]).await
    }

    /// Writes the bundle of `spec`: `config.json` and the `hosts`, `hostname` and `resolv.conf`
    /// files it binds. A `wired` container gets the configured `resolv.conf` and route wait
    /// ([`OciConfig::resolv_conf`](super::OciConfig::resolv_conf),
    /// [`OciConfig::route_wait`](super::OciConfig::route_wait)); one that is not gets
    /// [`RESOLV_CONF`] and no wait.
    ///
    /// A host container ([`Isolation::Host`]) gets `config.json` alone (it binds no file and
    /// its root is the host's `/`) and the [`HOST_LEASE_MARKER`](super::HOST_LEASE_MARKER),
    /// and only in a lease directory that is the daemon's own: `crun` then runs as the daemon
    /// for it ([`Oci::lease_user`]).
    async fn write_bundle(&self, spec: &ContainerSpec, wired: bool) -> Result<(), JobError> {
        open_dir(&spec.dir).await?;
        if spec.isolation == Isolation::Host {
            if super::owner_of(&spec.dir, true) != Some(self.own_ids().0) {
                let why = "a host container's lease directory is not the daemon's own";
                return Err(JobError::Io {
                    path: spec.dir.clone(),
                    source: std::io::Error::new(std::io::ErrorKind::PermissionDenied, why),
                });
            }
            let marker = spec.dir.join(super::HOST_LEASE_MARKER);
            write_open(&marker, b"").await?;
            return self.write_config(spec, Path::new("/"), 0).await;
        }
        let etc = spec.dir.join("etc");
        open_dir(&etc).await?;
        write_open(&etc.join("hosts"), HOSTS.as_bytes()).await?;
        let hostname = format!("{}\n", spec::HOSTNAME);
        write_open(&etc.join("hostname"), hostname.as_bytes()).await?;
        let (resolv_conf, route_wait_secs) = match wired {
            true => (self.resolv_conf.as_str(), self.route_wait_secs),
            false => (RESOLV_CONF, 0),
        };
        write_open(&etc.join("resolv.conf"), resolv_conf.as_bytes()).await?;
        let rootfs = self.images.rootfs_of(&spec.image_digest);
        self.write_config(spec, &rootfs, route_wait_secs).await
    }

    /// Writes `bundle/config.json` of `spec` over `rootfs`, the init waiting
    /// `route_wait_secs` for a route.
    async fn write_config(
        &self,
        spec: &ContainerSpec,
        rootfs: &Path,
        route_wait_secs: u64,
    ) -> Result<(), JobError> {
        let placement = spec::Placement {
            rootfs,
            cgroup: &spec.cgroup_parent,
            ids: &self.ids,
            arch: self.arch,
            init: &self.init,
            init_dest: &self.init_dest,
            route_wait_secs,
        };
        // A rootless daemon cannot give a job a process limit above its own hard one.
        let mut job = spec.clone();
        job.limits = spec.limits.within_nproc(own_nproc_hard_limit());
        let bytes = spec::render(&spec::action_config(&job, &placement)?)?;
        let bundle = spec.dir.join("bundle");
        at(&bundle, tokio::fs::create_dir_all(&bundle).await)?;
        let path = bundle.join("config.json");
        at(&path, tokio::fs::write(&path, bytes).await)
    }
}

impl Oci {
    /// The image is unpacked, once per digest and off the job path; a lease finds it
    /// there with one `stat`.
    ///
    /// # Errors
    /// The image cannot be fetched or unpacked, or names an index.
    pub async fn check_pinned(&self, image: &PinnedImage) -> Result<(), ImageCheckError> {
        self.images.ensure(self, image).await
    }

    /// Pins `image` for the lease `name` (the name [`Oci::lease_dirs`] and [`Oci::remove`]
    /// take): until [`Oci::unpin_image`] of the same name, no removal of the store
    /// ([`Oci::collect_images`], [`Oci::remove_image`]) takes the image, in this backend or
    /// in any other on the same scratch directory, and whether or not the process that
    /// pinned it still lives. A lease pins before [`Oci::check_pinned`]: an image removed
    /// before the pin is fetched again by that check, and one that is there once the check
    /// returns stays. It waits while a removal is setting the digest aside (a rename). A
    /// second pin of the same name replaces the first.
    ///
    /// # Errors
    /// [`JobError::Io`], naming the pins' directory: the digest is not `sha256:` and 64
    /// lowercase hex digits, the name is not `[A-Za-z0-9._-]` (not empty, not starting with
    /// `.`), or a directory or file of the pins could not be made or opened or is not the
    /// running user's alone.
    pub fn pin_image(&self, image: &PinnedImage, name: &str) -> Result<(), JobError> {
        at(self.images.pins(), self.images.pin(&hex_of(image), name))
    }

    /// Removes the pin of the lease `name` ([`Oci::pin_image`]): only once its container is
    /// gone (removed, or never made). A lease with no pin has nothing to remove.
    ///
    /// # Errors
    /// [`JobError::Io`], naming the pins' directory: the name is not a lease name, or the pin
    /// could not be removed (it stays, and the image with it).
    pub fn unpin_image(&self, name: &str) -> Result<(), JobError> {
        at(self.images.pins(), self.images.unpin(name))
    }

    /// Removes `image` from the store (a root daemon removes the files of any owner) so that
    /// the next [`Oci::check_pinned`] fetches it again, waiting for a fetch of it under way.
    /// No container may run on it: its root is the lower layer of the mounts of one. An image
    /// a lease of any backend on the store pins ([`Oci::pin_image`]) is kept and the removal
    /// refused: a caller unpins its own lease before it removes the image.
    ///
    /// # Errors
    /// A lease pins the image or another removal holds it (`ResourceBusy`), the digest is not
    /// one, or the directory could not be removed.
    pub async fn remove_image(&self, image: &PinnedImage) -> std::io::Result<()> {
        self.images.remove(image).await
    }

    /// One helper container runs this daemon's give mode ([`helper::HelperModes`]) over the directories
    /// (the lease's `rw` directory, which holds the job's home directory, among them), to
    /// `owner` in the setup namespace: the job's ([`ActionUser::setup_owner`] of its slot;
    /// [`CONTAINER_OWNER`](crate::container::CONTAINER_OWNER) for slot 0) before its
    /// container runs, the daemon's ([`DAEMON_OWNER`]) after.
    ///
    /// # Errors
    /// The helper could not be made or failed, in `crun`'s words.
    pub async fn give(&self, owner: &str, dirs: &Dirs<'_>) -> Result<(), String> {
        Ok(self.hand_over(owner, dirs).await?)
    }

    /// Writes the bundle of `spec`, with the configured `resolv.conf` and route wait: a
    /// container whose network the host wires.
    ///
    /// # Errors
    /// A file of the bundle could not be written.
    pub async fn create(&self, spec: &ContainerSpec) -> Result<(), String> {
        Ok(self.write_bundle(spec, true).await?)
    }

    /// Writes the bundle of `spec` for a container with loopback only, whatever the
    /// configuration says: [`RESOLV_CONF`] and no route wait, so the init
    /// starts the job at once. For a container the host does not wire (a job that asked for no
    /// network on a host whose others are wired).
    ///
    /// # Errors
    /// A file of the bundle could not be written.
    pub async fn create_loopback(&self, spec: &ContainerSpec) -> Result<(), String> {
        Ok(self.write_bundle(spec, false).await?)
    }

    /// `crun run` on a thread of its own; it ends when the container does. The
    /// container's stdout and stderr are pipes, drained into the lease's files and
    /// [`Running::tail`] as [`logs`](super::logs) says: the files are made here (in
    /// `spec.dir`, [`stdout_path`](super::stdout_path) and
    /// [`stderr_path`](super::stderr_path), new and empty), and the run is not over until
    /// the drain is (a bounded wait). `file_cap` is the most bytes of each stream this run's
    /// files keep; `None` is the runtime's [`LogLimits::file_cap`](super::LogLimits::file_cap).
    /// The ring and the drain grace are the runtime's.
    ///
    /// # Errors
    /// The init's report file, a log file or the thread could not be made.
    pub fn start(&self, spec: &ContainerSpec, file_cap: Option<u64>) -> Result<Running, String> {
        let crun = self.crun_of(spec);
        let (dir, name) = (spec.dir.clone(), spec.name.clone());
        let bundle = dir.join("bundle");
        let thread = format!("crun-{name}");
        // The init's stdin: where it says why the program could not be started.
        let report = init::create_report(&dir)?;
        let capture = Arc::new(Capture::create(&dir, self.run_logs(file_cap))?);
        let launch: Launch = Box::new(move |stdout, stderr| {
            Box::pin(async move { crun.run(&dir, &name, &bundle, report, stdout, stderr).await })
        });
        let run = logs::supervise(capture.clone(), launch);
        Ok(Running::spawn(thread, run)?.with_capture(capture))
    }

    /// The runtime's limits on a job's output with the file cap of one run: `file_cap`, or
    /// the runtime's own when it is `None`.
    pub(super) fn run_logs(&self, file_cap: Option<u64>) -> logs::LogLimits {
        logs::LogLimits {
            file_cap: file_cap.unwrap_or(self.logs.file_cap),
            ..self.logs
        }
    }

    /// `crun run`'s exit status is the job's, unless `crun` itself failed: told by an
    /// error record in its log.
    ///
    /// # Errors
    /// `crun` itself could not be run or did not finish.
    pub async fn ended(&self, spec: &ContainerSpec, running: &Running) -> Result<Ended, String> {
        self.ended_as(spec, running.run_end()).await
    }

    /// [`Oci::ended`] for a run whose end is `end`, however it was learnt (an exit record
    /// of a supervisor, say): the same reading of `crun`'s log and the init's report in
    /// `spec.dir`.
    ///
    /// # Errors
    /// `end` is a failure of `crun` itself.
    pub async fn ended_as(&self, spec: &ContainerSpec, end: RunEnd) -> Result<Ended, String> {
        match end {
            RunEnd::Exited(0) => Ok(Ended::Exited(0)),
            RunEnd::Exited(code) => {
                let log = tokio::fs::read_to_string(log_path(&spec.dir)).await;
                let report = tokio::fs::read_to_string(init::report_path(&spec.dir)).await;
                if crun_words(&log.unwrap_or_default()).is_empty()
                    && init_words(&report.unwrap_or_default()).is_empty()
                {
                    Ok(Ended::Exited(code))
                } else {
                    Ok(Ended::NotRun(format!("exited {code}")))
                }
            }
            RunEnd::Failed(why) => Err(why),
        }
    }

    /// Where `crun`'s own words about the container of `spec` are: its JSON log, and the
    /// report the container's init writes when it cannot start the program.
    pub fn reports(&self, spec: &ContainerSpec) -> Reports {
        Reports {
            log: log_path(&spec.dir),
            init: init::report_path(&spec.dir),
        }
    }

    /// The user the bundle in the lease directory `dir` runs its job as: the uid of its
    /// `process.user`, when that is a slot's ([`ActionUser::of_id`]). None when the bundle
    /// cannot be read, is not JSON, or names another uid (a host container's root). For a
    /// run an earlier process started, whose user was never recorded but in its bundle: a
    /// release that ran every job as slot 0's id wrote that id there, whatever its slot.
    pub fn bundle_user(&self, dir: &Path) -> Option<ActionUser> {
        let bytes = std::fs::read(dir.join("bundle/config.json")).ok()?;
        let config: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
        let uid = config["process"]["user"]["uid"].as_u64()?;
        ActionUser::of_id(u32::try_from(uid).ok()?)
    }

    /// Reads back the mounts of the started container of `spec` and compares them with its
    /// bundle ([`mounts::problems`]): the replacement for the engine's read-back after a
    /// create. Blocking: it runs `crun state` and reads a file of `/proc`. The container
    /// must be running; one that is not yet gives an error, and the caller may ask again.
    ///
    /// # Errors
    /// `crun state` failed, the container's `mountinfo` or the bundle could not be read,
    /// or a mount the bundle flags lacks the flag.
    pub fn verify_mounts(&self, spec: &ContainerSpec) -> Result<(), String> {
        Ok(self.read_back(spec)?)
    }

    /// [`Oci::verify_mounts`] with its errors typed.
    fn read_back(&self, spec: &ContainerSpec) -> Result<(), JobError> {
        let pid = self.crun_for(&spec.dir).pid(&spec.dir, &spec.name)?;
        let info = PathBuf::from(format!("/proc/{pid}/mountinfo"));
        let mountinfo = at(&info, std::fs::read_to_string(&info))?;
        let path = spec.dir.join("bundle/config.json");
        let bytes = at(&path, std::fs::read(&path))?;
        let config = serde_json::from_slice(&bytes).map_err(spec::SpecError::Json)?;
        let found = mounts::problems(&config, &mountinfo);
        if found.is_empty() {
            Ok(())
        } else {
            Err(JobError::Mounts(found))
        }
    }

    /// The host pid of the started container's first process (the init), from `crun state`.
    /// Blocking. The agent that wires the container's network from the host asks for it
    /// after [`Oci::start`], as often as it takes until the container is there: an error
    /// before then is expected.
    ///
    /// # Errors
    /// `crun state` failed (the container is not made yet, or is gone) or named no pid.
    pub fn container_pid(&self, spec: &ContainerSpec) -> Result<u32, String> {
        let pid = self.crun_for(&spec.dir).pid(&spec.dir, &spec.name)?;
        u32::try_from(pid).map_err(|_| format!("crun state: pid {pid} is not a pid"))
    }

    /// Sends `SIGTERM` to the container `name`, with `crun` run as [`Oci::lease_user`]. A
    /// container with no state (one that has ended, as `crun run` removes it on its way out,
    /// or one `crun` has not made yet) has nothing to signal, and that is not an error: a
    /// caller that must know the container is over waits for its run, and kills the lease's
    /// cgroup if it does not end.
    ///
    /// # Errors
    /// `crun kill` could not be run, or failed while the container's state is still there.
    pub async fn terminate(&self, name: &str) -> Result<(), String> {
        let lease = self.lease(name);
        self.crun_for(&lease).kill(&lease, name, 15).await
    }

    /// `crun delete --force`: nothing to do when `crun run` ended normally (it deletes
    /// its container as it exits), and the removal of the container, its cgroup and
    /// its state when it did not. Always run rather than guessed from the state
    /// directory's layout, which is `crun`'s to change. `crun` runs as
    /// [`Oci::lease_user`].
    ///
    /// # Errors
    /// `crun delete` failed and the state did not go away.
    pub fn remove(&self, name: &str) -> Result<(), String> {
        let lease = self.lease(name);
        self.crun_for(&lease).delete_blocking(&lease, name)
    }

    /// The driver that starts the container of `spec`: the job user's for a contained one,
    /// and for a host one the driver of its lease directory ([`Oci::crun_for`]), which
    /// [`Oci::create`] made sure is the daemon's.
    pub(crate) fn crun_of(&self, spec: &ContainerSpec) -> super::crun::Crun {
        match spec.isolation {
            Isolation::Contained => self.crun.clone(),
            Isolation::Host => self.crun_for(&spec.dir),
        }
    }

    /// Removes `dir` whatever ids own what is in it ([`Oci::remove_dir_blocking`]).
    ///
    /// # Errors
    /// The helper or the removal failed.
    pub fn remove_dir(&self, dir: &Path) -> Result<(), String> {
        Ok(self.remove_dir_blocking(dir)?)
    }
}
