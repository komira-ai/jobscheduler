//! The files of the js-agent .deb (`packaging/js-agent/deb`), read as they are in the repository:
//! the units equal the farm units of the setup script except where the package differs (the
//! program at `/usr/bin/js-agent`, the server and pool in the operator's flags file, the
//! package's own paths), the agent's command line parser accepts the unit's flags, the
//! package holds no secret and no environment, and the unit and the hook's params agree on the
//! unit's name and the stop bound.
#![cfg(target_os = "linux")]

use std::path::Path;

use clap::Parser;
use js_agent::Cli;

const DEB: &str = "packaging/js-agent/deb";
const UNIT: &str = "packaging/js-agent/deb/js-agent-crun.service";
const GPU_UNIT: &str = "packaging/js-agent/deb/js-agent-crun-gpu.service";
const SCRATCH_UNIT: &str = "packaging/js-agent/deb/js-agent-crun-scratch.service";
const TMPFILES: &str = "packaging/js-agent/deb/tmpfiles.conf";
const SYSUSERS: &str = "packaging/js-agent/deb/sysusers.conf";
const FARM_UNIT: &str = "packaging/js-agent/js-agent-crun.service";
const FARM_GPU_UNIT: &str = "packaging/js-agent/js-agent-crun-gpu.service";
const FARM_TMPFILES: &str = "packaging/js-agent/tmpfiles-crun.conf";
/// The package's drop-in for the slice the unit runs in.
const SLICE_DROPIN: &str = "packaging/js-agent/deb/jobscheduler-slice.conf";

/// The program the package installs.
const PROGRAM: &str = "/usr/bin/js-agent";
/// The farm unit's program, through the setup script's release link.
const FARM_PROGRAM: &str = "/opt/js-agent/link/current/js-agent";
/// The operator's flags file.
const FLAGS: &str = "/etc/js-agent/flags";
/// The route's address the unit gives `--health-listen`: the release manifest's `healthUrl` names it.
const HEALTH: &str = "127.0.0.1:7311";
/// Where the package installs the unit.
const INSTALLED_UNIT: &str = "/usr/lib/systemd/system/js-agent-crun.service";
/// The scratch oneshot's name, which the unit requires and starts after.
const SCRATCH_NAME: &str = "js-agent-crun-scratch.service";
/// The two instances of the node's tierstore, which serves the mount the agent's mount roots are in.
const TIERSTORE_A: &str = "tierstore@a.service";
/// The other instance; either may be the one that serves.
const TIERSTORE_B: &str = "tierstore@b.service";
/// The cutover bound of the hook manifest (`cargo xtask release desired`, `timeoutSecs.cutover`).
const CUTOVER_SECS: u64 = 4320;
/// `MemTotal` of a farm node in bytes (`/proc/meminfo` reads 263974932 kB): the host a
/// percentage of the memory is read against.
const FARM_MEMTOTAL: u64 = 263_974_932 * 1024;
/// The settings by which systemd limits a unit's or a slice's memory (`MemoryLimit=` is the
/// cgroup v1 name of `MemoryMax=`), or keeps its pages from the swap disk: none is on the jobs or
/// their slice. Swap and zswap, which writes back to the swap disk, are the jobs' margin, and the
/// scheduler's placement keeps the jobs within the host's memory.
const MEMORY_LIMITS: [&str; 6] = [
    "MemoryHigh",
    "MemoryLimit",
    "MemoryMax",
    "MemorySwapMax",
    "MemoryZSwapMax",
    "MemoryZSwapWriteback",
];
/// The flags file of a host, as an operator writes it.
const SAMPLE_FLAGS: &str = "# this host's own flags\n--server=https://js.example.com:8443\n--pool=farm\n--host-cert=/var/lib/hostkeeper/identity/host.crt\n--host-key=/var/lib/hostkeeper/identity/host.key\n--host-id=node-5\n";

fn read(path: &str) -> String {
    let root = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."));
    std::fs::read_to_string(root.join(path)).unwrap_or_else(|e| panic!("{path}: {e}"))
}

/// The lines of `text` that are not comments or blank, trimmed.
fn code(text: &str) -> Vec<String> {
    text.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .map(str::to_owned)
        .collect()
}

/// The `(section, key, value)` of every assignment of a unit file, a backslash joining a line to
/// the next.
fn assignments(unit: &str) -> Vec<(String, String, String)> {
    let mut joined = Vec::new();
    let mut open = String::new();
    for line in code(unit) {
        match line.strip_suffix('\\') {
            Some(head) => {
                open.push_str(head);
                open.push(' ');
            }
            None => {
                open.push_str(&line);
                joined.push(std::mem::take(&mut open));
            }
        }
    }
    let mut section = String::new();
    let mut out = Vec::new();
    for line in joined {
        if line.starts_with('[') {
            section = line;
        } else if let Some((key, value)) = line.split_once('=') {
            out.push((section.clone(), key.to_owned(), value.to_owned()));
        }
    }
    out
}

/// The one value of `key` in `section` of `unit`.
fn unit_value(unit: &str, section: &str, key: &str) -> String {
    let found: Vec<String> = assignments(unit)
        .into_iter()
        .filter(|(s, k, _)| s == section && k == key)
        .map(|(_, _, value)| value)
        .collect();
    assert_eq!(found.len(), 1, "{section} {key}= in {unit}");
    found[0].clone()
}

/// The assignments of `unit` other than `ExecStart` and `ExecStopPost`, with the package's scratch
/// oneshot taken out of `After=` and its `Requires=` left out (the farm unit has neither: the
/// setup script installs no such oneshot).
fn rest(unit: &str) -> Vec<(String, String, String)> {
    let after_scratch = format!(" {SCRATCH_NAME}");
    assignments(unit)
        .into_iter()
        .filter(|(_, key, value)| {
            key != "ExecStart"
                && key != "ExecStopPost"
                && !(key == "Requires" && value == SCRATCH_NAME)
        })
        .map(|(section, key, value)| match key.as_str() {
            "After" => (section, key, value.replace(&after_scratch, "")),
            _ => (section, key, value),
        })
        .collect()
}

/// A command line with each `--flags-file <path>` replaced by the words of `flags_text`.
fn expand(words: &[&str], flags_text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = words.iter();
    while let Some(word) = rest.next() {
        if *word == js_agent::flags_file::FLAG {
            let _path = rest.next().expect("a path after --flags-file");
            out.extend(js_agent::flags_file::words(flags_text).expect("the flags file's words"));
        } else {
            out.push((*word).to_owned());
        }
    }
    out
}

/// The package directory holds the files the .deb is made of, and the README that describes
/// them, and no other: a file added to it is a file the deb builder does not carry.
///
/// Catches a packaging file that is added or renamed without the builder (and this test) knowing.
#[test]
fn the_deb_directory_holds_the_packaged_files_and_the_readme() {
    let root = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."));
    let mut names: Vec<String> = std::fs::read_dir(root.join(DEB))
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    assert_eq!(
        names,
        [
            "README.md",
            "jobscheduler-slice.conf",
            "js-agent-crun-gpu.service",
            "js-agent-crun-scratch.service",
            "js-agent-crun.service",
            "postinst",
            "sysusers.conf",
            "tmpfiles.conf"
        ]
    );
}

/// The agent's own parser reads the unit's command line once the flags file is expanded, and the
/// unit alone carries neither the server nor the pool.
///
/// Catches a unit with a flag the agent does not take, a server or pool written into the package
/// (a public package cannot know them), and a program that is not the package's.
#[test]
fn the_unit_expands_with_a_flags_file_to_a_command_line_the_agent_parses() {
    let unit = read(UNIT);
    let exec = unit_value(&unit, "[Service]", "ExecStart");
    let words: Vec<&str> = exec.split_whitespace().collect();
    assert_eq!(words[0], PROGRAM);
    assert_eq!(words[1..3], ["--flags-file", FLAGS]);
    let unexpanded = Cli::try_parse_from(&words).unwrap_err();
    assert_eq!(
        unexpanded.kind(),
        clap::error::ErrorKind::MissingRequiredArgument,
        "the unit alone has no server"
    );
    let cli = Cli::try_parse_from(expand(&words, SAMPLE_FLAGS)).expect("a command line");
    assert_eq!(cli.server, "https://js.example.com:8443");
    assert_eq!(cli.pool, "farm");
    assert_eq!(cli.flags_file, None);
    assert!(cli.token_file.is_none() && cli.instance_file.is_none());
    assert_eq!(
        cli.state_root.as_deref(),
        Some(Path::new("/var/lib/js-agent/state"))
    );
    assert_eq!(
        cli.scratch_root.as_deref(),
        Some(Path::new("/var/lib/js-agent/scratch/runs"))
    );
    // crun is the runtime of the Linux build: no opt-in to the engine, no `--no-jobs`.
    assert!(!cli.no_jobs && !cli.os.allow_container_engine);
    assert_eq!(cli.os.crun_bin.as_deref(), Some(Path::new("/usr/bin/crun")));
    assert_eq!(cli.os.job_user.as_deref(), Some("jsjob"));
    assert_eq!(cli.drain_wait, Some(3600));
    assert_eq!(cli.stop_grace, Some(120));
    assert_eq!(
        cli.host_cert.as_deref(),
        Some(Path::new("/var/lib/hostkeeper/identity/host.crt"))
    );
    assert_eq!(
        cli.host_key.as_deref(),
        Some(Path::new("/var/lib/hostkeeper/identity/host.key"))
    );
    assert_eq!(cli.host.host_id.as_deref(), Some("node-5"));
    assert!(js_agent::crun_host::flags(&cli).is_ok());
    assert_eq!(cli.health_listen, Some(HEALTH.parse().unwrap()));
    assert!(
        cli.health_listen
            .is_some_and(|addr| addr.ip().is_loopback())
    );
}

/// No file of the package sets the environment or holds token text: outside comments nothing
/// mentions a token, so a package never carries one and names no token file.
///
/// Catches an `Environment=` or `EnvironmentFile=` in a unit (configuration is flags) and a
/// token written into the package.
#[test]
fn no_file_of_the_package_sets_the_environment_or_holds_token_text() {
    for path in [
        UNIT,
        GPU_UNIT,
        SCRATCH_UNIT,
        SLICE_DROPIN,
        TMPFILES,
        SYSUSERS,
    ] {
        let body = read(path);
        for line in body.lines().map(str::trim) {
            assert!(
                !line.starts_with("Environment=") && !line.starts_with("EnvironmentFile="),
                "{path}: {line}"
            );
        }
        let left = code(&body).join("\n").to_lowercase();
        assert!(!left.contains("token"), "{path} mentions a token");
    }
}

/// The unit is the farm unit of the setup script with the program at `/usr/bin/js-agent`, the
/// server and pool read from the flags file, the loopback health route the release manifest's
/// `healthUrl` names, and the `ExecStopPost` with the package's program and the farm's arguments.
///
/// Catches a setting that drifted between the two (a Delegate, a KillMode or a stop bound that
/// one has and the other lacks), which the farm unit's own tests pin for the farm unit only.
#[test]
fn the_unit_equals_the_farm_unit_except_program_flags_file_health_route_and_stop_post_program() {
    let (packaged, farm) = (read(UNIT), read(FARM_UNIT));
    assert_eq!(rest(&packaged), rest(&farm));
    let words = |text: &str| -> Vec<String> {
        unit_value(text, "[Service]", "ExecStart")
            .split_whitespace()
            .map(str::to_owned)
            .collect()
    };
    let (packaged_words, farm_words) = (words(&packaged), words(&farm));
    assert_eq!(packaged_words[0], PROGRAM);
    assert_eq!(farm_words[0], FARM_PROGRAM);
    let strip = |words: &[String], drop: &[&[&str]]| -> Vec<String> {
        let mut out = words[1..].to_vec();
        for pair in drop {
            let at = out
                .windows(pair.len())
                .position(|w| w.iter().map(String::as_str).eq(pair.iter().copied()))
                .unwrap_or_else(|| panic!("{pair:?} in {words:?}"));
            out.drain(at..at + pair.len());
        }
        out
    };
    assert_eq!(
        strip(
            &packaged_words,
            &[&["--flags-file", FLAGS], &["--health-listen", HEALTH]]
        ),
        strip(
            &farm_words,
            &[
                &["--server", "SET-THE-SERVER-WITH-SYSTEMCTL-EDIT"],
                &["--pool", "default"]
            ]
        )
    );
    let stop = |text: &str| unit_value(text, "[Service]", "ExecStopPost");
    let (stop_packaged, stop_farm) = (stop(&packaged), stop(&farm));
    let arguments = |line: &str| line.split_once(' ').map(|(_, rest)| rest.to_owned());
    assert_eq!(arguments(&stop_packaged), arguments(&stop_farm));
    assert_eq!(
        stop_packaged,
        format!("{PROGRAM} crun-start-refused --result ${{SERVICE_RESULT}}")
    );
    assert!(stop_farm.starts_with(FARM_PROGRAM));
}

/// The agent's open-file limit, soft and hard, that both units set (`LimitNOFILE=`): the lowest
/// `fs.nr_open` of the Linux hosts the package supports (the kernel's default, 1024 * 1024),
/// which the kernel's `setrlimit` never refuses on any of them. Every job of the agent is given
/// its hard limit as its own `RLIMIT_NOFILE`.
const OPEN_FILES: &str = "1048576";

/// Both units give the agent `LimitNOFILE=1048576`, so the limit its jobs get comes from the
/// package and is the same on every host, a new one included.
///
/// Catches a unit that leaves the agent at systemd's default (1024 soft, 524288 hard), a value
/// one unit has and the other does not, and a value above the lowest `fs.nr_open`, at which
/// systemd could not start the agent on an older host.
#[test]
fn both_units_give_the_agent_the_lowest_nr_open_as_its_open_file_limit() {
    for path in [UNIT, FARM_UNIT] {
        assert_eq!(
            unit_value(&read(path), "[Service]", "LimitNOFILE"),
            OPEN_FILES,
            "{path}"
        );
    }
    assert_eq!(OPEN_FILES.parse::<u64>().ok(), Some(1024 * 1024));
}

/// Neither unit runs a step before the agent starts: no process is spawned into the unit's cgroup
/// ahead of the agent's own, which systemd 258 or newer refuses while runs are left in it.
///
/// Catches an `ExecStartPre` (or a mention of `systemd-tmpfiles`) that comes back to a unit.
#[test]
fn neither_unit_runs_a_step_before_the_agent() {
    for path in [UNIT, FARM_UNIT] {
        let text = read(path);
        assert!(
            !assignments(&text)
                .iter()
                .any(|(_, key, _)| key.starts_with("ExecStartPre")),
            "{path}"
        );
        assert!(
            !code(&text).iter().any(|line| line.contains("tmpfiles")),
            "{path}"
        );
    }
}

/// The unit's `ExecStopPost` runs the program `ExecStart` runs, with a command line (the stop's
/// result put in as systemd does) that the agent's verb accepts.
///
/// Catches a different program, a missing result, and a flag the verb does not take.
#[test]
fn the_stop_post_command_line_is_one_the_agents_verb_accepts() {
    let unit = read(UNIT);
    let line = unit_value(&unit, "[Service]", "ExecStopPost");
    let exec = unit_value(&unit, "[Service]", "ExecStart");
    assert_eq!(
        line.split_whitespace().next(),
        exec.split_whitespace().next()
    );
    let words: Vec<std::ffi::OsString> = line
        .replace("${SERVICE_RESULT}", "resources")
        .split_whitespace()
        .map(Into::into)
        .collect();
    assert_eq!(words[1], js_agent::start_refused::VERB);
    assert_eq!(
        js_agent::start_refused::result_word(&words),
        Ok("resources".to_owned())
    );
}

/// The agent's unit requires the scratch oneshot and starts after it, and the oneshot runs once
/// per boot before the agent (`RemainAfterExit=yes`, `Before=`), is enabled by nothing (the agent's
/// unit pulls it in), and runs the package's program with a command line the verb accepts: the
/// operator's flags file, the hand image of a build server and the agent unit's cgroup in its
/// slice. The package installs it at its unit path.
///
/// Catches an agent that starts before (or without) its scratch, a oneshot that runs again beside
/// the runs a restart leaves, one enabled by the package, and a flag the verb does not take.
#[test]
fn the_unit_requires_and_starts_after_the_scratch_oneshot() {
    let unit = read(UNIT);
    assert_eq!(unit_value(&unit, "[Unit]", "Requires"), SCRATCH_NAME);
    let after = unit_value(&unit, "[Unit]", "After");
    assert_eq!(
        after,
        format!(
            "network-online.target js-agent-crun-gpu.service {SCRATCH_NAME} {TIERSTORE_A} {TIERSTORE_B}"
        )
    );
    assert!(
        !unit_value(&unit, "[Unit]", "Wants").contains(SCRATCH_NAME),
        "required, not only wanted"
    );
    let farm = read(FARM_UNIT);
    assert!(
        !farm.contains(SCRATCH_NAME),
        "the farm unit has no oneshot to require"
    );

    let scratch = read(SCRATCH_UNIT);
    assert_eq!(
        rest(&scratch),
        [
            (
                "[Unit]".to_owned(),
                "Description".to_owned(),
                "jobscheduler agent (crun runtime): the scratch filesystem".to_owned()
            ),
            (
                "[Unit]".to_owned(),
                "Documentation".to_owned(),
                "https://github.com/komira-ai/jobscheduler".to_owned()
            ),
            (
                "[Unit]".to_owned(),
                "Before".to_owned(),
                "js-agent-crun.service".to_owned()
            ),
            (
                "[Unit]".to_owned(),
                "After".to_owned(),
                "local-fs.target".to_owned()
            ),
            (
                "[Service]".to_owned(),
                "Type".to_owned(),
                "oneshot".to_owned()
            ),
            (
                "[Service]".to_owned(),
                "RemainAfterExit".to_owned(),
                "yes".to_owned()
            ),
        ]
    );
    let exec = unit_value(&scratch, "[Service]", "ExecStart");
    let words: Vec<std::ffi::OsString> = exec.split_whitespace().map(Into::into).collect();
    assert_eq!(words[0], PROGRAM);
    assert_eq!(words[1], js_agent::crun_scratch::VERB);
    let args = js_agent::crun_scratch::parse(&words).expect("the verb takes the line");
    assert_eq!(args.flags_file, Path::new(FLAGS));
    assert_eq!(
        args.hand_image,
        Path::new("/var/lib/js-agent-scratch-q.img")
    );
    let slice = unit_value(&unit, "[Service]", "Slice");
    assert_eq!(
        args.agent_cgroup,
        Path::new("/sys/fs/cgroup")
            .join(slice)
            .join("js-agent-crun.service")
    );
    let packaged = xtask::release::deb::FILES
        .iter()
        .find(|file| file.path == "/usr/lib/systemd/system/js-agent-crun-scratch.service")
        .expect("the package installs the oneshot");
    assert_eq!(
        (packaged.text, packaged.mode),
        (Some(scratch.as_str()), 0o644)
    );
}

/// Both units, the package's and the farm's, start the agent after both instances of the node's
/// tierstore, and name them in no other dependency: no `Wants=` (a start of the idle instance is
/// the start of a hand-over, so a pull-in would hand tierstore over at every start of the agent),
/// and no `Requires=`, `Requisite=`, `BindsTo=`, `PartOf=` or `Upholds=` (an instance stops at the
/// end of each hand-over, and the agent must not stop with it). No unit line names tierstore's
/// mount: systemd knows that mount only once tierstore has made it.
///
/// Catches an agent unit with no order on tierstore, which starts at boot beside it and exits 2
/// on a mount root that is not there yet, an order on one instance alone, and a dependency that
/// pulls in or stops with an instance.
#[test]
fn the_units_start_after_both_tierstore_instances_and_pull_in_or_stop_with_neither() {
    for path in [UNIT, FARM_UNIT] {
        let text = read(path);
        let after = unit_value(&text, "[Unit]", "After");
        let after: Vec<&str> = after.split_whitespace().collect();
        for instance in [TIERSTORE_A, TIERSTORE_B] {
            assert_eq!(
                after.iter().filter(|name| **name == instance).count(),
                1,
                "{path}: After= names {instance} once"
            );
        }
        for (section, key, value) in assignments(&text) {
            if key == "After" {
                continue;
            }
            assert!(
                !value.contains("tierstore"),
                "{path}: {section} {key}={value} names tierstore outside After="
            );
        }
    }
}

/// The agent's parser takes the scratch volume in the flags file the unit expands, and gives it
/// as the oneshot reads it; an image without its size makes the whole command line one the agent
/// (and so the config hook, which parses the flags file as the agent does) refuses.
///
/// Catches a scratch setting that the agent's start would refuse, and one the hook would let
/// through without its size.
#[test]
fn the_flags_file_sets_the_scratch_volume_the_agent_parses() {
    let unit = read(UNIT);
    let exec = unit_value(&unit, "[Service]", "ExecStart");
    let words: Vec<&str> = exec.split_whitespace().collect();
    let with = |extra: &str| expand(&words, &format!("{SAMPLE_FLAGS}{extra}"));
    let cli = Cli::try_parse_from(with(
        "--scratch-image=/var/lib/js-agent-scratch.img\n--scratch-image-gib=100\n",
    ))
    .expect("a command line");
    assert_eq!(
        cli.os.scratch.volume(),
        Some(js_agent::crun_scratch::Volume::Image {
            path: "/var/lib/js-agent-scratch.img".into(),
            gib: 100
        })
    );
    assert_eq!(
        Cli::try_parse_from(with(""))
            .expect("a command line")
            .os
            .scratch
            .volume(),
        None
    );
    let refused =
        Cli::try_parse_from(with("--scratch-image=/var/lib/js-agent-scratch.img\n")).unwrap_err();
    assert_eq!(
        refused.kind(),
        clap::error::ErrorKind::MissingRequiredArgument
    );
}

/// The GPU oneshot and the tmpfiles file are the farm's, with the program at `/usr/bin/js-agent`,
/// the unit it extends at the package's path and the operator's drop-in directory named, and
/// without the farm's release layout of `/opt/js-agent`.
///
/// Catches a oneshot that extends a unit file the package does not install, and a tmpfiles file
/// that keeps the setup script's release directories.
#[test]
fn the_gpu_unit_and_the_tmpfiles_file_equal_the_farms_except_the_package_paths() {
    let (packaged, farm) = (read(GPU_UNIT), read(FARM_GPU_UNIT));
    assert_eq!(rest(&packaged), rest(&farm));
    let exec = |unit: &str| unit_value(unit, "[Service]", "ExecStart");
    let unit_flag = format!(
        "--unit {INSTALLED_UNIT} --dropin-dir /etc/systemd/system/js-agent-crun.service.d "
    );
    assert_eq!(
        exec(&packaged)
            .replace(PROGRAM, "PROGRAM")
            .replace(&unit_flag, ""),
        exec(&farm)
            .replace(FARM_PROGRAM, "PROGRAM")
            .replace("--unit /etc/systemd/system/js-agent-crun.service ", "")
    );
    assert!(exec(&packaged).contains(&unit_flag), "{}", exec(&packaged));
    let layout_free: Vec<String> = code(&read(FARM_TMPFILES))
        .into_iter()
        .filter(|line| !line.contains("/opt/js-agent"))
        .collect();
    assert_eq!(code(&read(TMPFILES)), layout_free);
}

/// The units are enabled by what hostkeeper starts (`multi-user.target`), the stop bound covers
/// the drain, and the cutover bound of the hook is longer than the stop.
///
/// Catches a run unit hostkeeper cannot enable (no `WantedBy=`), a stop bound shorter than the
/// drain (systemd would kill a drain in progress), and a cutover bound no longer than the stop
/// (hostkeeper would give up on a stop that is still draining).
#[test]
fn the_unit_is_enabled_by_multi_user_and_its_stop_covers_the_drain() {
    let unit = read(UNIT);
    assert_eq!(
        unit_value(&unit, "[Install]", "WantedBy"),
        "multi-user.target"
    );
    let exec = unit_value(&unit, "[Service]", "ExecStart");
    let words: Vec<&str> = exec.split_whitespace().collect();
    let flag = |name: &str| -> u64 {
        let at = words.iter().position(|w| *w == name).expect("a flag");
        words[at + 1].parse().expect("seconds")
    };
    let stop: u64 = unit_value(&unit, "[Service]", "TimeoutStopSec")
        .parse()
        .expect("seconds");
    assert!(stop > flag("--drain-wait") + flag("--stop-grace"));
    assert!(CUTOVER_SECS > stop);
}

/// The package's `sysusers.d` file makes exactly two accounts: the user the unit names with
/// `--job-user`, and the VM user `jsvm` (see the test below), each with an id systemd-sysusers picks from the system range (`-`), the home and the
/// shell `channels check-apt` holds the installed account to, and nothing else (no group or
/// membership line, no subordinate range).
///
/// Catches a unit and a sysusers file that name different users (the agent would refuse the
/// host: "job user: no user ... in /etc/passwd"), a pinned uid that could clash with a host's
/// accounts, and an account given a home or a login shell.
#[test]
fn the_sysusers_file_makes_the_job_user_the_unit_names_as_a_system_account() {
    use xtask::channels::check::{JOB_USER, JOB_USER_HOME, JOB_USER_SHELL};
    let unit = read(UNIT);
    let exec = unit_value(&unit, "[Service]", "ExecStart");
    let words: Vec<&str> = exec.split_whitespace().collect();
    let at = words
        .iter()
        .position(|word| *word == "--job-user")
        .expect("--job-user");
    assert_eq!(words[at + 1], JOB_USER);
    let lines = code(&read(SYSUSERS));
    assert_eq!(
        lines,
        [
            format!("u {JOB_USER} - \"jobscheduler job user\" {JOB_USER_HOME} {JOB_USER_SHELL}"),
            format!("u jsvm - \"jobscheduler VM user\" {JOB_USER_HOME} {JOB_USER_SHELL}"),
        ]
    );
}

/// The VM user `jsvm` of the design (`docs/design/vm-leases-linux.md`, 2.2) is made as a system
/// account with ids systemd-sysusers picks (`-`, no pinned number), no home and the nologin
/// shell, there is exactly one line for it (no per-job or per-slot user), and no line gives it a
/// subordinate range or a group membership; the file's comment says what it is for.
///
/// Catches a `jsvm` with a pinned uid that could clash with a host's accounts, with a login
/// shell or a home, a second VM user per slot, and a sysusers file that drops the account the
/// jailer's `--uid` and `--gid` are looked up from.
#[test]
fn the_sysusers_file_makes_one_unprivileged_vm_user() {
    use xtask::channels::check::{JOB_USER_HOME, JOB_USER_SHELL};
    let text = read(SYSUSERS);
    let vm_lines: Vec<String> = code(&text)
        .into_iter()
        .filter(|line| line.split_whitespace().nth(1) == Some("jsvm"))
        .collect();
    assert_eq!(
        vm_lines,
        [format!(
            "u jsvm - \"jobscheduler VM user\" {JOB_USER_HOME} {JOB_USER_SHELL}"
        )]
    );
    assert!(text.contains("Firecracker VM"));
    assert!(text.contains("no subordinate"));
    assert!(!text.contains("jsvm:"), "no subid range line for jsvm");
}

/// A size as systemd reads a `Memory*=` value: bytes, with a `K`, `M`, `G` or `T` suffix of 1024
/// steps, or a percentage of the host's `total`; `None` for `infinity`.
fn memory_bytes(value: &str, total: u64) -> Option<u64> {
    if value == "infinity" {
        return None;
    }
    if let Some(percent) = value.strip_suffix('%') {
        let percent: u64 = percent.parse().unwrap_or_else(|e| panic!("{value}: {e}"));
        assert!(percent <= 100, "{value}");
        return Some(total / 100 * percent);
    }
    let (digits, shift) = match value.as_bytes().last() {
        Some(b'K') => (&value[..value.len() - 1], 10),
        Some(b'M') => (&value[..value.len() - 1], 20),
        Some(b'G') => (&value[..value.len() - 1], 30),
        Some(b'T') => (&value[..value.len() - 1], 40),
        _ => (value, 0),
    };
    let n: u64 = digits.parse().unwrap_or_else(|e| panic!("{value}: {e}"));
    Some(n << shift)
}

/// The agent's leaf keeps its memory, and nothing limits the jobs' memory: the packaged command
/// line carries `--supervisor-memory-min`, the unit and its slice each have a `MemoryMin=` of at
/// least that much (the kernel protects the leaf no further than its ancestors), and the
/// drop-in the package installs for the slice sets that floor and nothing else. The unit's only
/// memory setting is its `MemoryMin=` as well.
///
/// Catches a unit or slice without the protection the agent asks for (the agent's leaf is then
/// reclaimed when the jobs fill the host), a slice drop-in that brings back a limit on the jobs
/// (`MemoryMax=`, at which the kernel ends a job) or adds any other setting, and a drop-in the
/// package does not install for the unit's slice.
#[test]
fn js_agent_units_protect_the_agent_and_the_slice_keeps_only_its_floor() {
    let unit = read(UNIT);
    let exec = unit_value(&unit, "[Service]", "ExecStart");
    let words: Vec<&str> = exec.split_whitespace().collect();
    assert!(
        words.contains(&"--supervisor-memory-min"),
        "the packaged command line has no --supervisor-memory-min: {exec}"
    );
    let cli = Cli::try_parse_from(expand(&words, SAMPLE_FLAGS)).expect("a command line");
    let kept = cli
        .os
        .supervisor_memory_min
        .expect("--supervisor-memory-min");
    assert!(kept > 0, "--supervisor-memory-min {kept} keeps nothing");
    // The flag is the package's: a flags file that names it again is refused, not merged.
    let twice = format!("{SAMPLE_FLAGS}--supervisor-memory-min=1\n");
    assert_eq!(
        Cli::try_parse_from(expand(&words, &twice))
            .unwrap_err()
            .kind(),
        clap::error::ErrorKind::ArgumentConflict
    );

    let unit_min = memory_bytes(&unit_value(&unit, "[Service]", "MemoryMin"), FARM_MEMTOTAL);
    assert!(
        unit_min >= Some(kept),
        "the unit's MemoryMin= {unit_min:?} < {kept}"
    );
    let unit_memory: Vec<String> = assignments(&unit)
        .into_iter()
        .filter(|(_, key, _)| key.starts_with("Memory"))
        .map(|(_, key, _)| key)
        .collect();
    assert_eq!(unit_memory, ["MemoryMin"], "the unit's memory settings");

    let slice = unit_value(&unit, "[Service]", "Slice");
    assert_eq!(slice, "jobscheduler.slice");
    let dropin = read(SLICE_DROPIN);
    let installed = format!("/usr/lib/systemd/system/{slice}.d/10-js-agent.conf");
    let packaged = xtask::release::deb::FILES
        .iter()
        .find(|file| file.path == installed)
        .unwrap_or_else(|| panic!("the package installs no {installed}"));
    assert_eq!(
        (packaged.text, packaged.mode),
        (Some(dropin.as_str()), 0o644)
    );
    let mut keys: Vec<(String, String)> = assignments(&dropin)
        .into_iter()
        .map(|(section, key, _)| (section, key))
        .collect();
    keys.sort();
    assert_eq!(keys, [("[Slice]".to_owned(), "MemoryMin".to_owned())]);
    let slice_min = memory_bytes(&unit_value(&dropin, "[Slice]", "MemoryMin"), FARM_MEMTOTAL);
    assert!(
        slice_min >= Some(kept),
        "the slice's MemoryMin= {slice_min:?} < {kept}"
    );
}

/// The `section` and `key=value` of every assignment of `unit` that limits memory
/// ([`MEMORY_LIMITS`]).
fn memory_limits(unit: &str) -> Vec<String> {
    assignments(unit)
        .into_iter()
        .filter(|(_, key, _)| MEMORY_LIMITS.contains(&key.as_str()))
        .map(|(section, key, value)| format!("{section} {key}={value}"))
        .collect()
}

/// No file the package installs for systemd, and no unit of the farm's layout, limits memory or
/// keeps pages from the swap disk ([`MEMORY_LIMITS`]): not the jobs' slice, not the agent's unit,
/// not the GPU unit or the scratch oneshot. Each such setting is found where a unit file would
/// hold it, a value of `infinity` included (still a setting the file should not carry).
///
/// Catches the slice's `MemoryMax=` brought back (the kernel then ends a job when the jobs reach
/// it, though the host has swap left), a `MemoryHigh=` in its place (which stalls the jobs and the
/// agent at it instead), and a `MemorySwapMax=`, `MemoryZSwapMax=` or `MemoryZSwapWriteback=no`
/// that would keep the jobs' pages from the swap file the host keeps as their margin.
#[test]
fn no_packaged_unit_limits_the_jobs_memory() {
    let mut units: Vec<(String, String)> = xtask::release::deb::FILES
        .iter()
        .filter(|file| file.path.starts_with("/usr/lib/systemd/"))
        .map(|file| {
            let text = file
                .text
                .unwrap_or_else(|| panic!("{} has no text", file.path));
            (file.path.to_owned(), text.to_owned())
        })
        .collect();
    for farm in [FARM_UNIT, FARM_GPU_UNIT] {
        units.push((farm.to_owned(), read(farm)));
    }
    let installed: Vec<&str> = units.iter().map(|(path, _)| path.as_str()).collect();
    for path in [
        INSTALLED_UNIT,
        "/usr/lib/systemd/system/jobscheduler.slice.d/10-js-agent.conf",
    ] {
        assert!(installed.contains(&path), "{installed:?}");
    }
    let limited: Vec<(String, Vec<String>)> = units
        .iter()
        .map(|(path, text)| (path.clone(), memory_limits(text)))
        .filter(|(_, limits)| !limits.is_empty())
        .collect();
    assert_eq!(limited, Vec::<(String, Vec<String>)>::new());

    // Each setting is found, in a slice's section and a service's, and a comment is not one.
    let mut every = String::from("# MemoryMax=85%\n[Slice]\nMemoryMin=512M\n");
    for (n, key) in MEMORY_LIMITS.iter().enumerate() {
        let section = if n % 2 == 0 { "[Slice]" } else { "[Service]" };
        let value = if key.ends_with("Writeback") {
            "no"
        } else {
            "infinity"
        };
        every.push_str(&format!("{section}\n{key}={value}\n"));
    }
    let found = memory_limits(&every);
    assert_eq!(
        found,
        [
            "[Slice] MemoryHigh=infinity",
            "[Service] MemoryLimit=infinity",
            "[Slice] MemoryMax=infinity",
            "[Service] MemorySwapMax=infinity",
            "[Slice] MemoryZSwapMax=infinity",
            "[Service] MemoryZSwapWriteback=no",
        ]
    );
}

/// The sizes systemd reads: plain bytes, each suffix, a percentage of the host and `infinity`.
#[test]
fn memory_bytes_reads_the_sizes_systemd_reads() {
    assert_eq!(memory_bytes("4096", 0), Some(4096));
    assert_eq!(memory_bytes("2K", 0), Some(2048));
    assert_eq!(memory_bytes("512M", 0), Some(512 << 20));
    assert_eq!(memory_bytes("3G", 0), Some(3 << 30));
    assert_eq!(memory_bytes("1T", 0), Some(1 << 40));
    assert_eq!(memory_bytes("93%", 1000), Some(930));
    assert_eq!(memory_bytes("infinity", 1000), None);
}
