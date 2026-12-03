//! A Mac's GPUs when `system_profiler` lists no Apple one: the Metal devices whose name begins
//! with `Apple` count instead, as in a macOS virtual machine, where `system_profiler` lists no
//! display adapter and Metal lists the one `Apple Paravirtual device`.

use js_agent::update_hook::host_facts;
use js_agent::{APPLE_GPU_CLASS, Gpus, detect};

use crate::support::{
    AMD_MAC, APPLE_M2, NVIDIA_CMD, PROFILER_CMD, code, linux_host, mac_host, run_scripted, welcome,
};

/// `system_profiler SPDisplaysDataType -json` in a macOS virtual machine: no display adapter.
const NO_ADAPTER: &str = "{\"SPDisplaysDataType\" : []}";

fn paravirtual() -> Vec<String> {
    vec!["Apple Paravirtual device".to_owned()]
}

/// Asserts that a Mac whose `system_profiler` lists no display adapter and whose Metal lists the
/// `Apple Paravirtual device` reports one GPU of class `apple-m` (accelerator `apple`/`apple-m`,
/// no device list, no warning); that the hello the agent sends says the same; and that the
/// update hook's line of the host's facts carries it. It catches a macOS virtual machine
/// offered as GPU-less while its jobs can use Metal, and an update hook that reads the GPUs by
/// another rule than the agent.
#[test]
fn a_mac_whose_profiler_lists_no_adapter_offers_its_apple_metal_device() {
    let mut host = mac_host();
    host.commands = host.commands.with(PROFILER_CMD, Ok(NO_ADAPTER));
    host.metal = paravirtual;
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(
        found.gpus,
        Gpus {
            count: 1,
            class: Some(APPLE_GPU_CLASS.to_owned()),
            devices: Vec::new(),
        }
    );
    let apple = found.gpus.accelerator().unwrap();
    assert_eq!(
        (apple.vendor.as_str(), apple.model.as_str(), apple.count),
        ("apple", "apple-m", 1)
    );
    assert_eq!(found.warnings, Vec::<String>::new());

    let (ran, sent, _) = run_scripted(&["--host-id", "vm"], &host, vec![welcome(1)], 1);
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    let hello = &sent.borrow()[0].1;
    assert_eq!(hello["shape"]["gpus"], 1);
    assert_eq!(hello["shape"]["gpu_class"], APPLE_GPU_CLASS);

    let line = host_facts(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(
        line,
        format!(
            "os=macos arch=aarch64 os_version=26 cpu_millis=10000 memory_bytes=17179869184 gpus=1 \
             gpu_class={APPLE_GPU_CLASS} gpu_devices= xcode="
        )
    );
}

/// Asserts the boundaries of the Metal count on a Mac, each with no warning: Metal is asked only
/// when `system_profiler` counts no Apple GPU, so a Mac whose `system_profiler` lists its Apple
/// M2 Pro and whose Metal lists it too has one GPU, not two; only names beginning with `Apple`
/// count, so a Mac whose only GPUs are AMD's and Intel's has none; each Apple device counts,
/// so two have two; and a Mac where neither lists a GPU has none. It catches a GPU counted
/// twice, another vendor's GPU offered as `apple-m`, and a count that stops at one.
#[test]
fn metal_is_asked_only_when_the_profiler_counts_no_apple_gpu_and_counts_only_apple_devices() {
    fn m2() -> Vec<String> {
        vec!["Apple M2 Pro".to_owned()]
    }
    fn amd_and_intel() -> Vec<String> {
        vec![
            "AMD Radeon Pro 5500M".to_owned(),
            "Intel(R) UHD Graphics 630".to_owned(),
        ]
    }
    fn two_apple() -> Vec<String> {
        vec![
            "Apple Paravirtual device".to_owned(),
            "Apple M2 Pro".to_owned(),
        ]
    }
    fn none() -> Vec<String> {
        Vec::new()
    }
    let cases: [(&str, &str, js_agent::MetalDevices, u64); 4] = [
        ("profiled and listed", APPLE_M2, m2, 1),
        ("another vendor", AMD_MAC, amd_and_intel, 0),
        ("two Apple devices", NO_ADAPTER, two_apple, 2),
        ("nothing anywhere", NO_ADAPTER, none, 0),
    ];
    for (why, profile, metal, count) in cases {
        let mut host = mac_host();
        host.commands = host.commands.with(PROFILER_CMD, Ok(profile));
        host.metal = metal;
        let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        let class = (count > 0).then(|| APPLE_GPU_CLASS.to_owned());
        assert_eq!(
            found.gpus,
            Gpus {
                count,
                class,
                devices: Vec::new(),
            },
            "{why}"
        );
        assert_eq!(found.warnings, Vec::<String>::new(), "{why}");
    }
}

/// Asserts that a `system_profiler` that fails stays a failed GPU probe, whatever Metal lists:
/// no GPU and the one warning, for a program that is absent and for output that is no JSON.
/// It catches a probe failure hidden behind Metal's answer, which would offer a GPU the
/// operator is told nothing about.
#[test]
fn a_failed_profiler_offers_no_gpu_whatever_metal_lists() {
    let failures = [
        Err("system_profiler: not found"),
        Ok("Graphics/Displays:\n"),
    ];
    for output in failures {
        let mut host = mac_host();
        host.commands = host.commands.with(PROFILER_CMD, output);
        host.metal = paravirtual;
        let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
        assert_eq!(found.gpus, Gpus::none(), "{output:?}");
        assert_eq!(found.warnings.len(), 1, "{output:?}");
        assert!(
            found.warnings[0].starts_with("GPU probe failed ("),
            "{:?}",
            found.warnings
        );
    }
}

/// Asserts that a Linux host never counts Metal devices: with two A100s it reports the two
/// NVIDIA GPUs, and with `nvidia-smi` absent it reports none and the probe's warning, though
/// its Metal seam lists an Apple device. It catches the Metal count reaching a host that is no
/// Mac.
#[test]
fn a_linux_host_never_counts_metal_devices() {
    let mut host = linux_host();
    host.metal = paravirtual;
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.gpus.count, 2);
    assert_eq!(found.gpus.class.as_deref(), Some("nvidia-a100-sxm4-80gb"));

    host.commands = host.commands.with(NVIDIA_CMD, Err("nvidia-smi: not found"));
    let found = detect(&host.platform, &host.commands, &host.files, host.metal).unwrap();
    assert_eq!(found.gpus, Gpus::none());
    assert_eq!(found.warnings.len(), 1, "{:?}", found.warnings);
}
