//! The driver of the slice-containment test of the released js-agent: the program the Buck2
//! target `//crates/js-blackbox:slice_containment` (a buildrules `blackbox_test` with `vm_image`)
//! runs as the root user of a VM's guest of its own, once the blackbox runner has put the
//! js-agent `.deb` (and the `uidmap` its crun runtime needs and the `xfsprogs` its scratch disk is
//! made with) onto the guest's root. The runner
//! calls it with one argument, the root the packages were put onto (`/`); the test is its exit
//! status.
//!
//! The contract: the jobs of one class that touch more memory than they booked stay inside
//! `jobscheduler.slice`, whose limit the package's drop-in sets (`MemoryMax=`), so when they
//! reach it the kernel kills inside the slice and a unit outside it is neither reclaimed nor
//! killed; the agent reports each such kill as one for the host's memory and keeps running.
//!
//! The driver installs the package as a host has it (guest/system.rs), gives its scratch mount
//! point an XFS file system with project quota (guest/disk.rs: a crun agent starts no job without
//! one), and starts, outside the
//! slice, a stand-in neighbour (`systemd-run`, this program's `hold` mode) that fills a block of
//! memory with a pattern and holds it. It builds the jobs' image from its own program
//! (guest/image.rs) and serves it from a registry on the guest's loopback, starts the package's
//! own unit pointed at a stand-in in the job service's place (guest/standin.rs), and has the
//! stand-in start `js_blackbox::JOBS` jobs of one class, each booking `BOOKED_BYTES` and touching
//! `TOUCHED_BYTES` (this program's `hog` mode), together more than the slice may hold. While they
//! run it reads the slice's `memory.current` throughout. Once the kernel has killed enough of them
//! that the rest fit, it stops the rest, lets the neighbour go (which checks every page of its
//! block), and judges what it read (`js_blackbox::containment_problems`).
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
#[allow(
    dead_code,
    reason = "the guest's module; this driver mounts no tmpfs of its own"
)]
#[path = "guest/disk.rs"]
mod disk;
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

/// A job: touches every page of `bytes` (a write each, so each is a page of its own and not the
/// shared zero page) and holds them until it is killed or stopped.
fn hog(bytes: &str) -> ExitCode {
    let Ok(len) = bytes.parse::<usize>() else {
        eprintln!("{NOT_THE_RUNNER}");
        return ExitCode::from(2);
    };
    let mut block = vec![0_u8; len];
    for (at, page) in block.chunks_mut(PAGE).enumerate() {
        page[0] = (at % 251) as u8 + 1;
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
    match contain(root) {
        Ok(seen) => {
            let problems = js_blackbox::containment_problems(&seen);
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

/// How often the slice's `memory.current` is read while the jobs run.
#[cfg(target_os = "linux")]
const SAMPLE_EVERY: std::time::Duration = std::time::Duration::from_millis(100);

/// How long the neighbour has to fill its block, and to check it once let go.
#[cfg(target_os = "linux")]
const NEIGHBOUR_WITHIN: std::time::Duration = std::time::Duration::from_secs(120);

/// How long the jobs have to reach the slice's limit: pulling the image, starting the
/// containers, touching their memory.
#[cfg(target_os = "linux")]
const KILLS_WITHIN: std::time::Duration = std::time::Duration::from_secs(900);

/// How long the stopped jobs have to end.
#[cfg(target_os = "linux")]
const STOPS_WITHIN: std::time::Duration = std::time::Duration::from_secs(300);

/// How many heartbeats after the last result show the agent kept running.
#[cfg(target_os = "linux")]
const BEATS_AFTER: u32 = 3;

/// The run: everything read, for the judge.
#[cfg(target_os = "linux")]
fn contain(root: &std::path::Path) -> Result<js_blackbox::Containment, String> {
    use js_blackbox::{
        BOOKED_BYTES, Containment, JOBS, NEIGHBOUR_BYTES, Neighbour, SLICE, Seen, TOUCHED_BYTES,
        memory_events,
    };
    use serde_json::json;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

    system::install(root)?;
    disk::scratch_disk()?;
    // The driver is the one process here the test cannot lose: a kill of it is no verdict.
    std::fs::write("/proc/self/oom_score_adj", "-1000")
        .map_err(|e| format!("write /proc/self/oom_score_adj: {e}"))?;
    let mem_total_bytes = mem_total()?;

    // The neighbour, outside the slice, holding its block before any job starts.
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

    // What the slice had counted before the jobs, and the kernel's log from here on.
    let events_before = memory_events(&system::cgroup_file(SLICE, "memory.events")?);
    let slice_max = system::cgroup_file(SLICE, "memory.max")?;
    let mut kmsg = kmsg_at_end()?;

    let stop = Arc::new(AtomicBool::new(false));
    let samples = Arc::new(AtomicU32::new(0));
    let sampled_peak = Arc::new(AtomicU64::new(0));
    // The reader of the slice's memory also reads the kernel's log as it goes, so an OOM kill's
    // record is read before the log's ring can wrap past it.
    let sampler = {
        let (stop, samples, sampled_peak) = (
            Arc::clone(&stop),
            Arc::clone(&samples),
            Arc::clone(&sampled_peak),
        );
        std::thread::spawn(move || {
            let mut kills = Vec::new();
            while !stop.load(Ordering::Relaxed) {
                kills.extend(read_kills(&mut kmsg));
                if let Ok(Ok(now)) =
                    system::cgroup_file(SLICE, "memory.current").map(|t| t.trim().parse::<u64>())
                {
                    sampled_peak.fetch_max(now, Ordering::Relaxed);
                    samples.fetch_add(1, Ordering::Relaxed);
                }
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

    // The jobs that fit under the limit (or, with none, under the guest's memory) are left
    // running; the kernel must kill the others before they all fit.
    let limit = slice_max
        .trim()
        .parse::<u64>()
        .unwrap_or(mem_total_bytes)
        .min(mem_total_bytes);
    let fit = usize::try_from(limit / TOUCHED_BYTES).unwrap_or(JOBS);
    let kills = JOBS.saturating_sub(fit);
    let mut problems = Vec::new();
    if let Err(why) = agent::wait(
        &format!("the results of {kills} jobs the kernel killed"),
        KILLS_WITHIN,
        &mut || {
            let heard = standin.heard();
            match heard.results.len() {
                n if n >= kills => Seen::Yes,
                n => Seen::No(format!("{n} results; job states {:?}", heard.states)),
            }
        },
    ) {
        problems.push(why);
    }
    let ended: Vec<String> = standin.heard().results.keys().cloned().collect();
    for job in jobs.iter().filter(|job| !ended.contains(job)) {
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
        .map_err(|_| "the reader of the slice's memory panicked".to_owned())?;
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
    let peak = system::cgroup_file(SLICE, "memory.peak")?
        .trim()
        .parse::<u64>()
        .map_err(|e| format!("{SLICE}/memory.peak: {e}"))?;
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
    let seen = Containment {
        mem_total_bytes,
        slice_max,
        samples: samples.load(Ordering::Relaxed),
        sampled_peak: sampled_peak.load(Ordering::Relaxed),
        peak,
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

/// The guest's `MemTotal`, in bytes.
#[cfg(target_os = "linux")]
fn mem_total() -> Result<u64, String> {
    let text =
        std::fs::read_to_string("/proc/meminfo").map_err(|e| format!("read /proc/meminfo: {e}"))?;
    text.lines()
        .find_map(|line| line.strip_prefix("MemTotal:"))
        .and_then(|rest| {
            rest.trim()
                .trim_end_matches("kB")
                .trim()
                .parse::<u64>()
                .ok()
        })
        .map(|kib| kib * 1024)
        .ok_or_else(|| "/proc/meminfo has no MemTotal".to_owned())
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
