//! The pure part of the crun runtime: what a run's spec becomes for js-contain, and how a
//! container's end becomes the runtime's answer.

use std::path::Path;

use js_agent_wire::{CpuThrottle, HostPort, JobUsage, LogTail};
use js_contain::cgroup::{LeaseCgroup, OomOutcome};
use js_contain::cgroup_usage::NumaSample;
use js_contain::container::{ContainerLimits, ContainerSpec, Ended, HostMount};
use js_contain::oci::image::PinnedImage;
use js_contain::oci::{LeaseDirs, LogTail as Captured, StreamTail};
use js_contain::{ActionUser, Isolation};

use super::dirs::TMP_PLACES;
use crate::cli_runtime::{DEFAULT_PIDS, FILES_TARGET, SCRATCH_TARGET, text_of};
use crate::lifecycle::{Exit, RunSpec};

/// Where the container sees the overlay of its (empty) input root, and where the job
/// starts: the image's own `WORKDIR` is not applied (see
/// [`ImageConfig::working_dir`](crate::image::ImageConfig::working_dir)).
pub(super) const EXEC_ROOT: &str = "/work";

/// The exit code of a container that did not run to an exit: `crun` or the init reported
/// an error, or `crun` could not be run. The code a shell gives for a command it found and
/// could not invoke.
pub(super) const NOT_RUN: i32 = 126;

/// The exit code of a process the kernel killed (`SIGKILL`).
const KILLED: i32 = 137;

/// The image of a run as the image store names it: `<repository>@sha256:<64 hex digits>`
/// with the tag, if the reference has one, left out (the digest pins the image; the store
/// asks the registry for the repository and the digest).
///
/// # Errors
/// The reference names no sha256 digest.
pub(super) fn pinned(image: &str) -> Result<PinnedImage, String> {
    let digest = image.rsplit_once('@').map(|(_, digest)| digest);
    let valid = |digest: &&str| {
        digest.strip_prefix("sha256:").is_some_and(|hex| {
            hex.len() == 64 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        })
    };
    let digest = digest
        .filter(valid)
        .ok_or_else(|| format!("image {image} is not pinned by a sha256 digest"))?;
    let name = image.rsplit_once('@').map_or(image, |(name, _)| name);
    // A tag is a ':' after the last '/' (a ':' before it is a registry's port).
    let repository = match name.rsplit_once(':') {
        Some((repository, tag)) if !tag.contains('/') => repository,
        _ => name,
    };
    Ok(PinnedImage {
        reference: format!("{repository}@{digest}"),
        digest: digest.to_owned(),
    })
}

/// The container of `run` named `name` over `image`, with its directories, the cgroup
/// `cgroup_parent`, and its job run as `user` (its slot's). The program and environment are
/// empty here: the image's config gives
/// them ([`ImageConfig::apply`](crate::image::ImageConfig::apply)), and the job's
/// environment goes over the image's after that ([`job_env`]). The container is given the FUSE
/// device when the run asks for it ([`RunSpec::fuse`]).
///
/// The run's scratch directory, the job's temporary directory (`tmp`, when given: its `tmp`
/// at `/tmp` and its `var-tmp` at `/var/tmp`, read-write, no program run from them), the
/// run's mounts and its files are bound after the exec root, in that order, as js-contain
/// wants host mounts; a mount of the run's below `/tmp` is bound after the temporary
/// directory.
pub(super) fn container_spec(
    name: &str,
    run: &RunSpec,
    image: &PinnedImage,
    (lease, tmp): (&LeaseDirs, Option<&Path>),
    (cgroup_parent, user): (&str, ActionUser),
) -> ContainerSpec {
    let bind = |target: &str, source: &Path, read_only: bool| HostMount {
        target: target.to_owned(),
        source: source.to_owned(),
        read_only,
        recursive: true,
        no_exec: false,
    };
    let mut mounts = vec![bind(SCRATCH_TARGET, &run.scratch, false)];
    if let Some(tmp) = tmp {
        mounts.extend(TMP_PLACES.map(|(dir, target)| HostMount {
            target: target.to_owned(),
            source: tmp.join(dir),
            read_only: false,
            recursive: false,
            no_exec: true,
        }));
    }
    mounts.extend(
        run.mounts
            .iter()
            .map(|mount| bind(&mount.target, &mount.host, mount.ro)),
    );
    mounts.extend(
        run.files
            .iter()
            .map(|files| bind(FILES_TARGET, files, true)),
    );
    ContainerSpec {
        name: name.to_owned(),
        image: image.reference.clone(),
        image_digest: image.digest.clone(),
        dir: lease.dir.clone(),
        cgroup_parent: cgroup_parent.to_owned(),
        isolation: Isolation::Contained,
        exec_root: EXEC_ROOT.to_owned(),
        input_root: lease.root.clone(),
        upper: lease.upper.clone(),
        overlay_work: lease.work.clone(),
        working_directory: String::new(),
        env: Vec::new(),
        argv: Vec::new(),
        // The memory booking is no limit: neither the lease (`LeasePolicy::TrackedMemory`) nor
        // the container's own cgroup, which the job reads as its `/sys/fs/cgroup`, has a
        // `memory.max`. The CPU booking is a guarantee the lease's `cpu.weight` keeps, not a
        // ceiling: no cgroup of the job has a `cpu.max` unless the operator set a ceiling
        // (`Maker::make_recorded`).
        limits: ContainerLimits {
            pids: run.pids.unwrap_or(DEFAULT_PIDS),
            ..ContainerLimits::DEFAULT
        },
        shared: Vec::new(),
        mounts,
        // A run's GPUs are given after the image's config ([`super::gpu::Wiring::apply`]).
        devices: Vec::new(),
        fuse: run.fuse,
        user,
        mounted_root: None,
        // The job's init waits for the listener of each of its host ports.
        listen_ports: run.host_ports.iter().map(HostPort::job_port).collect(),
    }
}

/// The host container of `run` named `name` ([`Isolation::Host`]): the same as
/// [`container_spec`]'s but for what js-contain's host config reads differently. The job
/// starts in the run's scratch directory on the host (its exec root), and it is given no
/// mount: it sees the host's own paths, its scratch directory among them. The image's
/// config still gives the program and the environment; its root is not used.
pub(super) fn host_spec(
    name: &str,
    run: &RunSpec,
    image: &PinnedImage,
    lease: &LeaseDirs,
    (cgroup_parent, user): (&str, ActionUser),
) -> ContainerSpec {
    ContainerSpec {
        isolation: Isolation::Host,
        exec_root: run.scratch.to_string_lossy().into_owned(),
        mounts: Vec::new(),
        ..container_spec(name, run, image, (lease, None), (cgroup_parent, user))
    }
}

/// Sets the job's environment (`env`, [`RunSpec::env`]) in `container`, whose image config
/// is applied: the image's variables stay, and a job variable replaces every image
/// variable of its name. The job's follow the image's, in the order given. Called after
/// [`ImageConfig::apply`](crate::image::ImageConfig::apply), which replaces the whole
/// environment, and before a GPU run's variables, which go over the job's.
pub(super) fn job_env(container: &mut ContainerSpec, env: &[(String, String)]) {
    container
        .env
        .retain(|(name, _)| !env.iter().any(|(job, _)| job == name));
    container.env.extend(env.iter().cloned());
}

/// The `TMPDIR` of a contained job: its `/tmp`, the temporary directory the runtime binds
/// there, over the image's own value. A job cannot name `TMPDIR`: the agent owns the name
/// (`js_types::env::OWNED_ENV_NAMES`), and the wire refuses a start that sets it.
pub(super) fn tmp_env(container: &mut ContainerSpec) {
    job_env(
        container,
        &[(TMPDIR.to_owned(), TMP_PLACES[0].1.to_owned())],
    );
}

/// The variable that names where a program makes its temporary files.
const TMPDIR: &str = "TMPDIR";

/// Sets the program of a root of layers alone, which has no image configuration: `args` as
/// given (the first an absolute path in the root, the program), with an environment of the
/// default `PATH` alone, which the job's goes over ([`job_env`]).
pub(super) fn bare(args: &[String], container: &mut ContainerSpec) {
    container.argv = args.to_vec();
    container.env = vec![("PATH".to_owned(), crate::image::DEFAULT_PATH.to_owned())];
}

/// The container of an adopted run, rebuilt from what its sidecar records: what a stop, an
/// end, the pid ask and the image collection read of it (its name, directory, image digest
/// and cgroup), and the user its job runs as, which a start of another run checks is not
/// its own. The bundle exists already and the container is never made again, so the rest
/// is empty, and the isolation, which only the bundle and the start read, is left contained:
/// the calls by the lease's name follow the owner of its directory
/// ([`Oci::lease_user`](js_contain::Oci::lease_user)), a host lease's being the agent's.
pub(super) fn adopted_spec(
    name: &str,
    image_digest: &str,
    lease: &LeaseDirs,
    (cgroup_parent, user): (&str, ActionUser),
) -> ContainerSpec {
    ContainerSpec {
        name: name.to_owned(),
        image: image_digest.to_owned(),
        image_digest: image_digest.to_owned(),
        dir: lease.dir.clone(),
        cgroup_parent: cgroup_parent.to_owned(),
        isolation: Isolation::Contained,
        exec_root: EXEC_ROOT.to_owned(),
        input_root: lease.root.clone(),
        upper: lease.upper.clone(),
        overlay_work: lease.work.clone(),
        working_directory: String::new(),
        env: Vec::new(),
        argv: Vec::new(),
        limits: ContainerLimits::DEFAULT,
        shared: Vec::new(),
        mounts: Vec::new(),
        devices: Vec::new(),
        fuse: false,
        user,
        mounted_root: None,
        listen_ports: Vec::new(),
    }
}

/// What a container's end is to the lifecycle: the exit status of the job, or [`NOT_RUN`]
/// for one that did not run; flagged out of memory only when the kernel's killer ran for a
/// limit inside the lease (a node short of memory is not the booking's fault). The agent writes
/// no limit on a lease, so that is a lease an agent of an earlier release made with its booking
/// as `memory.max` and this one adopted, or one whose job put a limit on a cgroup of its own.
pub(super) fn exit_of(ended: Result<Ended, String>, oom: Option<&OomOutcome>) -> Exit {
    let code = match ended {
        Ok(Ended::Exited(code)) => code,
        Ok(Ended::NotRun(_)) | Err(_) => NOT_RUN,
    };
    let own = matches!(oom, Some(OomOutcome::OwnLimit { .. }));
    Exit {
        code: if own { KILLED } else { code },
        oom_killed: own,
    }
}

/// The name of the container's cgroup below its lease's: where `crun` makes it from the
/// bundle's `cgroupsPath`.
const CTR: &str = "ctr";

/// The cgroup of the container of a lease whose cgroup is `lease`: `<lease>/ctr`, the
/// layout the usage sampler and the integrity check read.
pub(super) fn ctr_of(lease: &Path) -> std::path::PathBuf {
    lease.join(CTR)
}

/// What a container's end is, with the kernel's account of it read from the lease's cgroup
/// (`memory.events`, and the actions cgroup's `memory.events.local`): [`exit_of`] with the
/// OOM outcome js-contain classifies, and whether that outcome is a kill its host's memory
/// made ([`OomOutcome::BusyNode`]: the OOM killer ran in the lease for no limit of its own),
/// which the job's result reports apart from its exit
/// ([`Runtime::host_memory_kill`](crate::lifecycle::Runtime::host_memory_kill)). A cgroup that
/// cannot be read says nothing of an OOM kill, so the end is the exit as crun gave it, and no
/// kill of either kind. The lease has no `memory.max` the agent knows of, so js-contain is
/// given none.
pub(super) fn end_of(
    ended: Result<Ended, String>,
    cgroup: &LeaseCgroup,
    backstop: Option<u64>,
) -> (Exit, bool) {
    let oom = match cgroup.oom_outcome(None, backstop) {
        Ok(oom) => oom,
        Err(why) => {
            tracing::warn!(
                lease = %cgroup.dir().display(),
                "the memory events of the lease cannot be read, so its end is reported as crun gave it, never as an OOM kill: {why}"
            );
            None
        }
    };
    let host_memory = matches!(oom, Some(OomOutcome::BusyNode(_)));
    (exit_of(ended, oom.as_ref()), host_memory)
}

/// What the lease's `cgroup` counted, read once its processes have exited and before the group
/// is removed: `memory.peak` and `usage_usec` of `cpu.stat`, read by js-contain. `None` when
/// either is not readable (cgroup version 1, a kernel without `memory.peak`, a group that is
/// gone): an unknown is never a zero. With them, the throttle counts of `cpu.stat`
/// (`nr_periods`, `nr_throttled`) when both are there, the `some` total of `cpu.pressure`
/// and `memory.swap.peak` when each is; `None` for each otherwise. A lease of this agent has no
/// `cpu.max`, so its counts are 0 periods, 0 throttled, and no `memory.max`, so its peak is what
/// the job used, never one held at its booking.
pub(super) fn usage_of(cgroup: &LeaseCgroup) -> Option<JobUsage> {
    let counted = NumaSample::default().finish(cgroup.dir());
    let cpu_throttle = counted.cpu_periods.zip(counted.cpu_throttled_periods).map(
        |(periods, throttled_periods)| CpuThrottle {
            periods,
            throttled_periods,
        },
    );
    Some(JobUsage {
        peak_memory_bytes: counted.memory_peak_bytes?,
        cpu_usage_usec: counted.cpu_usage_micros?,
        cpu_throttle,
        cpu_pressure_some_usec: counted.cpu_pressure_some_micros,
        cpu_peak: None,
        peak_swap_bytes: counted.memory_swap_peak_bytes,
    })
}

/// The exit, the tail and whether its host's memory killed it ([`end_of`]) that a run's end
/// becomes: `ended` as js-contain read it, `captured` what the run wrote, and the lease's
/// `cgroup` and `backstop` for the OOM account.
pub(super) fn concluded(
    ended: Result<Ended, String>,
    captured: &Captured,
    (cgroup, backstop): (&LeaseCgroup, Option<u64>),
) -> (Exit, LogTail, bool) {
    let tail = log_tail_of(captured, not_run_words(&ended));
    let (exit, host_memory) = end_of(ended, cgroup, backstop);
    (exit, tail, host_memory)
}

/// The words `crun` or the init gave for a container that did not run to an exit.
pub(super) fn not_run_words(ended: &Result<Ended, String>) -> Option<&str> {
    match ended {
        Ok(Ended::NotRun(words)) | Err(words) => Some(words),
        Ok(Ended::Exited(_)) => None,
    }
}

/// The tail of what a run wrote, as the result carries it: each stream at most
/// [`MAX_LOG_STREAM_LEN`](js_agent_wire::limits::MAX_LOG_STREAM_LEN) bytes of UTF-8 (invalid bytes replaced, the cut at a character),
/// `truncated` when the job wrote more than a tail holds. A ring that dropped older bytes
/// may begin inside a character: its first bytes are skipped. `report`, the words of a
/// container that did not run, ends the standard error, so that they reach the result.
pub(super) fn log_tail_of(captured: &Captured, report: Option<&str>) -> LogTail {
    let (stdout, cut_out) = stream_text(&captured.stdout, &[]);
    let words: Vec<u8> = report
        .map(|words| format!("crun: {}\n", words.trim_end()).into_bytes())
        .unwrap_or_default();
    let (stderr, cut_err) = stream_text(&captured.stderr, &words);
    LogTail {
        stdout,
        stderr,
        truncated: cut_out || cut_err,
    }
}

/// One stream's text, with `after` appended to it (on a line of its own), and whether the
/// job wrote bytes that the text lacks.
fn stream_text(stream: &StreamTail, after: &[u8]) -> (String, bool) {
    let dropped = stream.total > u64::try_from(stream.bytes.len()).unwrap_or(u64::MAX);
    let mut bytes = stream.bytes.clone();
    if !after.is_empty() && !bytes.is_empty() && bytes.last() != Some(&b'\n') {
        bytes.push(b'\n');
    }
    bytes.extend_from_slice(after);
    let (text, cut) = text_of(&bytes, dropped);
    (text, dropped || cut)
}
