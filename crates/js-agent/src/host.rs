//! The hello a host sends: what was detected, lowered by the operator's flags.

use std::collections::BTreeMap;
use std::path::Path;

use js_agent_wire::limits::{MAX_DISK_BYTES, XCODE_CAPABILITY};
use js_agent_wire::{
    EGRESS_CAPABILITY, EGRESS_PORTS_CAPABILITY, Hello, Phase, ProtocolRange, WireShape,
};

use js_agent_wire::{
    DISPATCH_CAPABILITY, HOST_JOBS_CAPABILITY, LOAD_ADMISSION_CAPABILITY, PER_JOB_CAPABILITY,
    SILENCE_BOUND_CAPABILITY, START_FENCE_CAPABILITY,
};
use js_caps::{
    DETECTED_KEYS, DISK_GIB, MEMORY_CAP_BYTES, OS_VERSION, REPORT_ONLY_KEYS, VM_MOUNTS,
    is_mount_provider_key,
};
use js_types::normalise_arch;

use crate::bundle::{BundleHost, Settings, hello_capabilities, report, reserve_bytes};
use crate::cli::{Cli, resolve_host_id};
use crate::disk::{ImageReserve, image_budget_bytes, image_reserve_bytes};
use crate::facts::{
    self, CommandRunner, FileReader, GIB, MetalDevices, Platform, detect, free_bytes, host_id,
    machine_id,
};
use crate::identity;
use crate::os_version;
use crate::vm::VM_IMAGE_CAPABILITY;

/// The hello, and what the operator should be told about how it was made. It is the host's hello
/// as prepared by [`offer`], not a `js_elastic` offer (a cloud catalog entry for a machine type).
#[derive(Debug)]
pub struct PreparedHello {
    /// The hello to send.
    pub hello: Hello,
    /// Warnings, such as a failed GPU probe.
    pub warnings: Vec<String>,
    /// The Xcodes the hello's `xcode` capability was made from (the ready ones, ascending by
    /// build, each with its app's real path; empty off a Mac), which the native runtime runs
    /// jobs with.
    pub xcodes: Vec<crate::xcode::Xcode>,
}

/// The value of a flag that only lowers: the detected amount when the flag is absent, the
/// flag's when it is not above it, otherwise an error naming the flag.
fn capped(flag: &str, wanted: Option<u64>, detected: u64) -> Result<u64, String> {
    match wanted {
        None => Ok(detected),
        Some(n) if n <= detected => Ok(n),
        Some(n) => Err(format!(
            "{flag}: {n} is above the {detected} detected; a flag only lowers what the host has"
        )),
    }
}

/// The GPU class to report: the operator's name for it, or the detected one.
fn class(
    given: Option<String>,
    count: u64,
    detected: Option<String>,
) -> Result<Option<String>, String> {
    match (count > 0, given) {
        (false, Some(_)) => Err("--gpu-class: the host offers no GPU to name".to_owned()),
        (false, None) => Ok(None),
        (true, given) => Ok(given.or(detected)),
    }
}

/// The capabilities to report: the operator's, and `os` and `arch` as detected, the
/// architecture in the one spelling (`arm64`, never `aarch64`). The keys of the host
/// contract and the network ceiling (`egress`, `egress-ports`) are detected too and cannot be
/// given, nor can `mount-provider.<name>` (a host reports the providers its `--mount-provider`
/// flags name), a key under `sim.` (a Mac reports the simulator runtimes its Xcodes list) or
/// `vm.image` (a Linux host reports the guest image its VM store holds, like `vm.slots`) or
/// `vm-mounts` (a Linux host reports it when its VM backend is on).
fn capabilities(
    platform: &Platform,
    given: &[(String, String)],
) -> Result<BTreeMap<String, String>, String> {
    let clash = given.iter().map(|(key, _)| key.as_str()).find(|key| {
        matches!(
            *key,
            "os" | "arch"
                | PER_JOB_CAPABILITY
                | HOST_JOBS_CAPABILITY
                | START_FENCE_CAPABILITY
                | SILENCE_BOUND_CAPABILITY
                | DISPATCH_CAPABILITY
                | LOAD_ADMISSION_CAPABILITY
                | EGRESS_CAPABILITY
                | EGRESS_PORTS_CAPABILITY
                | VM_IMAGE_CAPABILITY
                | VM_MOUNTS
        ) || DETECTED_KEYS.contains(key)
            || key.starts_with(crate::xcode::sim::SIM_PREFIX)
            || is_mount_provider_key(key)
            || REPORT_ONLY_KEYS.contains(key)
    });
    match clash {
        Some(key) => Err(format!("--capability: {key} is detected and cannot be set")),
        None => Ok(given
            .iter()
            .cloned()
            .chain([
                ("os".to_owned(), platform.os.clone()),
                ("arch".to_owned(), normalise_arch(&platform.arch).to_owned()),
            ])
            .collect()),
    }
}

/// The bytes of the work volume to offer, as [`disk`] and the gauge ([`crate::disk`]) say
/// them: the free space of `root` less `kept_back` less the low-water mark.
///
/// # Errors
///
/// `df` cannot be run or printed no free space.
pub(crate) fn offered_on(
    runner: &dyn CommandRunner,
    root: &Path,
    kept_back: u64,
    low_water_gib: Option<u64>,
) -> Result<u64, String> {
    free_bytes(runner, root)
        .map(|free| offered_disk_bytes(free.saturating_sub(kept_back), low_water_gib))
}

/// The bytes of disk to offer: `free` minus the low-water mark of `low_water_gib` GiB,
/// at least 0 and at most what the wire takes.
pub fn offered_disk_bytes(free: u64, low_water_gib: Option<u64>) -> u64 {
    let low_water = low_water_gib.unwrap_or(0).saturating_mul(GIB);
    free.saturating_sub(low_water).min(MAX_DISK_BYTES)
}

/// What the image budget leaves out of the disk offered, with a warning when the image
/// store cannot be read ([`image_reserve_bytes`]): none without `--image-budget-gib` (a
/// value of 0 leaves nothing out here; the runtime's flags refuse it) or without
/// `--scratch-root`.
fn image_reserve(cli: &Cli) -> Option<(u64, Option<String>)> {
    let budget = image_budget_bytes(cli.os.image_budget_gib()).ok().flatten();
    let root = cli.scratch_root.as_deref()?;
    ImageReserve::of(budget, root)
        .as_ref()
        .map(image_reserve_bytes)
}

/// What the work volume offers: the volume that holds `--scratch-root`, where every run
/// gets its directory. The bytes are its free space minus the part of the bundle store's
/// budget the store has not used and the part of the image budget the image store does not
/// hold (`kept_back`, 0 without either) minus `--scratch-low-water-gib`; they
/// are the shape's `disk_bytes`, and the capability `disk-gib` says them in GiB, so there
/// are never two numbers. Without the flag there is no work volume to speak of and nothing
/// is offered or reported. A volume that cannot be read is a warning, and nothing is
/// offered or reported, so a job that needs disk is not placed on a guess. It is read when
/// the hello is made; [`crate::disk`] reads it again.
fn disk(
    cli: &Cli,
    runner: &dyn CommandRunner,
    kept_back: u64,
) -> (u64, Option<(String, String)>, Option<String>) {
    let Some(root) = &cli.scratch_root else {
        return (0, None, None);
    };
    match offered_on(runner, root, kept_back, cli.scratch_low_water_gib) {
        Ok(offered) => {
            let gib = (DISK_GIB.to_owned(), (offered / GIB).to_string());
            (offered, Some(gib), None)
        }
        Err(why) => (
            0,
            None,
            Some(format!(
                "--scratch-root: cannot read the free disk ({why}); disk-gib is not reported"
            )),
        ),
    }
}

/// The memory cap of the jobs together: the lowest `memory.max` of the cgroup the agent runs in
/// and of each cgroup above it (the js-agent package gives `jobscheduler.slice`
/// `MemoryMax=85%`), which the kernel holds the agent and every job it starts to, as
/// [`MEMORY_CAP_BYTES`] in bytes. None on a Mac, whose agent reads no cgroup, and none when the
/// path has no such limit (`max`, an absent or unreadable file, cgroup v1).
fn memory_cap(platform: &Platform, files: &dyn FileReader) -> Option<(String, String)> {
    let cap = match platform.is_macos() {
        true => None,
        false => crate::container::memory_bytes(files),
    };
    cap.map(|cap| (MEMORY_CAP_BYTES.to_owned(), cap.to_string()))
}

/// The id to register under.
fn id(
    cli: &Cli,
    platform: &Platform,
    runner: &dyn CommandRunner,
    files: &dyn FileReader,
) -> Result<String, String> {
    let euid = rustix::process::geteuid().as_raw();
    match resolve_host_id(cli, euid, &|path| files.facts(path)).map_err(|why| why.to_string())? {
        Some(id) => Ok(id),
        None => machine_id(platform, runner, files)
            .map(|machine| host_id(&machine))
            .map_err(|why| format!("cannot read the machine id ({why}); pass --host-id")),
    }
}

/// The bundle store a hello speaks for: its settings, and the host that reads it.
#[derive(Clone, Copy)]
pub struct StoreView<'a> {
    /// The checked flags.
    pub settings: &'a Settings,
    /// The machine, as the store sees it.
    pub host: &'a dyn BundleHost,
    /// The server takes a `bundle` capability value longer than 128 bytes (more than one
    /// digest). No server says so yet, so the agent sends one digest at most.
    pub long_values: bool,
}

/// Detects the host and applies the flags. A Mac also reports its operating system's major
/// version as `os_version` (read by the `os_version` module), the builds of the Xcodes of
/// `site` that answered the survey as `xcode` ([`crate::xcode::survey`]; none, no key), and
/// the versions of the simulator runtimes those Xcodes offer as `sim.<platform>`
/// ([`crate::xcode::sim`]; none, no key); the ready Xcodes are in [`PreparedHello::xcodes`]. A host
/// that has a bundle store (`store`) also reports `bundle-root` and `bundle` (see
/// [`crate::bundle`]), and the disk it offers (the
/// shape's `disk_bytes` and `disk-gib`) leaves out the unused part of the store's budget:
/// `floor((free - max(0, budget - used) - low_water) / GiB)`. A Linux host whose cgroup path
/// limits its memory reports the limit as `memory-cap-bytes` ([`memory_cap`]). `metal` lists a
/// Mac's Metal devices for the GPU probe ([`detect`]).
///
/// # Errors
///
/// A fact cannot be detected, a flag raises what was detected, the host id cannot be
/// made, or the signed identity of `--identity-source` cannot be read (the text names the
/// source and the URL). The text names the flag when a flag is at fault.
#[allow(clippy::too_many_arguments)] // Reason: one argument per seam of the machine, as `detect` takes them.
pub fn offer(
    cli: &Cli,
    platform: &Platform,
    runner: &dyn CommandRunner,
    files: &dyn FileReader,
    metal: MetalDevices,
    site: crate::xcode::Site<'_>,
    agent_version: &str,
    store: Option<StoreView<'_>>,
) -> Result<PreparedHello, String> {
    let detected = detect(platform, runner, files, metal)?;
    let gpus = capped("--gpus", cli.gpus, detected.gpus.count)?;
    let cpu_millis = capped("--cpu-millis", cli.cpu_millis, detected.cpu_millis)?;
    let memory_bytes = capped("--memory-bytes", cli.memory_bytes, detected.memory_bytes)?;
    let gpu_class = class(cli.gpu_class.clone(), gpus, detected.gpus.class)?;
    let mut capabilities = capabilities(platform, &cli.capabilities)?;
    let (os_version, os_version_warning) = os_version::report(platform, runner);
    capabilities.extend(os_version.map(|major| (OS_VERSION.to_owned(), major)));
    let surveyed = match platform.is_macos() {
        true => crate::xcode::survey(files, runner, site),
        false => crate::xcode::Surveyed::default(),
    };
    let (xcodes, mut xcode_warnings) = (surveyed.ready, surveyed.warnings);
    let (xcode_value, xcode_limit_warning) = crate::xcode::hello_value(&xcodes);
    xcode_warnings.extend(xcode_limit_warning);
    capabilities.extend(xcode_value.map(|builds| (XCODE_CAPABILITY.to_owned(), builds)));
    capabilities.extend(surveyed.sims);
    if cli.scratch_low_water_gib.is_some() && cli.scratch_root.is_none() {
        return Err("--scratch-low-water-gib: needs --scratch-root".to_owned());
    }
    if cli.scratch_quota && cli.scratch_root.is_none() {
        return Err("--scratch-quota: needs --scratch-root".to_owned());
    }
    let (kept_back, reserve_warning) = store
        .map(|view| reserve_bytes(view.settings, view.host))
        .unzip();
    let (images, image_warning) = image_reserve(cli).unzip();
    let kept_back = kept_back.unwrap_or_default();
    let kept_back = kept_back.saturating_add(images.unwrap_or_default());
    let (disk_bytes, advisory, disk_warning) = disk(cli, runner, kept_back);
    capabilities.extend(advisory);
    capabilities.extend(memory_cap(platform, files));
    let long_values = store.is_some_and(|view| view.long_values);
    let reported = store.map(|view| report(view.settings, view.host, view.long_values, &xcodes));
    capabilities.extend(
        reported
            .iter()
            .flat_map(|found| hello_capabilities(&found.caps, long_values)),
    );
    let host_id = id(cli, platform, runner, files)?;
    // Read once, and last of the facts: a configured source that fails stops the agent
    // here, before any hello, never sending one without the identity.
    let identity = identity::source(&cli.identity)?
        .fetch()
        .map_err(|why| why.to_string())?;
    let devices: Vec<_> = detected
        .gpus
        .devices
        .into_iter()
        .take(usize::try_from(gpus).unwrap_or(usize::MAX))
        .collect();
    let accelerator = facts::accelerator(gpu_class.as_deref(), gpus, &devices);
    Ok(PreparedHello {
        hello: Hello {
            agent_process: None,
            protocol: ProtocolRange::THIS,
            host_id,
            pool: cli.pool.clone(),
            agent_version: agent_version.to_owned(),
            swap_bytes: detected.swap_bytes,
            agent_start_secs: None,
            instance: None,
            shape: WireShape {
                cpu_millis,
                memory_bytes,
                gpus,
                disk_bytes,
                gpu_class,
                max_leases: None,
                accelerator,
            },
            capabilities,
            gpu_devices: devices,
            labels: cli.labels.iter().cloned().collect(),
            phase: Phase::Serving,
            held: Vec::new(),
            identity,
        },
        warnings: detected
            .warnings
            .into_iter()
            .chain(os_version_warning)
            .chain(xcode_warnings)
            .chain(disk_warning)
            .chain(reserve_warning.flatten())
            .chain(image_warning.flatten())
            .chain(reported.into_iter().flat_map(|found| found.warnings))
            .collect(),
        xcodes,
    })
}
