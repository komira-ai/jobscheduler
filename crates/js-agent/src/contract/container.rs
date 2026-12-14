//! The host contract of an agent that runs containers (the Linux build's runtimes): `runtime`
//! and `exec` are `container`, with `per-job`, `start-fence`, `gpu-toolkit`, `gpu-passthrough`,
//! the scratch quota, `host-jobs`, `fuse-device`, `fuse-jobs`, `fuse-uring`, `layered-rootfs` and
//! `mount-provider.<name>` (see [`super`]).

use std::path::Path;

use js_agent_wire::{
    EGRESS_TARGET_CAPABILITY, HOST_JOBS_CAPABILITY, Hello, LOG_UPLOAD_CAPABILITY, NetworkCeiling,
};
use js_caps::{
    EXEC, FLAG_SET, FUSE_DEVICE, FUSE_JOBS, FUSE_URING, GPU_PASSTHROUGH, GPU_TOOLKIT, RUNTIME,
    SCRATCH_DEFAULT_GIB, SCRATCH_QUOTA, SCRATCH_QUOTA_PROJECT,
};
use js_types::ExecMode;

use super::{report_per_job, report_run_files};
use crate::facts::CommandRunner;
use crate::fuse_env::FuseEnv;

/// The value of the capability [`EGRESS_TARGET_CAPABILITY`]: present means set.
const EGRESS_TARGET_SET: &str = "yes";

/// The `PATH` the toolkit hook runs with; it inherits nothing else.
const HOOK_PATH: &str = "/usr/bin:/bin:/usr/sbin:/sbin";

/// The checked `--gpu-toolkit-hook`: the absolute path of the program to run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ToolkitHook(String);

impl ToolkitHook {
    /// The hook `--gpu-toolkit-hook` names (`path`); none without the flag. The toolkit is
    /// the container engine's: only an agent of the engine takes the flag.
    ///
    /// # Errors
    ///
    /// The text names the flag: the path is not absolute.
    pub(crate) fn from_path(path: Option<&str>) -> Result<Option<Self>, String> {
        let Some(path) = path else {
            return Ok(None);
        };
        if !Path::new(path).is_absolute() {
            return Err(format!(
                "--gpu-toolkit-hook: {path} is not an absolute path"
            ));
        }
        Ok(Some(Self(path.to_owned())))
    }
}

/// Says that the agent launches host jobs, when it was started with `--allow-host-jobs`
/// (`allowed`), which the start check takes only with the crun runtime.
pub(crate) fn report_host_jobs(hello: &mut Hello, allowed: bool) {
    if allowed {
        hello
            .capabilities
            .insert(HOST_JOBS_CAPABILITY.to_owned(), FLAG_SET.to_owned());
    }
}

/// Says that the agent gives contained jobs the FUSE device, when it was started with
/// `--allow-fuse-jobs` (`allowed`) and its probe (`env`) found the host fit: `fuse-jobs`, and
/// `fuse-uring` with it where FUSE over io_uring is usable too. Returns one warning for each
/// condition that failed (`fuse-uring` is not blamed for what `fuse-jobs` already is), naming
/// what is missing; an agent that was not given the flag says nothing.
pub(crate) fn report_fuse(hello: &mut Hello, allowed: bool, env: &FuseEnv) -> Vec<String> {
    if !allowed {
        return Vec::new();
    }
    let warn = |key: &str, why: &str| format!("--allow-fuse-jobs: {key} is not reported: {why}");
    let mut warnings = Vec::new();
    match &env.jobs {
        Ok(()) => {
            hello
                .capabilities
                .insert(FUSE_JOBS.to_owned(), FLAG_SET.to_owned());
            match &env.uring {
                Ok(()) => {
                    hello
                        .capabilities
                        .insert(FUSE_URING.to_owned(), FLAG_SET.to_owned());
                }
                Err(why) => warnings.push(warn(FUSE_URING, why)),
            }
        }
        Err(why) => warnings.push(warn(FUSE_JOBS, why)),
    }
    warnings
}

/// Says that the agent gives contained jobs the FUSE device alone, when it was started with
/// `--allow-fuse-device` (`allowed`) and its probe (`found`, [`crate::fuse_env::device`])
/// found the host fit: `fuse-device`. Returns the warning naming what is missing where the
/// probe failed; an agent that was not given the flag says nothing.
pub(crate) fn report_fuse_device(
    hello: &mut Hello,
    allowed: bool,
    found: &Result<(), String>,
) -> Vec<String> {
    match (allowed, found) {
        (false, _) => Vec::new(),
        (true, Ok(())) => {
            hello
                .capabilities
                .insert(FUSE_DEVICE.to_owned(), FLAG_SET.to_owned());
            Vec::new()
        }
        (true, Err(why)) => {
            vec![format!(
                "--allow-fuse-device: {FUSE_DEVICE} is not reported: {why}"
            )]
        }
    }
}

/// Adds the capabilities of the host contract to the hello of an agent that runs
/// containers. `scratch_default_gib` is the default of an agent whose scratch quota is on;
/// `gpu_passthrough` says the runtime gives jobs the GPUs they book, `ceiling` is the most
/// network its jobs may ask for (an agent whose ceiling is above `none` also reports
/// [`EGRESS_TARGET_CAPABILITY`]: it keeps the allow-list of the class `target` apart from the
/// host's, which is empty when `--egress-target-allow` is not given), and `log_upload` says the
/// runtime uploads live logs (the `crun` runtime; a native agent reports it through
/// [`crate::platform`]), reported as `log-upload`. Returns the warnings the operator should
/// read.
pub(crate) fn report(
    hello: &mut Hello,
    hook: Option<&ToolkitHook>,
    commands: &dyn CommandRunner,
    run_files: bool,
    scratch_default_gib: Option<u64>,
    (gpu_passthrough, ceiling, log_upload): (bool, &NetworkCeiling, bool),
) -> Vec<String> {
    let mode = ExecMode::Container.name().to_owned();
    hello.capabilities.insert(RUNTIME.to_owned(), mode.clone());
    hello.capabilities.insert(EXEC.to_owned(), mode);
    ceiling.insert_into(&mut hello.capabilities);
    if !ceiling.level.is_none() {
        hello.capabilities.insert(
            EGRESS_TARGET_CAPABILITY.to_owned(),
            EGRESS_TARGET_SET.to_owned(),
        );
    }
    report_per_job(hello);
    report_run_files(hello, run_files);
    let upload = (LOG_UPLOAD_CAPABILITY.to_owned(), FLAG_SET.to_owned());
    hello.capabilities.extend(log_upload.then_some(upload));
    if gpu_passthrough {
        hello
            .capabilities
            .insert(GPU_PASSTHROUGH.to_owned(), FLAG_SET.to_owned());
    }
    if let Some(gib) = scratch_default_gib {
        hello
            .capabilities
            .insert(SCRATCH_QUOTA.to_owned(), SCRATCH_QUOTA_PROJECT.to_owned());
        hello
            .capabilities
            .insert(SCRATCH_DEFAULT_GIB.to_owned(), gib.to_string());
    }
    let Some(hook) = hook.filter(|_| hello.shape.gpus > 0) else {
        return Vec::new();
    };
    match commands.run_in(&hook.0, &[], &[("PATH", HOOK_PATH)]) {
        Ok(_) => {
            hello
                .capabilities
                .insert(GPU_TOOLKIT.to_owned(), FLAG_SET.to_owned());
            Vec::new()
        }
        Err(why) => vec![format!(
            "--gpu-toolkit-hook: {why}; the host is not reported as having the GPU toolkit"
        )],
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use js_agent_wire::{
        DISPATCH_CAPABILITY, HELD_BEAT_CAPABILITY, HeldRun, PER_JOB_CAPABILITY, Phase,
        ProtocolRange, START_FENCE_CAPABILITY, WireShape,
    };

    use super::*;
    use crate::contract::report_mount_providers;
    use crate::egress::Config;
    use crate::lifecycle::{MountProviders, UserNames};

    /// A runner whose every program fails: the toolkit hook does not pass.
    struct Failing;

    impl CommandRunner for Failing {
        fn run(&self, program: &str, _args: &[&str]) -> Result<String, String> {
            Err(format!("{program}: exit status 1"))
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

    fn hello() -> Hello {
        Hello {
            agent_process: None,
            protocol: ProtocolRange { min: 1, max: 1 },
            host_id: "host-1".into(),
            pool: "builders".into(),
            agent_version: "0.1.0".into(),
            swap_bytes: None,
            zswap: None,
            compressor: None,
            agent_start_secs: None,
            instance: None,
            shape: WireShape {
                cpu_millis: 1000,
                memory_bytes: 1 << 30,
                gpus: 1,
                disk_bytes: 0,
                gpu_class: Some("nvidia-a10".into()),
                max_leases: None,
                accelerator: None,
            },
            capabilities: BTreeMap::from([("os".to_owned(), "linux".to_owned())]),
            gpu_devices: Vec::new(),
            labels: BTreeMap::new(),
            phase: Phase::Serving,
            held: Vec::<HeldRun>::new(),
            identity: None,
        }
    }

    /// The hello of a container agent whose egress flags are `config`, on a host with one GPU
    /// whose toolkit hook fails: the ceiling is reported whatever the hook says.
    fn reported(config: &Config) -> Hello {
        let mut hello = hello();
        let hook = ToolkitHook("/usr/bin/false".to_owned());
        let warnings = report(
            &mut hello,
            Some(&hook),
            &Failing,
            false,
            None,
            (false, &config.ceiling(), false),
        );
        assert_eq!(
            warnings,
            [
                "--gpu-toolkit-hook: /usr/bin/false: exit status 1; the host is not reported as having the GPU toolkit"
            ]
        );
        assert!(!hello.capabilities.contains_key(GPU_TOOLKIT));
        hello
    }

    /// Asserts that `start-fence`, `silence-bound`, `held-beat`, `dispatch-poll` and
    /// `load-admission` are reported as `true`, beside `per-job`, by the hello of an agent that
    /// runs containers (its lifecycle judges a job start by its fence, starts nothing after a
    /// silence and stops its jobs at the job bound; its session beats again at once after a
    /// held reply), and that the hello still validates. It catches a server never told that a
    /// container agent enforces fences, one never told it may end the jobs of a silent host
    /// because the agent stops them first, and one never told it may hold the agent's
    /// heartbeat.
    #[test]
    fn the_hello_reports_start_fence_only_when_enforced() {
        let contained = reported(&Config::none());
        let flag = |hello: &Hello, key: &str| hello.capabilities.get(key).cloned();
        assert_eq!(
            flag(&contained, START_FENCE_CAPABILITY).as_deref(),
            Some(FLAG_SET)
        );
        assert_eq!(
            flag(&contained, js_agent_wire::SILENCE_BOUND_CAPABILITY).as_deref(),
            Some(FLAG_SET)
        );
        assert_eq!(
            flag(&contained, PER_JOB_CAPABILITY).as_deref(),
            Some(FLAG_SET)
        );
        assert_eq!(
            flag(&contained, HELD_BEAT_CAPABILITY).as_deref(),
            Some(FLAG_SET)
        );
        assert_eq!(
            flag(&contained, DISPATCH_CAPABILITY).as_deref(),
            Some(FLAG_SET)
        );
        assert_eq!(
            flag(&contained, js_agent_wire::LOAD_ADMISSION_CAPABILITY).as_deref(),
            Some(FLAG_SET)
        );
        assert_eq!(contained.validate(), Ok(()));
        assert_eq!(START_FENCE_CAPABILITY, "start-fence");
        assert_eq!(js_agent_wire::SILENCE_BOUND_CAPABILITY, "silence-bound");
        assert_eq!(js_agent_wire::LOAD_ADMISSION_CAPABILITY, "load-admission");
    }

    /// Asserts that the job half of a native agent's hello (`report_native_jobs`, which the
    /// macOS build calls) is `per-job`, `start-fence`, `held-beat`, `load-admission` and `layered-rootfs`, each `true`, and
    /// that the hello still validates. It catches a native agent that hides that it takes
    /// job starts and gives mounts, so no server sends it the kbf action jobs.
    #[test]
    fn a_native_agents_job_half_reports_per_job_start_fence_held_beat_and_layered_rootfs() {
        let mut native = hello();
        crate::contract::report_native_jobs(&mut native, false);
        for key in [
            PER_JOB_CAPABILITY,
            START_FENCE_CAPABILITY,
            js_agent_wire::SILENCE_BOUND_CAPABILITY,
            HELD_BEAT_CAPABILITY,
            DISPATCH_CAPABILITY,
            js_agent_wire::LOAD_ADMISSION_CAPABILITY,
            js_caps::LAYERED_ROOTFS,
        ] {
            assert_eq!(
                native.capabilities.get(key).map(String::as_str),
                Some(FLAG_SET),
                "{key}"
            );
        }
        assert_eq!(native.validate(), Ok(()));
    }

    /// Asserts that a native agent's hello reports `local-mounts` always, and `unix-sockets`
    /// only when the agent runs the level `loopback_unix` (the macOS build passes whether its
    /// `--native-network` ceiling is `loopback` or above), each as `true`, and that the hello
    /// still validates. Catches a Mac agent that hides what it gives a job, so a server never
    /// places the job, and one that reports Unix sockets it refuses.
    #[test]
    fn a_native_hello_reports_local_mounts_and_unix_sockets_when_it_runs_them() {
        for unix_sockets in [false, true] {
            let mut native = hello();
            crate::contract::report_native_jobs(&mut native, unix_sockets);
            let flag = |key: &str| native.capabilities.get(key).map(String::as_str);
            assert_eq!(
                flag(js_caps::LOCAL_MOUNTS),
                Some(FLAG_SET),
                "{unix_sockets}"
            );
            let sockets = unix_sockets.then_some(FLAG_SET);
            assert_eq!(flag(js_caps::UNIX_SOCKETS), sockets, "{unix_sockets}");
            assert_eq!(native.validate(), Ok(()), "{unix_sockets}");
        }
    }

    /// Asserts that `log-upload` is in the hello of an agent whose runtime uploads live logs
    /// (the `crun` agent reports with `log_upload` set, and a native agent always) and in no
    /// other: not an engine agent's. It catches a server that sends a sink to an agent that
    /// cannot upload, and one never told that a crun or a native agent can.
    #[test]
    fn the_agent_reports_log_upload_on_the_crun_and_native_runtimes_only() {
        let ceiling = Config::none().ceiling();
        let mut crun = hello();
        assert!(
            report(
                &mut crun,
                None,
                &Failing,
                false,
                None,
                (false, &ceiling, true)
            )
            .is_empty()
        );
        assert_eq!(
            crun.capabilities
                .get(LOG_UPLOAD_CAPABILITY)
                .map(String::as_str),
            Some(FLAG_SET)
        );
        assert_eq!(crun.validate(), Ok(()));
        let engine = reported(&Config::none());
        assert!(!engine.capabilities.contains_key(LOG_UPLOAD_CAPABILITY));
        assert_eq!(LOG_UPLOAD_CAPABILITY, "log-upload");
    }

    /// Catches a container agent that does not say its ceiling, says it under another key,
    /// claims ports where nothing forwards them, or hides the ports it forwards: built from
    /// `--egress none` (the default) the hello carries `egress=none` and no `egress-ports`;
    /// from `--egress open` with forward ports `80` and `8000-8010` it carries `egress=open`
    /// and `egress-ports=80,8000-8010`; from `--egress allow-list` with `--egress-forward-port
    /// 8080` `egress-ports=8080`; from `--egress open` with no forward port no `egress-ports`.
    /// The wire's reader reads each back as the agent's ceiling, and every hello is valid.
    #[test]
    fn egress_ports_is_advertised_only_when_forwarding_is_possible() {
        let none = reported(&Config::none());
        assert_eq!(none.capabilities["egress"], "none");
        assert!(!none.capabilities.contains_key("egress-ports"));
        assert_eq!(
            NetworkCeiling::from_capabilities(&none.capabilities),
            Ok(NetworkCeiling::default())
        );
        assert_eq!(none.validate(), Ok(()));

        #[cfg(target_os = "linux")]
        {
            use crate::egress::Flags;
            use js_types::JobNetwork;
            let program = crate::egress::stand_in::StandIn::new("contract-ceiling");
            let program = program.path();
            let allow = ["192.0.2.10:443".to_owned()];
            let config = |mode: &'static str, ports: &[String]| {
                Config::from_flags(&Flags {
                    mode: Some(mode),
                    allow: &allow,
                    forward_ports: ports,
                    ip: Some(&program),
                    nft: Some(&program),
                    nsenter: Some(&program),
                    ..Flags::default()
                })
                .expect("a sound configuration")
            };
            let cases = [
                (
                    "open",
                    vec!["80".to_owned(), "8000-8010".to_owned()],
                    Some("80,8000-8010"),
                ),
                ("allow-list", vec!["8080".to_owned()], Some("8080")),
                ("open", Vec::new(), None),
            ];
            for (mode, ports, advertised) in cases {
                let config = config(mode, &ports);
                let hello = reported(&config);
                assert_eq!(hello.capabilities["egress"], mode);
                assert_eq!(
                    hello.capabilities.get("egress-ports").map(String::as_str),
                    advertised,
                    "{mode} {ports:?}"
                );
                let read = NetworkCeiling::from_capabilities(&hello.capabilities);
                assert_eq!(read, Ok(config.ceiling()), "{mode} {ports:?}");
                assert_eq!(hello.validate(), Ok(()));
            }
            assert_eq!(config("open", &[]).ceiling().level, JobNetwork::Open);
        }
    }

    /// Asserts that the capability `egress-target` is `yes` in the hello of an agent whose
    /// ceiling is `allow-list` or `open` (with no target endpoint too: the agent then keeps
    /// the class's list empty) and is not there for the ceiling `none`, and that the hello
    /// still validates. Catches a server that never learns an agent keeps the class's list
    /// apart (and so never sends it a target job), and one that is told so by an agent that
    /// would give such a job the host's list.
    #[cfg(target_os = "linux")]
    #[test]
    fn egress_target_is_reported_under_a_wired_ceiling_only() {
        use crate::egress::Flags;
        let none = reported(&Config::none());
        assert!(!none.capabilities.contains_key(EGRESS_TARGET_CAPABILITY));
        let program = crate::egress::stand_in::StandIn::new("contract-target");
        let program = program.path();
        let target = ["192.0.2.20:443".to_owned()];
        for (mode, target_allow) in [("allow-list", &target[..]), ("open", &[][..])] {
            let config = Config::from_flags(&Flags {
                mode: Some(mode),
                target_allow,
                ip: Some(&program),
                nft: Some(&program),
                nsenter: Some(&program),
                ..Flags::default()
            })
            .expect("a sound configuration");
            let hello = reported(&config);
            assert_eq!(
                hello
                    .capabilities
                    .get(EGRESS_TARGET_CAPABILITY)
                    .map(String::as_str),
                Some("yes"),
                "{mode}"
            );
            assert_eq!(hello.validate(), Ok(()));
        }
        assert_eq!(EGRESS_TARGET_CAPABILITY, "egress-target");
    }

    /// Asserts that `host-jobs` is reported as `true` only by an agent started with
    /// `--allow-host-jobs` (the start check takes it only with the crun runtime), that such
    /// a hello still validates, and that without the flag the key is absent. It catches a
    /// server sent to taint a host whose agent cannot launch the host job, and one never
    /// told that a crun agent can.
    #[test]
    fn host_jobs_is_reported_only_with_the_flag() {
        let mut allowed = reported(&Config::none());
        report_host_jobs(&mut allowed, true);
        assert_eq!(
            allowed
                .capabilities
                .get(HOST_JOBS_CAPABILITY)
                .map(String::as_str),
            Some(FLAG_SET)
        );
        assert_eq!(allowed.validate(), Ok(()));
        let mut refused = reported(&Config::none());
        report_host_jobs(&mut refused, false);
        assert!(!refused.capabilities.contains_key(HOST_JOBS_CAPABILITY));
        assert_eq!(HOST_JOBS_CAPABILITY, "host-jobs");
    }

    /// Asserts that `fuse-jobs` and `fuse-uring` are reported as `true` only by an agent given
    /// `--allow-fuse-jobs` whose probe passed (the second only where io_uring is usable
    /// too), that each failed condition is one exact warning, that a hello that carries them
    /// still validates, and that an agent without the flag reports neither and says nothing
    /// even over a probe that failed. Catches a host that offers the device it cannot give,
    /// and one that is never told its operator's flag did nothing.
    #[test]
    fn fuse_keys_are_reported_only_where_the_flag_and_the_probe_agree() {
        let ok = || Ok(());
        let keys = |hello: &Hello| -> Vec<String> {
            let found = hello.capabilities.keys();
            found
                .filter(|key| key.starts_with("fuse-"))
                .cloned()
                .collect()
        };
        let mut both = reported(&Config::none());
        let env = FuseEnv {
            jobs: ok(),
            uring: ok(),
        };
        assert_eq!(report_fuse(&mut both, true, &env), Vec::<String>::new());
        assert_eq!(keys(&both), ["fuse-jobs", "fuse-uring"]);
        assert_eq!(both.capabilities["fuse-jobs"], FLAG_SET);
        assert_eq!(both.capabilities["fuse-uring"], FLAG_SET);
        assert_eq!(both.validate(), Ok(()));

        let mut no_uring = reported(&Config::none());
        let env = FuseEnv {
            jobs: ok(),
            uring: Err("the fuse module's enable_uring is off".to_owned()),
        };
        assert_eq!(
            report_fuse(&mut no_uring, true, &env),
            [
                "--allow-fuse-jobs: fuse-uring is not reported: the fuse module's enable_uring \
                 is off"
            ]
        );
        assert_eq!(keys(&no_uring), ["fuse-jobs"]);

        let mut old = reported(&Config::none());
        let why = "the kernel is 6.8, below 6.14".to_owned();
        let env = FuseEnv {
            jobs: Err(why.clone()),
            uring: Err(why),
        };
        assert_eq!(
            report_fuse(&mut old, true, &env),
            ["--allow-fuse-jobs: fuse-jobs is not reported: the kernel is 6.8, below 6.14"]
        );
        assert!(keys(&old).is_empty());

        for env in [
            FuseEnv {
                jobs: ok(),
                uring: ok(),
            },
            env,
        ] {
            let mut unasked = reported(&Config::none());
            assert_eq!(report_fuse(&mut unasked, false, &env), Vec::<String>::new());
            assert!(keys(&unasked).is_empty());
        }
        assert_eq!((FUSE_JOBS, FUSE_URING), ("fuse-jobs", "fuse-uring"));
    }

    /// Asserts that `fuse-device` is reported as `true` only by an agent given
    /// `--allow-fuse-device` whose probe passed, and then alone (no `fuse-jobs` nor
    /// `fuse-uring`), that a failed probe is one exact warning and no key, that a hello that
    /// carries it validates, and that an agent without the flag reports nothing and says
    /// nothing even over a probe that failed. Catches a host that offers the device it cannot
    /// give, the device-only flag reporting the capability mode's key, and an operator never
    /// told the flag did nothing.
    #[test]
    fn the_fuse_device_key_is_reported_only_where_the_flag_and_the_probe_agree() {
        let fuse_keys = |hello: &Hello| -> Vec<String> {
            let found = hello.capabilities.keys();
            found
                .filter(|key| key.starts_with("fuse-"))
                .cloned()
                .collect()
        };
        let mut fit = reported(&Config::none());
        assert_eq!(
            report_fuse_device(&mut fit, true, &Ok(())),
            Vec::<String>::new()
        );
        assert_eq!(fuse_keys(&fit), ["fuse-device"]);
        assert_eq!(fit.capabilities["fuse-device"], FLAG_SET);
        assert_eq!(fit.validate(), Ok(()));

        let missing = Err("/dev/fuse: entity not found".to_owned());
        let mut unfit = reported(&Config::none());
        assert_eq!(
            report_fuse_device(&mut unfit, true, &missing),
            ["--allow-fuse-device: fuse-device is not reported: /dev/fuse: entity not found"]
        );
        assert!(fuse_keys(&unfit).is_empty());

        for found in [Ok(()), missing] {
            let mut unasked = reported(&Config::none());
            assert_eq!(
                report_fuse_device(&mut unasked, false, &found),
                Vec::<String>::new()
            );
            assert!(fuse_keys(&unasked).is_empty());
        }
        assert_eq!(FUSE_DEVICE, "fuse-device");
    }

    /// Asserts that `mount-provider.<name>` is reported as `true` for each provider the agent
    /// was given where it reports layered rootfs, and for none where it does not (the kernel
    /// lacks the calls) or where it was given none, and that such a hello validates. Catches
    /// a server told to place a job that names a provider on a host that cannot give the
    /// layer or mount, and a provider the agent was given that its hello never names.
    #[test]
    fn mount_providers_are_reported_only_where_layered_rootfs_is() {
        let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "report-providers");
        let socket = |name: &str| (name.to_owned(), dir.path().join(format!("{name}.sock")));
        let given = [socket("tierstore"), socket("scratch-cache")];
        let providers =
            MountProviders::from_flags(&given, &[], None, UserNames::Passwd(Path::new("/nx")))
                .expect("sound flags");
        let mut layered = reported(&Config::none());
        report_mount_providers(&mut layered, &providers, true);
        let named = |hello: &Hello| -> Vec<String> {
            let keys = hello.capabilities.keys();
            keys.filter(|key| key.starts_with("mount-provider."))
                .cloned()
                .collect()
        };
        assert_eq!(
            named(&layered),
            ["mount-provider.scratch-cache", "mount-provider.tierstore"]
        );
        assert_eq!(layered.capabilities["mount-provider.tierstore"], FLAG_SET);
        assert_eq!(layered.validate(), Ok(()));
        let mut bare = reported(&Config::none());
        report_mount_providers(&mut bare, &providers, false);
        assert!(named(&bare).is_empty());
        let mut none = reported(&Config::none());
        report_mount_providers(&mut none, &MountProviders::default(), true);
        assert!(named(&none).is_empty());
    }
}
