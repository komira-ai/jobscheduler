//! What the agent reads from the host, through recorded program output.

use std::fs;
use std::path::Path;
use std::time::Duration;

use js_agent::{
    APPLE_GPU_CLASS, CommandRunner, FileReader, Platform, Streams, SystemCommands, SystemFiles,
    detect, host_id, machine_id,
};
use rustix::process::{Pid, test_kill_process};

use crate::support::{
    AMD_MAC, COMPRESSOR_CMD, CPU_CMD, IOREG_CMD, MACHINE_ID, MEMINFO, MEMSIZE_CMD, NVIDIA_CMD,
    NVIDIA_MIXED, PLATFORM_UUID, PROFILER_CMD, Scratch, linux_host, mac_host, platform,
    run_scripted,
};

/// Asserts that the recorded `nvidia-smi` output of a two-A100 host gives two GPUs, a
/// class derived from the model, one device each with memory in bytes, and the CPU and
/// memory figures of the other probes. It catches a parser that reads MiB as bytes, one
/// that loses a device, and a class that is not a valid class text.
#[test]
fn nvidia_csv_gives_devices_and_a_class() {
    let host = linux_host();
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.cpu_millis, 8000);
    assert_eq!(found.memory_bytes, 32 * 1024 * 1024 * 1024);
    assert_eq!(found.gpus.count, 2);
    assert_eq!(found.gpus.class.as_deref(), Some("nvidia-a100-sxm4-80gb"));
    assert_eq!(found.gpus.devices.len(), 2);
    assert_eq!(found.gpus.devices[1].index, 1);
    assert_eq!(found.gpus.devices[1].memory_bytes, 81920 * 1024 * 1024);
    assert!(found.warnings.is_empty());
}

/// Asserts the host's swap size: `SwapTotal` of `/proc/meminfo` in bytes on Linux (0 for a host
/// with no swap), none when the file has no such line, and none on a Mac even when the file
/// reads; never a warning; and that the hello the agent sends carries it as `swap_bytes`, with no
/// key when there is none. Catches kibibytes sent as bytes, a missing line read as 0 (which
/// would say a host has no swap when it did not tell), and a figure lost between the facts and
/// the hello.
#[test]
fn the_swap_size_is_swaptotal_and_the_hello_carries_it() {
    let mut host = linux_host();
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.swap_bytes, None);
    let replies = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &host, replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert!(sent.borrow()[0].1.get("swap_bytes").is_none());

    let swap = format!("{MEMINFO}SwapTotal:      33554432 kB\nSwapFree:       33554432 kB\n");
    host.files = host.files.with("/proc/meminfo", &swap);
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.swap_bytes, Some(32 << 30));
    assert!(found.warnings.is_empty(), "{:?}", found.warnings);
    let replies = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &host, replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert_eq!(
        sent.borrow()[0].1["swap_bytes"],
        serde_json::json!(32_u64 << 30)
    );

    host.files = host.files.with(
        "/proc/meminfo",
        &format!("{MEMINFO}SwapTotal:              0 kB\n"),
    );
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.swap_bytes, Some(0));

    let mut mac = mac_host();
    mac.files = mac.files.with("/proc/meminfo", &swap);
    let found = detect(&mac.platform, &mac.commands, &mac.files, mac.metal).unwrap();
    assert_eq!(found.swap_bytes, None);
}

/// Asserts whether zswap is on: `Y` of `/sys/module/zswap/parameters/enabled` is on and `N` is
/// off (the text trimmed, either case), a missing file, an empty file and any other text leave it
/// absent, and a Mac's agent reports none even when the file reads; never a warning; and that the
/// hello carries it as `zswap`, with no key when there is none. It catches `N` read as on, an
/// unreadable file read as off (which would say zswap is off when the host did not tell), a Mac
/// reading a Linux file, and a figure lost between the facts and the hello.
#[test]
fn zswap_is_the_enabled_parameter_and_the_hello_carries_it() {
    let path = "/sys/module/zswap/parameters/enabled";
    let mut host = linux_host();
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.zswap, None);
    let replies = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &host, replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert!(sent.borrow()[0].1.get("zswap").is_none());

    for (text, expected) in [
        ("Y\n", Some(true)),
        ("y", Some(true)),
        ("N\n", Some(false)),
        ("n", Some(false)),
        ("", None),
        ("maybe\n", None),
        ("YN", None),
    ] {
        host.files = host.files.with(path, text);
        let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        assert_eq!(found.zswap, expected, "{text:?}");
        assert!(found.warnings.is_empty(), "{:?}", found.warnings);
    }

    for (text, wire) in [("Y\n", true), ("N\n", false)] {
        host.files = host.files.with(path, text);
        let replies = vec![crate::support::welcome(1)];
        let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &host, replies, 1);
        assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
        assert_eq!(sent.borrow()[0].1["zswap"], serde_json::json!(wire));
    }

    let mut mac = mac_host();
    mac.files = mac.files.with(path, "Y\n");
    let found = detect(&mac.platform, &mac.commands, &mac.files, mac.metal).unwrap();
    assert_eq!(found.zswap, None);
}

/// Asserts whether a Mac's compressor and swap are active: the two readings `sysctl -n` prints
/// (`1\n1\n`) are on, either reading 0 is off, and an empty reply, one line, three lines, a
/// number other than 0 and 1, and a failed run (an unknown oid) leave it absent, never with a
/// warning; that the hello carries it as `compressor` (false included), with no key when there is
/// none; and that a Linux
/// host never runs the probe and reports none. It catches one reading taken for both, an unknown
/// oid read as off (which would say the compressor is off when the Mac did not tell), a Linux
/// host running a Mac's command, and a figure lost between the facts and the hello.
#[test]
fn the_mac_compressor_is_the_compressor_and_swap_config_and_the_hello_carries_it() {
    let replies: [(Result<&str, &str>, Option<bool>); 9] = [
        (Ok("1\n1\n"), Some(true)),
        (Ok("1\n0\n"), Some(false)),
        (Ok("0\n1\n"), Some(false)),
        (Ok("0\n0\n"), Some(false)),
        (Ok(""), None),
        (Ok("1\n"), None),
        (Ok("2\n1\n"), None),
        (Ok("1\n1\n1\n"), None),
        (Err("sysctl: unknown oid"), None),
    ];
    for (reply, expected) in replies {
        let mut mac = mac_host();
        mac.commands = mac.commands.with(COMPRESSOR_CMD, reply);
        let found = detect(&mac.platform, &mac.commands, &mac.files, mac.metal).unwrap();
        assert_eq!(found.compressor, expected, "{reply:?}");
        assert!(found.warnings.is_empty(), "{:?}", found.warnings);
        let welcomes = vec![crate::support::welcome(1)];
        let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &mac, welcomes, 1);
        assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
        let hello = sent.borrow()[0].1.clone();
        match expected {
            Some(wire) => assert_eq!(hello["compressor"], serde_json::json!(wire), "{reply:?}"),
            None => assert!(hello.get("compressor").is_none(), "{reply:?}"),
        }
    }

    let linux = linux_host();
    let found = detect(&linux.platform, &linux.commands, &linux.files, linux.metal).unwrap();
    assert_eq!(found.compressor, None);
    assert!(
        !linux
            .commands
            .ran
            .borrow()
            .iter()
            .any(|line| line.contains("vm.compressor"))
    );
    let welcomes = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &linux, welcomes, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert!(sent.borrow()[0].1.get("compressor").is_none());
    assert!(
        !linux
            .commands
            .ran
            .borrow()
            .iter()
            .any(|line| line.contains("vm.compressor"))
    );
}

/// Asserts that the agent reports the alias table's family (`nvidia-a100`), the class it
/// read as the variant spelling, the count, and the least memory of any device as the
/// memory per device: two identical A100-SXM4-80GB lines of 81920 and 81000 MiB report
/// 81000 MiB, and the hello it sends says the same. A different model on one line still
/// refuses. It catches a memory that is summed, taken from the largest device or the
/// first, a class sent without its family, and a mixed host that is let through.
#[test]
fn the_agent_reports_the_family_the_variant_and_the_minimum_memory() {
    const MIB: u64 = 1024 * 1024;
    let unequal = "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA A100-SXM4-80GB, 81920
1, GPU-77a0c2d4-5e19-4b3f-8c66-0d9e1f2a3b02, NVIDIA A100-SXM4-80GB, 81000
";
    let mut host = linux_host();
    host.commands = host.commands.with(NVIDIA_CMD, Ok(unequal));
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    let reported = found.gpus.accelerator().unwrap();
    assert_eq!(reported.vendor, "nvidia");
    assert_eq!(reported.model, "nvidia-a100");
    assert_eq!(
        reported.variant_spelling.as_deref(),
        Some("nvidia-a100-sxm4-80gb")
    );
    assert_eq!(reported.count, 2);
    assert_eq!(reported.memory_per_device_bytes, Some(81000 * MIB));

    let replies = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &host, replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert_eq!(
        sent.borrow()[0].1["shape"]["accelerator"],
        serde_json::json!({
            "vendor": "nvidia",
            "model": "nvidia-a100",
            "variant_spelling": "nvidia-a100-sxm4-80gb",
            "count": 2,
            "memory_per_device_bytes": 81000 * MIB,
        })
    );

    let mut mixed = linux_host();
    mixed.commands = mixed.commands.with(NVIDIA_CMD, Ok(NVIDIA_MIXED));
    let found = detect(&mixed.platform, &mixed.commands, &mixed.files, mixed.metal).unwrap();
    assert_eq!(found.gpus, js_agent::Gpus::none());
    assert_eq!(found.gpus.accelerator(), None);
    assert!(
        found.warnings[0].contains("more than one model"),
        "{:?}",
        found.warnings
    );
}

/// Asserts that `--gpu-class nvidia-a100-sxm4-80gb` goes through the alias table like a
/// name read from the driver: on a host whose devices print as H100s, the hello reports
/// the A100 family with the override text as the variant spelling, and the memory is still
/// the least the devices measured. It catches an override that is sent as a bare class
/// with no family, or one that keeps the detected model.
#[test]
fn the_override_flag_goes_through_the_table() {
    const MIB: u64 = 1024 * 1024;
    let h100s = "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA H100 80GB HBM3, 81559
1, GPU-88b1d3e5-6f2a-4c40-9d77-1e0f2a3b4c03, NVIDIA H100 80GB HBM3, 81559
";
    let mut host = linux_host();
    host.commands = host.commands.with(NVIDIA_CMD, Ok(h100s));
    let flags = ["--host-id", "fine", "--gpu-class", "nvidia-a100-sxm4-80gb"];
    let replies = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&flags, &host, replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    let shape = sent.borrow()[0].1["shape"].clone();
    assert_eq!(shape["gpu_class"], "nvidia-a100-sxm4-80gb");
    assert_eq!(
        shape["accelerator"],
        serde_json::json!({
            "vendor": "nvidia",
            "model": "nvidia-a100",
            "variant_spelling": "nvidia-a100-sxm4-80gb",
            "count": 2,
            "memory_per_device_bytes": 81559 * MIB,
        })
    );
}

/// Asserts that `nvidia-smi` printing nothing (a driver and no device) offers no GPU and
/// no warning: nothing failed.
#[test]
fn no_nvidia_output_is_no_gpu_without_a_warning() {
    let mut host = linux_host();
    host.commands = host.commands.with(NVIDIA_CMD, Ok("\n"));
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!((found.gpus.count, found.gpus.class), (0, None));
    assert!(found.warnings.is_empty());
}

/// Asserts that a GPU probe that fails (the program is absent, exits non-zero, or prints
/// what the parser cannot read) reports `gpus` 0 with no class and no device, and one
/// warning that says the probe failed. It catches a probe failure that aborts the agent,
/// one that keeps a half-read GPU, and one that fails silently.
#[test]
fn gpu_probe_failure_reports_zero_and_warns() {
    let bad_outputs = [
        ("absent program", Err("nvidia-smi: not found")),
        ("wrong field count", Ok("0, GPU-1, NVIDIA A100\n")),
        (
            "index is no number",
            Ok("x, GPU-1, NVIDIA A100-SXM4-80GB, 81920\n"),
        ),
        (
            "memory is no number",
            Ok("0, GPU-1, NVIDIA A100-SXM4-80GB, lots\n"),
        ),
        ("two models", Ok(NVIDIA_MIXED)),
        ("model with no letter", Ok("0, GPU-1, ---, 81920\n")),
    ];
    for (why, output) in bad_outputs {
        let mut host = linux_host();
        host.commands = host.commands.with(NVIDIA_CMD, output);
        let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        assert_eq!(found.gpus, js_agent::Gpus::none(), "{why}");
        assert_eq!(found.warnings.len(), 1, "{why}");
        assert!(found.warnings[0].starts_with("GPU probe failed ("), "{why}");
    }
    let bad_profiles = [
        ("absent program", Err("system_profiler: not found")),
        ("not JSON", Ok("Graphics/Displays:\n")),
        ("no adapter list", Ok("{\"SPHardwareDataType\": []}")),
    ];
    for (why, output) in bad_profiles {
        let mut host = mac_host();
        host.commands = host.commands.with(PROFILER_CMD, output);
        let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        assert_eq!(found.gpus, js_agent::Gpus::none(), "{why}");
        assert_eq!(found.warnings.len(), 1, "{why}");
    }
}

/// The same failure seen from the program: the hello it sends says `gpus` 0 and stderr
/// carries the warning.
#[test]
fn a_failed_probe_shows_in_the_hello_and_on_stderr() {
    let mut host = linux_host();
    host.commands = host.commands.with(NVIDIA_CMD, Err("nvidia-smi: not found"));
    let replies = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&["--host-id", "gpu-less"], &host, replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert!(ran.err.contains("js-agent: warning: GPU probe failed"));
    let hello = &sent.borrow()[0].1;
    assert_eq!(hello["shape"]["gpus"], 0);
    assert_eq!(hello["gpu_devices"], serde_json::json!([]));
    assert!(hello["shape"].get("gpu_class").is_none());
}

/// Asserts that an Apple silicon Mac reports one GPU of class `apple-m`, with no device
/// list (the probe reads no identity), and that nvidia-smi is never started on a Mac. It
/// catches a Mac host offered as GPU-less, and the wrong probe running.
#[test]
fn an_apple_gpu_is_one_gpu_of_class_apple_m() {
    let host = mac_host();
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.cpu_millis, 10_000);
    assert_eq!(found.memory_bytes, 16 * 1024 * 1024 * 1024);
    assert_eq!(found.gpus.count, 1);
    assert_eq!(found.gpus.class.as_deref(), Some(APPLE_GPU_CLASS));
    assert!(found.gpus.devices.is_empty());
    let apple = found.gpus.accelerator().unwrap();
    assert_eq!(
        (apple.vendor.as_str(), apple.model.as_str(), apple.count),
        ("apple", "apple-m", 1)
    );
    assert_eq!(
        (apple.variant_spelling, apple.memory_per_device_bytes),
        (None, None)
    );
    assert!(found.warnings.is_empty());
    let ran = host.commands.ran.borrow();
    assert!(!ran.iter().any(|line| line.contains("nvidia-smi")));
}

/// Asserts that every helper program the agent starts is named by an absolute path in a
/// system directory, on both platforms, for the facts and for the machine id: none is
/// looked up on the `PATH` the agent inherited, where a directory the operator does not
/// control could put a program of the same name first. It catches a bare program name.
#[test]
fn helpers_are_started_by_absolute_path() {
    for host in [linux_host(), mac_host()] {
        detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        machine_id(&host.platform, &host.commands, &host.files).ok();
        let ran = host.commands.ran.borrow();
        assert!(!ran.is_empty());
        for line in ran.iter() {
            let program = line.split(' ').next().unwrap();
            let system = program.starts_with("/usr/bin/") || program.starts_with("/usr/sbin/");
            assert!(system, "{line}");
        }
    }
}

/// Asserts that a probe the runner gave up on (it never answered, or printed more than
/// the cap) is a failed GPU probe like any other: no GPU, one warning that says so, and
/// the start goes on. The runner's own bounds are tested against real processes below.
#[test]
fn a_probe_the_runner_gave_up_on_offers_no_gpu() {
    for why in [
        "/usr/bin/nvidia-smi: timed out after 10s",
        "/usr/bin/nvidia-smi: printed more than 16384 bytes",
    ] {
        let mut host = linux_host();
        host.commands = host.commands.with(NVIDIA_CMD, Err(why));
        let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        assert_eq!(found.gpus, js_agent::Gpus::none(), "{why}");
        assert_eq!(found.warnings.len(), 1, "{why}");
        assert!(found.warnings[0].contains(why), "{why}");
    }
}

/// Asserts that a stop request that comes while a probe is hung is not lost: the probe
/// gives up, the agent warns and says hello, and the first wait ends with the stop, so the
/// agent announces the drain and exits 0. It catches a start that ignores a stop request
/// until the server has been reached for good.
#[test]
fn a_stop_after_a_probe_that_gave_up_still_stops_the_agent() {
    let mut host = linux_host();
    host.commands = host
        .commands
        .with(NVIDIA_CMD, Err("/usr/bin/nvidia-smi: timed out after 10s"));
    let replies = vec![crate::support::welcome(1), crate::support::beat_ok()];
    let (ran, sent, waits) = run_scripted(&["--host-id", "wedged"], &host, replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert!(ran.err.contains("warning: GPU probe failed"), "{}", ran.err);
    assert!(ran.err.contains("draining: the server was told"));
    assert_eq!(waits.len(), 1);
    assert_eq!(sent.borrow().len(), 2);
}

/// Asserts that GPU text the wire would refuse (a model or uuid over the cap, a control
/// character) drops the GPUs with one warning instead of ending the agent with status 2:
/// the hello offers no GPU, no device and no class, keeps the CPU and memory, and stderr
/// says the GPU facts were not acceptable. It catches a host that cannot register because
/// its driver printed a long or odd name.
#[test]
fn gpu_text_the_wire_refuses_drops_the_gpus_with_a_warning() {
    let long = "x".repeat(129);
    let cases = [
        ("long model", format!("0, GPU-1, NVIDIA {long}, 81920\n")),
        (
            "long uuid",
            format!("0, GPU-{long}, NVIDIA A100-SXM4-80GB, 81920\n"),
        ),
        (
            "control character",
            "0, GPU-\u{1b}[2J, NVIDIA A100-SXM4-80GB, 81920\n".to_owned(),
        ),
    ];
    for (why, output) in cases {
        let mut host = linux_host();
        host.commands = host.commands.with(NVIDIA_CMD, Ok(&output));
        let replies = vec![crate::support::welcome(1)];
        let (ran, sent, _) = run_scripted(&["--host-id", "odd-gpu"], &host, replies, 1);
        assert_eq!(ran.status(), crate::support::code(0), "{why}: {}", ran.err);
        let warning = "js-agent: warning: GPU probe failed (the wire refuses the GPU facts: ";
        assert!(ran.err.contains(warning), "{why}: {}", ran.err);
        assert!(ran.err.contains("offering no GPU"), "{why}: {}", ran.err);
        assert!(!ran.err.contains('\u{1b}') && !ran.err.contains(&long));
        let hello = &sent.borrow()[0].1;
        assert_eq!(hello["shape"]["gpus"], 0, "{why}");
        assert_eq!(hello["gpu_devices"], serde_json::json!([]), "{why}");
        assert!(hello["shape"].get("gpu_class").is_none(), "{why}");
        assert_eq!(hello["shape"]["cpu_millis"], 8000, "{why}");
    }
}

/// Asserts that dropping the GPUs is only for GPU facts the driver printed: a hello that
/// is refused for another reason (the host id, or the class the operator named with
/// `--gpu-class`) still ends the agent with status 2 and that reason, and says nothing
/// about dropping GPUs; GPU facts the wire accepts are kept. It catches a check that
/// swallows a mistake of the operator's as a warning.
#[test]
fn gpus_are_dropped_only_when_they_are_the_fault() {
    let (ran, sent, _) = run_scripted(&["--host-id", "Not Valid"], &linux_host(), vec![], 1);
    assert_eq!(ran.status(), crate::support::code(2), "{}", ran.err);
    assert!(ran.err.contains("host_id"), "{}", ran.err);
    assert!(!ran.err.contains("GPU"), "{}", ran.err);
    assert!(sent.borrow().is_empty());

    let flags = ["--host-id", "fine", "--gpu-class", "Not A Class"];
    let (ran, sent, _) = run_scripted(&flags, &linux_host(), vec![], 1);
    assert_eq!(ran.status(), crate::support::code(2), "{}", ran.err);
    assert!(ran.err.contains("shape.gpu_class"), "{}", ran.err);
    assert!(!ran.err.contains("GPU"), "{}", ran.err);
    assert!(sent.borrow().is_empty());

    let replies = vec![crate::support::welcome(1)];
    let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &linux_host(), replies, 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert!(!ran.err.contains("GPU"), "{}", ran.err);
    assert_eq!(sent.borrow()[0].1["shape"]["gpus"], 2);
}

/// Asserts that a Mac whose only GPU is another vendor's offers none, without a warning:
/// the probe worked, the Mac has no Apple GPU.
#[test]
fn a_mac_with_an_amd_gpu_offers_none() {
    let mut host = mac_host();
    host.commands = host.commands.with(PROFILER_CMD, Ok(AMD_MAC));
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!((found.gpus.count, found.gpus.class), (0, None));
    assert!(found.warnings.is_empty());
}

/// Asserts that the figures the agent cannot guess fail the start naming what failed:
/// the CPU count, and memory on both platforms.
#[test]
fn missing_cpu_or_memory_facts_are_errors() {
    let cases = [
        (
            linux_host().commands.with(CPU_CMD, Ok("many\n")),
            linux_host(),
            "cannot count the CPUs: getconf did not print a number",
        ),
        (
            linux_host().commands,
            {
                let mut host = linux_host();
                host.files = Default::default();
                host
            },
            "cannot size memory: /proc/meminfo: No such file or directory",
        ),
        (
            linux_host().commands,
            {
                let mut host = linux_host();
                host.files = host.files.with("/proc/meminfo", "MemFree: 1 kB\n");
                host
            },
            "cannot size memory: /proc/meminfo has no MemTotal",
        ),
        (
            linux_host().commands,
            {
                let mut host = linux_host();
                host.files = host.files.with("/proc/meminfo", "MemTotal: lots kB\n");
                host
            },
            "cannot size memory: MemTotal did not print a number",
        ),
        (
            mac_host()
                .commands
                .with(MEMSIZE_CMD, Err("sysctl: not found")),
            mac_host(),
            "cannot size memory: sysctl: not found",
        ),
    ];
    for (commands, mut host, expected) in cases {
        host.commands = commands;
        let said = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap_err();
        assert_eq!(said, expected);
    }
}

/// Asserts that a host without `getconf` is still counted, by the standard library, with
/// a warning that names the failure and the stand-in, on both platforms and in the text
/// the program prints (a `getconf` that prints no number stays an error, see
/// `missing_cpu_or_memory_facts_are_errors`). It catches a start that fails on a minimal
/// image, and a fallback that is silent.
#[test]
fn a_missing_getconf_falls_back_to_the_standard_count_with_a_warning() {
    let counted = std::thread::available_parallelism().unwrap().get() as u64;
    let note = "getconf: not found; counted the CPUs with the standard library instead";
    for mut host in [linux_host(), mac_host()] {
        host.commands = host.commands.with(CPU_CMD, Err("getconf: not found"));
        let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        assert_eq!(found.cpu_millis, counted * 1000);
        assert_eq!(found.warnings, [note]);
    }
    let mut host = linux_host();
    host.commands = host.commands.with(CPU_CMD, Err("getconf: not found"));
    let (ran, sent, _) = run_scripted(&[], &host, vec![crate::support::welcome(1)], 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    assert!(
        ran.err.contains(&format!("js-agent: warning: {note}")),
        "{}",
        ran.err
    );
    assert_eq!(sent.borrow()[0].1["shape"]["cpu_millis"], counted * 1000);
}

/// Asserts the machine id comes from `/etc/machine-id` on Linux and from the platform
/// UUID that `ioreg` prints on a Mac, and that an empty file, a missing file and output
/// without the UUID are errors.
#[test]
fn the_machine_id_is_read_per_platform() {
    let linux = linux_host();
    let id = machine_id(&linux.platform, &linux.commands, &linux.files).unwrap();
    assert_eq!(id, MACHINE_ID);
    let mac = mac_host();
    let id = machine_id(&mac.platform, &mac.commands, &mac.files).unwrap();
    assert_eq!(id, PLATFORM_UUID);

    let mut empty = linux_host();
    empty.files = empty.files.with("/etc/machine-id", "\n");
    let said = machine_id(&empty.platform, &empty.commands, &empty.files).unwrap_err();
    assert_eq!(said, "/etc/machine-id is empty");
    let mut none = linux_host();
    none.files = Default::default();
    assert!(machine_id(&none.platform, &none.commands, &none.files).is_err());

    let mut silent = mac_host();
    silent.commands = silent.commands.with(IOREG_CMD, Ok("+-o Root\n"));
    let said = machine_id(&silent.platform, &silent.commands, &silent.files).unwrap_err();
    assert_eq!(said, "ioreg printed no IOPlatformUUID");
    let mut down = mac_host();
    down.commands = down.commands.with(IOREG_CMD, Err("ioreg: not found"));
    assert!(machine_id(&down.platform, &down.commands, &down.files).is_err());
}

/// Asserts that the default host id is a salted hash of the machine id and never the
/// machine id: the id is `h-` and 32 lower case hex digits, the same machine gives the
/// same id, another machine another, and the raw id appears nowhere in it or in the hello
/// the program sends. It catches an id that leaks the machine id, one that is not a valid
/// host id, and one that changes from run to run.
#[test]
fn host_id_is_hashed_not_raw() {
    let id = host_id(MACHINE_ID);
    assert_eq!(id.len(), 34);
    assert!(id.starts_with("h-"));
    assert!(
        id[2..]
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    );
    assert!(!id.contains(MACHINE_ID));
    assert_eq!(id, host_id(MACHINE_ID));
    assert_ne!(id, host_id("another-machine"));

    let (ran, sent, _) = run_scripted(&[], &linux_host(), vec![crate::support::welcome(1)], 1);
    assert_eq!(ran.status(), crate::support::code(0), "{}", ran.err);
    let hello = sent.borrow()[0].1.clone();
    assert_eq!(hello["host_id"], id);
    assert!(!hello.to_string().contains(MACHINE_ID));
    assert!(!ran.err.contains(MACHINE_ID));
}

/// The real runner and reader: a program that succeeds, one that exits non-zero, one that
/// is absent, a file that exists and one that does not. The error of a failed program
/// names it and prints none of its output.
#[test]
fn the_system_runner_and_reader_report_success_and_failure() {
    let runner = SystemCommands::default();
    let printed = runner.run("echo", &["recorded"]).unwrap();
    assert_eq!(printed, "recorded\n");
    let failed = runner.run("false", &[]).unwrap_err();
    assert!(failed.starts_with("false: "), "{failed}");
    let absent = runner.run("js-agent-no-such-program", &[]).unwrap_err();
    assert!(absent.starts_with("js-agent-no-such-program: "), "{absent}");

    let own = concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml");
    assert!(SystemFiles.read(own).unwrap().contains("js-agent"));
    let said = SystemFiles.read("/nonexistent/js-agent").unwrap_err();
    assert!(said.starts_with("/nonexistent/js-agent: "), "{said}");
}

/// The real reader's link and device: a symbolic link reads as its target (and not as the
/// file it points at), a missing path is an error naming it, and the device is the one the
/// file system reports for a file and for a directory, the same for two paths of one
/// directory. It catches a reader that follows the link, or answers for another path.
#[test]
fn the_system_reader_reads_a_link_and_a_device() {
    let dir = Scratch::new("facts-link-device");
    let target = dir.path("target");
    fs::write(&target, "x").unwrap();
    let link = dir.path("link");
    std::os::unix::fs::symlink("pid:[4026531836]", &link).unwrap();
    assert_eq!(
        SystemFiles.link(link.to_str().unwrap()),
        Ok("pid:[4026531836]".to_owned())
    );
    let said = SystemFiles.link("/nonexistent/js-agent").unwrap_err();
    assert!(said.starts_with("/nonexistent/js-agent: "), "{said}");

    let dev = std::os::unix::fs::MetadataExt::dev(&fs::metadata(&target).unwrap());
    assert_eq!(SystemFiles.device(&target), Ok(dev));
    assert_eq!(SystemFiles.device(&dir.path("")), Ok(dev));
    let said = SystemFiles
        .device(Path::new("/nonexistent/js-agent"))
        .unwrap_err();
    assert!(said.starts_with("/nonexistent/js-agent: "), "{said}");
}

/// The pid a probe script wrote to `file` before it blocked.
fn pid_in(file: &Path) -> Pid {
    let text = fs::read_to_string(file).unwrap();
    Pid::from_raw(text.trim().parse().unwrap()).unwrap()
}

/// Runs `script` under `sh` with `file` as `$0`, so the script can say its pid.
fn run_script(runner: &SystemCommands, script: &str, file: &Path) -> Result<String, String> {
    runner.run("sh", &["-c", script, file.to_str().unwrap()])
}

/// Asserts that a probe that never exits is given up on: the runner reports that it timed
/// out (the agent then offers no GPU), and the process is gone when it returns, killed by
/// its pid and collected, so no wedged helper is left behind. The probe is a shell that
/// says its pid and then sleeps for much longer than the test runs. It catches a runner
/// that waits for ever, and one that stops waiting but leaves the process running.
#[test]
fn a_probe_that_never_answers_is_killed_and_collected() {
    let dir = Scratch::new("probe_timeout");
    let file = dir.path("pid");
    let runner = SystemCommands::bounded(Duration::from_secs(1), 4096);
    let said = run_script(&runner, "echo $$ > \"$0\"; exec sleep 30", &file).unwrap_err();
    assert_eq!(said, "sh: timed out after 1s");
    assert!(test_kill_process(pid_in(&file)).is_err(), "still running");
}

/// The same for a probe that closes its output and then hangs: the output is complete
/// but the exit never comes.
#[test]
fn a_probe_that_prints_and_then_hangs_is_killed_and_collected() {
    let dir = Scratch::new("probe_hang");
    let file = dir.path("pid");
    let runner = SystemCommands::bounded(Duration::from_secs(1), 4096);
    let script = "echo $$ > \"$0\"; echo partial; exec >&-; exec sleep 30";
    let said = run_script(&runner, script, &file).unwrap_err();
    assert_eq!(said, "sh: timed out after 1s");
    assert!(test_kill_process(pid_in(&file)).is_err(), "still running");
}

/// Asserts that output over the cap ends the probe at once and is a failure: the error
/// says how much was allowed, the process (which would otherwise block on a full pipe or
/// run on) is killed and collected, and not more than the cap plus one byte is ever read
/// into memory. It also pins the edge: exactly the cap is accepted. The limit is an hour,
/// so the outcome does not depend on time.
#[test]
fn a_probe_that_prints_too_much_is_killed_and_collected() {
    let dir = Scratch::new("probe_oversize");
    let file = dir.path("pid");
    let runner = SystemCommands::bounded(Duration::from_secs(3600), 1024);
    let script = "echo $$ > \"$0\"; head -c 100000 /dev/zero; exec sleep 30";
    let said = run_script(&runner, script, &file).unwrap_err();
    assert_eq!(said, "sh: printed more than 1024 bytes");
    assert!(test_kill_process(pid_in(&file)).is_err(), "still running");

    let edge = SystemCommands::bounded(Duration::from_secs(3600), 5);
    assert_eq!(edge.run("printf", &["abcde"]).unwrap(), "abcde");
    let said = edge.run("printf", &["abcdef"]).unwrap_err();
    assert_eq!(said, "printf: printed more than 5 bytes");
}

/// Asserts that the cap is enforced while the output is read: a program that prints
/// without end (`/usr/bin/yes`, which never exits and never closes its output) is refused
/// as too chatty, not as timed out, and its process is gone when the runner returns. The
/// limit is far above the time the refusal takes, so a runner that reads without a bound
/// (and so never sees the cap) ends by the limit and fails the message check. It catches
/// an unbounded read.
#[test]
fn a_probe_that_prints_without_end_is_refused_at_the_cap() {
    let dir = Scratch::new("probe_endless");
    let file = dir.path("pid");
    let runner = SystemCommands::bounded(Duration::from_secs(5), 1024);
    let said = run_script(&runner, "echo $$ > \"$0\"; exec /usr/bin/yes", &file).unwrap_err();
    assert_eq!(said, "sh: printed more than 1024 bytes");
    assert!(test_kill_process(pid_in(&file)).is_err(), "still running");
}

/// The runner the program uses is bounded by default: a program that prints a megabyte
/// is refused instead of read into memory.
#[test]
fn the_default_runner_caps_what_a_probe_may_print() {
    let said = SystemCommands::default()
        .run("head", &["-c", "1000000", "/dev/zero"])
        .unwrap_err();
    assert_eq!(said, "head: printed more than 16384 bytes");
}

/// The platform of this build names a non-empty OS and architecture.
#[test]
fn the_current_platform_is_named() {
    let here = Platform::current();
    assert!(!here.os.is_empty() && !here.arch.is_empty());
    assert_eq!(platform("linux", "x86_64").os, "linux");
}

/// Asserts that a runner that does not read the second stream says so and returns no
/// streams, rather than an empty standard error. It catches a default that answers `Ok`
/// with nothing, which would be taken for a job that printed nothing on stderr.
#[test]
fn a_runner_without_streams_says_so() {
    let said = crate::support::FakeCommands::default().run_streams(
        "p",
        &[],
        &[],
        10,
        Duration::from_secs(1),
    );
    assert_eq!(
        said,
        Err("p: this runner reads no standard error".to_owned())
    );
}

/// Asserts that the real runner reads both streams of a program in a process group of its
/// own (the grouped runner), and that a program that cannot be started is an error naming
/// it. It catches a grouped runner that loses a stream and a spawn failure reported as an
/// empty success. (It is here and not in the crate's unit tests so that the copy of the
/// code the coverage ratchet measures through this binary reaches it alone.)
#[test]
fn the_system_runner_reads_both_streams_grouped_and_names_a_spawn_failure() {
    let runner = SystemCommands::grouped(Duration::from_secs(10), 1024);
    let script = ["-c", "echo out; echo err >&2"];
    let got = runner.run_streams("/bin/sh", &script, &[], 100, Duration::from_secs(10));
    let want = Streams {
        stdout: b"out\n".to_vec(),
        stderr: b"err\n".to_vec(),
        dropped: false,
    };
    assert_eq!(got, Ok(want));
    let missing = "/nonexistent/js-agent-test";
    let err = runner
        .run_streams(missing, &[], &[], 10, Duration::from_secs(10))
        .unwrap_err();
    assert!(err.starts_with(missing), "{err}");
}

/// Asserts the real tmpfs probe: `/proc` (procfs) is not a tmpfs, and a path that does not
/// exist is an error naming it. It catches a probe that answers "yes" for any file system
/// (secrets on a disk) and one that swallows a failure. The tmpfs-yes answer is not
/// asserted: no tmpfs path is guaranteed in CI.
#[cfg(target_os = "linux")]
#[test]
fn the_real_tmpfs_probe_says_no_for_procfs_and_errs_for_a_missing_path() {
    use js_agent::{FileReader, SystemFiles};
    assert_eq!(SystemFiles.is_tmpfs(Path::new("/proc")), Ok(false));
    let why = SystemFiles
        .is_tmpfs(Path::new("/no/such/path-for-js-agent"))
        .unwrap_err();
    assert!(why.starts_with("/no/such/path-for-js-agent: "), "{why}");
}
