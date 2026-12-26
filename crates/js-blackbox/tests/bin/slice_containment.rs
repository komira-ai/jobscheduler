//! The driver of the slice test of the released js-agent: the program the Buck2 target
//! `//crates/js-blackbox:slice_containment` (a buildrules `blackbox_test` with `vm_image`) runs as
//! the root user of a VM's guest of its own, once the blackbox runner has put the js-agent `.deb`
//! (and the `uidmap` its crun runtime needs) onto the guest's root. The runner calls it with one
//! argument, the root the packages were put onto (`/`); the test is its exit status.
//!
//! The contract: swap is the jobs' margin. The jobs of one class that touch more memory than the
//! guest has stay inside `jobscheduler.slice`, which the package's drop-in gives no memory limit;
//! their pages go to zswap and, past what zswap keeps, to the swap file (the agent turns the
//! leases' zswap writeback on), and the kernel ends none of them, while a unit outside the slice
//! with `MemoryMin=` keeps its memory resident and intact; the agent keeps running and reports
//! each job as the stop the test sent.
//!
//! The driver installs the package as a host has it (guest/system.rs), makes a swap file of
//! `js_blackbox::SWAP_BYTES` on the guest's writable disk and turns it and zswap on as a farm host
//! has them, and starts, outside the slice, a stand-in neighbour (`systemd-run` with `MemoryMin=`,
//! this program's `hold` mode) that fills a block of memory with a pattern and holds it. It builds
//! the jobs' image from its own program (guest/image.rs) and serves it from a registry on the
//! guest's loopback, starts the package's own unit pointed at a stand-in in the job service's
//! place (guest/standin.rs), and has the stand-in start `js_blackbox::JOBS` jobs of one class, each
//! booking `BOOKED_BYTES` and touching `TOUCHED_BYTES` (this program's `hog` mode), together more
//! than the guest's memory. While they run it reads the slice's and the neighbour's memory
//! throughout. Once the jobs hold all they touched, it stops them, lets the neighbour go (which
//! checks every page of its block), and judges what it read (`js_blackbox::swap_margin_problems`).
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target because buildrules compiles every test
//! target with libtest's harness, whose `main` would take the root for a test name filter. It is
//! not shipped, and nothing but the runner, the jobs and the neighbour calls it: any other command
//! line is refused.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "guest/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[path = "guest/image.rs"]
mod image;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the stand-in's module; this driver binds no fixture, so it sets no mark"
)]
#[path = "guest/standin.rs"]
mod standin;
#[cfg(target_os = "linux")]
#[path = "guest/system.rs"]
mod system;

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-blackbox-slice-containment: usage: js-blackbox-slice-containment ROOT (an absolute path); the test is the Buck2 target //crates/js-blackbox:slice_containment, run with `buck2 test` on the build farm in a VM";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [mode, bytes] if mode == "hog" => hog(bytes),
        [mode, bytes, dir] if mode == "hold" => hold(bytes, std::path::Path::new(dir)),
        [root] if root.starts_with('/') => drive(std::path::Path::new(root)),
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

/// The size of a page the modes touch memory by.
const PAGE: usize = 4096;

/// A job: touches every page of `bytes` and holds them until it is stopped. Of each round of
/// `js_blackbox::PAGES_IN_A_ROUND` pages, `js_blackbox::RANDOM_PAGES` are filled with bytes of a
/// xorshift generator, which no compressor shrinks, so zswap cannot keep them and they leave
/// memory only for the swap file; the others hold a pattern that compresses, which zswap keeps.
fn hog(bytes: &str) -> ExitCode {
    let Ok(len) = bytes.parse::<usize>() else {
        eprintln!("{NOT_THE_RUNNER}");
        return ExitCode::from(2);
    };
    let mut block = vec![0_u8; len];
    let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
    for (at, page) in block.chunks_mut(PAGE).enumerate() {
        if at % js_blackbox::PAGES_IN_A_ROUND < js_blackbox::RANDOM_PAGES {
            for word in page.chunks_mut(8) {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                word.copy_from_slice(&state.to_le_bytes()[..word.len()]);
            }
        } else {
            for (n, byte) in page.iter_mut().enumerate() {
                *byte = ((at + n / 64) % 251) as u8 + 1;
            }
        }
    }
    println!("hog: touched {len} bytes");
    loop {
        std::thread::park();
        std::hint::black_box(&block);
    }
}

/// The neighbour outside the slice: fills `bytes` with a pattern of each page's index, writes
/// `held` in `dir` when it holds them all, waits on the FIFO `release` in `dir`, then checks every
/// byte and writes its verdict (`js_blackbox::INTACT`, or the first page that changed) to
/// `verdict` in `dir`; it ends 0 only when the block is intact.
fn hold(bytes: &str, dir: &std::path::Path) -> ExitCode {
    let Ok(len) = bytes.parse::<usize>() else {
        eprintln!("{NOT_THE_RUNNER}");
        return ExitCode::from(2);
    };
    let pattern = |at: usize| (at % 253) as u8 + 1;
    let mut block = vec![0_u8; len];
    for (at, page) in block.chunks_mut(PAGE).enumerate() {
        page.fill(pattern(at));
    }
    if let Err(e) = std::fs::write(dir.join("held"), len.to_string()) {
        eprintln!("hold: write held: {e}");
        return ExitCode::FAILURE;
    }
    // Opening the FIFO to read blocks until the driver opens it to write.
    if let Err(e) = std::fs::read(dir.join("release")) {
        eprintln!("hold: read release: {e}");
        return ExitCode::FAILURE;
    }
    let changed = std::hint::black_box(&block)
        .chunks(PAGE)
        .enumerate()
        .find(|(at, page)| page.iter().any(|b| *b != pattern(*at)))
        .map(|(at, _)| at);
    let verdict = changed.map_or_else(
        || js_blackbox::INTACT.to_owned(),
        |at| format!("page {at} changed"),
    );
    if let Err(e) = std::fs::write(dir.join("verdict"), &verdict) {
        eprintln!("hold: write verdict: {e}");
        return ExitCode::FAILURE;
    }
    if changed.is_some() {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    }
}

#[cfg(not(target_os = "linux"))]
fn drive(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-blackbox-slice-containment: the test runs in a Linux guest only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    match run(root) {
        Ok(seen) => {
            let problems = js_blackbox::swap_margin_problems(&seen);
            println!("slice-containment: read {seen:#?}");
            if problems.is_empty() {
                println!("slice-containment: passed");
                return ExitCode::SUCCESS;
            }
            for problem in &problems {
                eprintln!("slice-containment: FAILED: {problem}");
            }
        }
        Err(why) => eprintln!("slice-containment: FAILED: {why}"),
    }
    eprintln!(
        "slice-containment: the agent's journal:\n{}",
        system::journal(system::UNIT)
    );
    ExitCode::FAILURE
}

/// The neighbour's unit, outside the slice.
#[cfg(target_os = "linux")]
const NEIGHBOUR_UNIT: &str = "js-blackbox-neighbour.service";

/// Its cgroup.
#[cfg(target_os = "linux")]
const NEIGHBOUR_GROUP: &str = "/system.slice/js-blackbox-neighbour.service";

/// The neighbour's directory: `held`, `release` and `verdict`.
#[cfg(target_os = "linux")]
const NEIGHBOUR_DIR: &str = "/run/js-blackbox/neighbour";

/// The registry namespace the jobs' image is served under, and the agent allows.
#[cfg(target_os = "linux")]
const REPOSITORY: &str = "blackbox/hog";

/// How often the slice's and the neighbour's memory is read while the jobs run.
#[cfg(target_os = "linux")]
const SAMPLE_EVERY: std::time::Duration = std::time::Duration::from_millis(100);

/// How long the neighbour has to fill its block, and to check it once let go.
#[cfg(target_os = "linux")]
const NEIGHBOUR_WITHIN: std::time::Duration = std::time::Duration::from_secs(120);

/// How long the jobs have to hold all they touch: pulling the image, starting the containers,
/// touching their memory while the kernel moves it to zswap and the swap file.
#[cfg(target_os = "linux")]
const TOUCHED_WITHIN: std::time::Duration = std::time::Duration::from_secs(1200);

/// How many more reads of the slice's memory the jobs are left running for once they hold all
/// they touched, so the kernel goes on pressing their memory while every job is whole.
#[cfg(target_os = "linux")]
const HELD_FOR_SAMPLES: u32 = 100;

/// How long the stopped jobs have to end.
#[cfg(target_os = "linux")]
const STOPS_WITHIN: std::time::Duration = std::time::Duration::from_secs(300);

/// How many heartbeats after the last result show the agent kept running.
#[cfg(target_os = "linux")]
const BEATS_AFTER: u32 = 3;

/// zswap's parameters, as a farm host's swap package sets them (but the compressor: the guest's
/// kernel has lzo, its default, and no lz4).
#[cfg(target_os = "linux")]
const ZSWAP: [(&str, &str); 3] = [
    ("/sys/module/zswap/parameters/enabled", "Y"),
    ("/sys/module/zswap/parameters/shrinker_enabled", "Y"),
    ("/sys/module/zswap/parameters/max_pool_percent", "10"),
];

/// What the reader of the memory saw, the most of each.
#[cfg(target_os = "linux")]
#[derive(Default)]
struct Peaks {
    /// Reads of the slice's memory.
    samples: std::sync::atomic::AtomicU32,
    /// The slice's `zswapped`.
    zswapped: std::sync::atomic::AtomicU64,
    /// The slice's `memory.swap.current` less its `zswapped`.
    swap_file: std::sync::atomic::AtomicU64,
    /// The slice's `anon` and `memory.swap.current` less its `swapcached`: all the memory its
    /// processes hold, wherever it is.
    held: std::sync::atomic::AtomicU64,
    /// The neighbour's `memory.swap.current`.
    neighbour_swap: std::sync::atomic::AtomicU64,
}

/// One read of a cgroup's memory: its `memory.stat` and `memory.swap.current`.
#[cfg(target_os = "linux")]
fn memory_of(group: &str) -> Option<(std::collections::BTreeMap<String, u64>, u64)> {
    let stat = js_blackbox::memory_events(&system::cgroup_file(group, "memory.stat").ok()?);
    let swap = system::cgroup_file(group, "memory.swap.current")
        .ok()?
        .trim()
        .parse()
        .ok()?;
    Some((stat, swap))
}

/// Reads the slice's and the neighbour's memory into `peaks`.
#[cfg(target_os = "linux")]
fn sample(peaks: &Peaks) {
    use std::sync::atomic::Ordering;
    if let Some((stat, swap)) = memory_of(js_blackbox::SLICE) {
        let get = |name: &str| stat.get(name).copied().unwrap_or_default();
        let zswapped = get("zswapped");
        peaks.zswapped.fetch_max(zswapped, Ordering::Relaxed);
        peaks
            .swap_file
            .fetch_max(swap.saturating_sub(zswapped), Ordering::Relaxed);
        let held = (get("anon") + swap).saturating_sub(get("swapcached"));
        peaks.held.fetch_max(held, Ordering::Relaxed);
        peaks.samples.fetch_add(1, Ordering::Relaxed);
    }
    if let Some((_, swap)) = memory_of(NEIGHBOUR_GROUP) {
        peaks.neighbour_swap.fetch_max(swap, Ordering::Relaxed);
    }
}

/// The writable file system with the most free space (an ext4 or XFS mount read-write, from
/// `/proc/self/mountinfo`): the guest's root is an overlay, which cannot hold a swap file, over
/// such a disk.
#[cfg(target_os = "linux")]
fn writable_disk() -> Result<(String, u64), String> {
    let text = std::fs::read_to_string("/proc/self/mountinfo")
        .map_err(|e| format!("read /proc/self/mountinfo: {e}"))?;
    let mut best: Option<(String, u64)> = None;
    for line in text.lines() {
        let Some((mount, fs)) = line.split_once(" - ") else {
            continue;
        };
        let mount: Vec<&str> = mount.split(' ').collect();
        let (Some(at), Some(options), Some(kind)) =
            (mount.get(4), mount.get(5), fs.split(' ').next())
        else {
            continue;
        };
        if !matches!(kind, "ext4" | "xfs") || !options.split(',').any(|o| o == "rw") {
            continue;
        }
        let at = at.replace("\\040", " ");
        let Ok(stat) = nix::sys::statvfs::statvfs(at.as_str()) else {
            continue;
        };
        let free = stat.blocks_available() * stat.fragment_size();
        if best.as_ref().is_none_or(|(_, most)| free > *most) {
            best = Some((at, free));
        }
    }
    best.ok_or_else(|| format!("no ext4 or XFS file system is mounted read-write: {text}"))
}

/// Makes a swap file of `js_blackbox::SWAP_BYTES` on the guest's writable disk, turns it on, and
/// turns zswap on with a farm host's parameters ([`ZSWAP`]).
#[cfg(target_os = "linux")]
fn swap_on() -> Result<(), String> {
    use std::os::unix::fs::OpenOptionsExt as _;
    let (disk, free) = writable_disk()?;
    let want = js_blackbox::SWAP_BYTES;
    if free < want + (256 << 20) {
        return Err(format!(
            "{disk}, the guest's writable disk with the most room, has {free} bytes free: too few for a swap file of {want} bytes and 256 MiB beside it"
        ));
    }
    let file = format!("{}/js-blackbox.swap", disk.trim_end_matches('/'));
    let swap = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&file)
        .map_err(|e| format!("make {file}: {e}"))?;
    let len = i64::try_from(want).map_err(|e| format!("{want}: {e}"))?;
    nix::fcntl::posix_fallocate(&swap, 0, len).map_err(|e| format!("allocate {file}: {e}"))?;
    drop(swap);
    system::run("mkswap", &[&file])?;
    system::run("swapon", &[&file])?;
    for (parameter, value) in ZSWAP {
        std::fs::write(parameter, value)
            .map_err(|e| format!("write {value} to {parameter}: {e}"))?;
    }
    Ok(())
}

/// The run: everything read, for the judge.
#[cfg(target_os = "linux")]
fn run(root: &std::path::Path) -> Result<js_blackbox::SwapMargin, String> {
    use js_blackbox::{
        ACTIONS, BOOKED_BYTES, JOBS, NEIGHBOUR_BYTES, NEIGHBOUR_MIN_BYTES, Neighbour, SLICE, Seen,
        SwapMargin, TOUCHED_BYTES, memory_events,
    };
    use serde_json::json;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    system::install(root)?;
    // The driver is the one process here the test cannot lose: a kill of it is no verdict.
    std::fs::write("/proc/self/oom_score_adj", "-1000")
        .map_err(|e| format!("write /proc/self/oom_score_adj: {e}"))?;
    swap_on()?;

    // The neighbour, outside the slice, holding its block before any job starts. The kernel
    // protects a cgroup's memory no further than its parent's, so its slice keeps as much.
    let min = format!("MemoryMin={NEIGHBOUR_MIN_BYTES}");
    system::run(
        "systemctl",
        &["set-property", "--runtime", "system.slice", &min],
    )?;
    std::fs::create_dir_all(NEIGHBOUR_DIR).map_err(|e| format!("make {NEIGHBOUR_DIR}: {e}"))?;
    let dir = std::path::Path::new(NEIGHBOUR_DIR);
    nix::unistd::mkfifo(&dir.join("release"), nix::sys::stat::Mode::S_IRWXU)
        .map_err(|e| format!("mkfifo {NEIGHBOUR_DIR}/release: {e}"))?;
    let exe = std::env::current_exe().map_err(|e| format!("this program's path: {e}"))?;
    let exe = exe.to_string_lossy();
    let held = NEIGHBOUR_BYTES.to_string();
    system::run(
        "systemd-run",
        &[
            "--unit",
            NEIGHBOUR_UNIT,
            "--property=Type=exec",
            "--property=RemainAfterExit=yes",
            &format!("--property={min}"),
            &exe,
            "hold",
            &held,
            NEIGHBOUR_DIR,
        ],
    )?;
    agent::wait("the neighbour's block", NEIGHBOUR_WITHIN, &mut || {
        if dir.join("held").exists() {
            Seen::Yes
        } else {
            Seen::No(format!("{:?}", system::show(NEIGHBOUR_UNIT, &["SubState"])))
        }
    })?;

    // The jobs' image, on a registry on the guest's loopback.
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|e| format!("the registry's runtime: {e}"))?;
    let registry = runtime.block_on(js_testkit::oci_registry::Fixture::start_plain());
    let (layer, diff_id) = image::layer()?;
    let config = json!({
        "architecture": "amd64",
        "os": "linux",
        "config": {},
        "rootfs": {"type": "layers", "diff_ids": [diff_id]},
    })
    .to_string();
    let artifact = js_testkit::oci_registry::Artifact::image(vec![layer], &config);
    registry.publish(&artifact);
    let at = format!("127.0.0.1:{}", registry.port);

    let standin = standin::Standin::start()?;
    agent::start(
        &standin,
        &[format!("--image-allow-loopback={at}/{REPOSITORY}")],
    )?;
    agent::hello(&standin)?;

    // The slice's limit and the leases' writeback, which the agent wrote at its start; what the
    // slice had counted before the jobs; and the kernel's log from here on.
    let slice_max = system::cgroup_file(SLICE, "memory.max")?;
    let writeback = system::cgroup_file(ACTIONS, "memory.zswap.writeback")?;
    let events_before = memory_events(&system::cgroup_file(SLICE, "memory.events")?);
    let mut kmsg = kmsg_at_end()?;

    let stop = Arc::new(AtomicBool::new(false));
    let peaks = Arc::new(Peaks::default());
    // The reader of the memory also reads the kernel's log as it goes, so an OOM kill's record is
    // read before the log's ring can wrap past it.
    let sampler = {
        let (stop, peaks) = (Arc::clone(&stop), Arc::clone(&peaks));
        std::thread::spawn(move || {
            let mut kills = Vec::new();
            while !stop.load(Ordering::Relaxed) {
                kills.extend(read_kills(&mut kmsg));
                sample(&peaks);
                std::thread::sleep(SAMPLE_EVERY);
            }
            (kmsg, kills)
        })
    };

    let jobs: Vec<String> = (1..=JOBS).map(|n| format!("hog-{n}")).collect();
    for job in &jobs {
        standin.queue(json!({
            "type": "job_start",
            "job_id": job,
            "allocation_id": format!("{job}-a"),
            "image": format!("{at}/{REPOSITORY}@{}", artifact.digest),
            "command": [image::HOG, "hog", TOUCHED_BYTES.to_string()],
            "booked": {"cpu_millis": 250, "memory_bytes": BOOKED_BYTES},
            "wall_ms": 1_800_000,
        }));
    }

    // Every job holds what it touched, wherever the kernel put it; then the jobs are left running
    // while the memory is read [`HELD_FOR_SAMPLES`] more times.
    let all = u64::try_from(JOBS).unwrap_or(u64::MAX) * TOUCHED_BYTES;
    let mut problems = Vec::new();
    let mut held_at = None;
    if let Err(why) = agent::wait(
        &format!("the jobs holding the {all} bytes they touch"),
        TOUCHED_WITHIN,
        &mut || {
            let held = peaks.held.load(Ordering::Relaxed);
            let samples = peaks.samples.load(Ordering::Relaxed);
            let ended = standin.heard().results.len();
            match held_at {
                _ if ended > 0 => Seen::Yes,
                Some(from) if samples >= from + HELD_FOR_SAMPLES => Seen::Yes,
                Some(_) => Seen::No(format!("{held} bytes held")),
                None if held >= all => {
                    held_at = Some(samples);
                    Seen::No(format!("{held} bytes held"))
                }
                None => Seen::No(format!(
                    "{held} bytes held; job states {:?}",
                    standin.heard().states
                )),
            }
        },
    ) {
        problems.push(why);
    }
    for job in &jobs {
        standin.queue(json!({"type": "job_stop", "job_id": job}));
    }
    if let Err(why) = agent::wait("every job's result", STOPS_WITHIN, &mut || {
        let heard = standin.heard();
        match heard.results.len() {
            n if n >= JOBS => Seen::Yes,
            n => Seen::No(format!("{n} results; job states {:?}", heard.states)),
        }
    }) {
        problems.push(why);
    }
    stop.store(true, Ordering::Relaxed);
    let (mut kmsg, mut kills) = sampler
        .join()
        .map_err(|_| "the reader of the memory panicked".to_owned())?;
    if let Err(why) = agent::wait(
        "the agent's heartbeats after the last result",
        NEIGHBOUR_WITHIN,
        &mut || match standin.heard().beats_after_result {
            n if n >= BEATS_AFTER => Seen::Yes,
            n => Seen::No(format!("{n} heartbeats")),
        },
    ) {
        problems.push(why);
    }

    // What the slice and the kernel say.
    let events_after = memory_events(&system::cgroup_file(SLICE, "memory.events")?);
    let grew = |name: &str| {
        let get = |events: &std::collections::BTreeMap<String, u64>| {
            events.get(name).copied().unwrap_or_default()
        };
        get(&events_after).saturating_sub(get(&events_before))
    };
    kills.extend(read_kills(&mut kmsg));

    // The neighbour, read while it holds its block, then let go. A neighbour that was killed has
    // no cgroup and no reader on its FIFO: that is said, and the judge reads its end from its
    // unit.
    let neighbour_events = match system::cgroup_file(NEIGHBOUR_GROUP, "memory.events") {
        Ok(text) => memory_events(&text),
        Err(why) => {
            problems.push(why);
            std::collections::BTreeMap::new()
        }
    };
    if let Err(why) = release(&dir.join("release")) {
        problems.push(why);
    }
    let mut props = std::collections::BTreeMap::new();
    if let Err(why) =
        agent::wait(
            "the neighbour's end",
            NEIGHBOUR_WITHIN,
            &mut || match system::show(NEIGHBOUR_UNIT, &["SubState", "ExecMainStatus", "NRestarts"])
            {
                Ok(seen)
                    if matches!(
                        seen.get("SubState").map(String::as_str),
                        Some("exited" | "failed")
                    ) =>
                {
                    props = seen;
                    Seen::Yes
                }
                other => Seen::No(format!("{other:?}")),
            },
        )
    {
        problems.push(why);
    }
    let agent_props = system::show(system::UNIT, &["ActiveState", "NRestarts"])?;
    let heard = standin.heard();
    let flag = |value: &serde_json::Value| value.as_bool().unwrap_or(false);
    let seen = SwapMargin {
        slice_max,
        writeback,
        samples: peaks.samples.load(Ordering::Relaxed),
        zswapped_peak: peaks.zswapped.load(Ordering::Relaxed),
        swap_file_peak: peaks.swap_file.load(Ordering::Relaxed),
        slice_ooms: grew("oom"),
        slice_oom_kills: grew("oom_kill"),
        kills,
        ends: heard
            .results
            .iter()
            .map(|(job, result)| js_blackbox::JobEnd {
                job_id: job.clone(),
                outcome: result["outcome"].as_str().unwrap_or_default().to_owned(),
                exit_code: result["exit_code"].as_i64(),
                host_memory: flag(&result["host_memory"]),
            })
            .collect(),
        started: JOBS,
        missed: problems,
        beats_after: heard.beats_after_result,
        agent_state: agent_props.get("ActiveState").cloned().unwrap_or_default(),
        agent_restarts: number(agent_props.get("NRestarts")),
        neighbour: Neighbour {
            status: props
                .get("ExecMainStatus")
                .and_then(|status| status.parse().ok()),
            verdict: std::fs::read_to_string(dir.join("verdict")).unwrap_or_default(),
            oom_kills: neighbour_events
                .get("oom_kill")
                .copied()
                .unwrap_or_default(),
            restarts: number(props.get("NRestarts")),
            swap_peak: peaks.neighbour_swap.load(Ordering::Relaxed),
        },
    };
    drop(heard);
    Ok(seen)
}

/// A property's number, 0 for one that is missing or not a number.
#[cfg(target_os = "linux")]
fn number(value: Option<&String>) -> u64 {
    value.and_then(|v| v.parse().ok()).unwrap_or_default()
}

/// Lets the neighbour go: opens its FIFO to write, which ends the neighbour's wait to read, and
/// closes it. Opened without blocking, so a neighbour that is gone (no reader) is an error, not a
/// wait.
#[cfg(target_os = "linux")]
fn release(fifo: &std::path::Path) -> Result<(), String> {
    use std::os::unix::fs::OpenOptionsExt as _;
    std::fs::OpenOptions::new()
        .write(true)
        .custom_flags(nix::libc::O_NONBLOCK)
        .open(fifo)
        .map(drop)
        .map_err(|e| format!("open {} to let the neighbour go: {e}", fifo.display()))
}
/// The kernel's log, opened to read from its end: what it logs from now on.
#[cfg(target_os = "linux")]
fn kmsg_at_end() -> Result<std::fs::File, String> {
    use std::io::{Seek as _, SeekFrom};
    use std::os::unix::fs::OpenOptionsExt as _;
    let mut kmsg = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(nix::libc::O_NONBLOCK)
        .open("/dev/kmsg")
        .map_err(|e| format!("open /dev/kmsg: {e}"))?;
    kmsg.seek(SeekFrom::End(0))
        .map_err(|e| format!("seek /dev/kmsg: {e}"))?;
    Ok(kmsg)
}

/// Every OOM kill the kernel logged since `kmsg` was opened: one record a read, until none is
/// left. A record overwritten before it was read (`EPIPE`) is skipped.
#[cfg(target_os = "linux")]
fn read_kills(kmsg: &mut std::fs::File) -> Vec<js_blackbox::OomKill> {
    use std::io::Read as _;
    let mut kills = Vec::new();
    let mut record = vec![0_u8; 8192];
    loop {
        match kmsg.read(&mut record) {
            Ok(0) => break,
            Ok(len) => {
                if let Some(kill) = js_blackbox::oom_kill(&String::from_utf8_lossy(&record[..len]))
                {
                    kills.push(kill);
                }
            }
            Err(e) if e.raw_os_error() == Some(nix::libc::EPIPE) => {}
            Err(_) => break,
        }
    }
    kills
}
