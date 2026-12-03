//! A job that uses the Mac's GPU, for real, as root: a darwin/arm64 bundle whose one entrypoint
//! lists the Metal devices runs as a slot account under the job's Seatbelt profile, and lists
//! the same devices a process outside any job lists; and the GPU the agent reports in its hello
//! is the one Metal lists.
//!
//! The entrypoint is a small Objective-C program built here, by the test, with the Mac's own
//! `clang`, before it is packed into the bundle; the job itself builds nothing. For each Metal
//! device it prints the name and whether an empty command buffer ran on it, after a line with
//! the uid it runs as, and it exits 1 when it lists no device. The test runs it once outside
//! any job (as root) and once as the job, and compares the two lists, so a GPU this Mac does not
//! have fails as "this Mac lists no Metal device", not as a job that cannot reach one.

use std::fs;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, OnceLock};

use js_agent::lifecycle::Runtime as _;
use js_agent::{
    APPLE_GPU_CLASS, Platform, SystemCommands, SystemFiles, detect, system_metal_devices,
};
use js_bundle::pack_layer;
use js_oci::Allow;
use js_testkit::oci_registry::{Artifact, Fixture as Registry};
use serde_json::json;

use super::{Fixture, POOL_UIDS, exited, fixture, home_of, mac_store, runtime, settle, spec};

/// The program's name: the entrypoint's, and the process name its sandbox denials carry.
const PROGRAM: &str = "metal-devices";

/// The program the job runs: the uid it runs as, then every Metal device and whether an empty
/// command buffer ran on it; exit 1 when there is no device.
const SOURCE: &str = r#"#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <unistd.h>

int main(void) {
    @autoreleasepool {
        printf("uid %u\n", getuid());
        NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
        for (id<MTLDevice> device in devices) {
            id<MTLCommandQueue> queue = [device newCommandQueue];
            id<MTLCommandBuffer> buffer = [queue commandBuffer];
            [buffer commit];
            [buffer waitUntilCompleted];
            BOOL ran = buffer != nil && buffer.status == MTLCommandBufferStatusCompleted;
            printf("device %s: %s\n", device.name.UTF8String,
                   ran ? "ran a command buffer" : "ran no command buffer");
        }
        if (devices.count == 0) {
            fprintf(stderr, "no Metal device\n");
            return 1;
        }
    }
    return 0;
}
"#;

/// The bundle's one tree, holding the built program at `bin/metal-devices`: built once per
/// test binary, below the fixture's directory.
fn tree(fixture: &Fixture) -> &'static Path {
    static TREE: OnceLock<PathBuf> = OnceLock::new();
    TREE.get_or_init(|| {
        let source = fixture.root.join("metal-devices.m");
        fs::write(&source, SOURCE).unwrap();
        let tree = fixture.root.join("pack").join("metal");
        fs::create_dir_all(tree.join("bin")).unwrap();
        let program = tree.join("bin").join(PROGRAM);
        let built = Command::new("/usr/bin/clang")
            .args([
                "-fobjc-arc",
                "-arch",
                "arm64",
                "-mmacosx-version-min=14.0",
                "-framework",
                "Foundation",
                "-framework",
                "Metal",
                "-o",
            ])
            .arg(&program)
            .arg(&source)
            .output()
            .unwrap();
        assert!(
            built.status.success(),
            "clang did not build the Metal program: {}",
            String::from_utf8_lossy(&built.stderr)
        );
        fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();
        tree
    })
}

/// What the program printed: the uid it ran as and its device lines, in order.
#[derive(Debug, PartialEq, Eq)]
struct Listing {
    uid: u32,
    devices: Vec<String>,
}

fn listing(stdout: &str) -> Listing {
    let mut lines = stdout.lines();
    let uid = lines
        .next()
        .and_then(|line| line.strip_prefix("uid "))
        .and_then(|uid| uid.parse().ok())
        .unwrap_or_else(|| panic!("no uid line first: {stdout:?}"));
    Listing {
        uid,
        devices: lines.map(str::to_owned).collect(),
    }
}

/// The program run here, outside any job, as root: what this Mac offers any process. A Mac
/// that lists no Metal device fails the test here, by that name.
fn outside(fixture: &Fixture) -> Listing {
    let out = Command::new(tree(fixture).join("bin").join(PROGRAM))
        .output()
        .unwrap();
    let stdout = String::from_utf8(out.stdout).unwrap();
    assert!(
        out.status.success(),
        "this Mac lists no Metal device even outside a job ({}): {stdout:?} {:?}",
        out.status,
        String::from_utf8_lossy(&out.stderr)
    );
    listing(&stdout)
}

/// The sandbox's denials of the program in the last ten minutes, from the unified log, one per
/// line (`Sandbox: metal-devices(<pid>) deny(1) <operation> <target>`), or why they could not be
/// read.
fn sandbox_denials() -> String {
    let predicate = format!(
        "eventMessage CONTAINS \"Sandbox: {PROGRAM}(\" AND eventMessage CONTAINS \"deny(\""
    );
    let args = ["show", "--last", "10m", "--style", "compact", "--predicate"];
    match Command::new("/usr/bin/log")
        .args(args)
        .arg(&predicate)
        .output()
    {
        Ok(out) if out.status.success() => {
            let text = String::from_utf8_lossy(&out.stdout);
            let denials: Vec<&str> = text.lines().filter(|l| l.contains("Sandbox: ")).collect();
            format!("sandbox denials of {PROGRAM}: {denials:#?}")
        }
        Ok(out) => format!(
            "sandbox log unreadable ({}): {}",
            out.status,
            String::from_utf8_lossy(&out.stderr)
        ),
        Err(err) => format!("sandbox log unreadable: {err}"),
    }
}

/// A one-tree darwin/arm64 bundle whose entrypoint `metal-devices` is the program.
fn metal_bundle(fixture: &Fixture) -> Artifact {
    let packed = pack_layer(tree(fixture)).unwrap();
    let config = json!({
        "schema": 1,
        "os": "darwin",
        "architecture": "arm64",
        "os.version": "14.0",
        "name": PROGRAM,
        "version": "1",
        "layers": [{
            "tree": "metal",
            "diff_id": packed.diff_id.as_str(),
            "uncompressed_bytes": packed.uncompressed_bytes,
            "entries": packed.entries,
            "license": "MIT",
            "source_url": "https://example.invalid/source",
        }],
        "env": [],
        "system_path": false,
        "entrypoints": {PROGRAM: {"path": format!("${{tree:metal}}/bin/{PROGRAM}")}},
        "writable_trees": [],
        "seatbelt": {"reads": [], "network_max": "off"},
        "built": {"deployment_target": "14.0", "tool": "tests 1"},
    });
    Artifact::bundle_with_config(vec![packed.blob], &config.to_string())
}

/// Asserts that the GPU this Mac reports in its hello is the one Metal lists: the agent's own
/// probe of the machine (`detect`, as the hello takes it) finds one GPU of class `apple-m` for
/// each Metal device the program lists outside a job, with the accelerator `apple`/`apple-m`.
/// Catches a Mac whose Metal device the probe does not count (a vendor spelling it does not
/// read, or a probe that fails and offers no GPU), and a count that is not one per device.
#[test]
#[ignore = "needs root and creates users"]
fn this_mac_reports_one_apple_gpu_for_each_metal_device() {
    let fixture = fixture();
    let outside = outside(fixture);
    let found = detect(
        &Platform::current(),
        &SystemCommands::default(),
        &SystemFiles,
        system_metal_devices,
    )
    .unwrap();
    println!(
        "Metal outside a job: {outside:?}\nGPUs the hello reports: {:?}",
        found.gpus
    );
    let count = u64::try_from(outside.devices.len()).unwrap();
    assert_eq!(
        found.gpus.count, count,
        "Metal lists {outside:?}, the probe found {found:?}"
    );
    assert_eq!(found.gpus.class.as_deref(), Some(APPLE_GPU_CLASS));
    let accelerator = found.gpus.accelerator().unwrap();
    assert_eq!(
        (accelerator.vendor.as_str(), accelerator.model.as_str()),
        ("apple", APPLE_GPU_CLASS)
    );
    assert_eq!(u64::from(accelerator.count), count);
}

/// Asserts that a bundle job reaches every Metal device of its Mac: the bundle, served by a
/// registry on loopback in this process and pulled into a Mac store by digest, runs its
/// entrypoint `@bundle/metal-devices` through the native runtime, as a slot account (the uid
/// it prints is the one of the run's home, in the pool's slots) under the job's Seatbelt
/// profile; it exits 0 and lists the same devices, each with the same command-buffer result,
/// as the program run outside any job. The sandbox's denials of the program are printed
/// either way. Catches a profile (or an account) that keeps a job from Metal: an IOKit user
/// client or a Metal service the profile denies, which leaves the job no device (exit 1) or a
/// device that runs no command buffer.
#[test]
#[ignore = "needs root and creates users"]
fn a_bundle_job_reaches_every_metal_device_of_its_mac_as_a_slot_account() {
    let fixture = fixture();
    let outside = outside(fixture);
    let tokio = tokio::runtime::Runtime::new().unwrap();
    let registry = tokio.block_on(Registry::start_plain());
    let bundle = metal_bundle(fixture);
    registry.publish(&bundle);
    let allow = Allow::parse(&format!("127.0.0.1:{}/team", registry.port))
        .unwrap()
        .loopback()
        .plain_http_loopback();
    let placer = mac_store(fixture, registry.client_with(vec![allow]));
    let name = format!("127.0.0.1:{}/team/{PROGRAM}", registry.port);
    let digest = bundle.digest.to_string();
    placer.ensure_registry(&name, &digest).unwrap();

    let mut rt = runtime(fixture).with_bundles(Arc::clone(&placer));
    let mut run = spec(fixture, PROGRAM, &format!("@bundle/{PROGRAM}"), &[]);
    run.bundle = Some(format!("{name}@{digest}"));
    let id = rt.create_and_start(&run).unwrap();
    let status = settle(&mut rt, &id);
    let tail = rt.log_tail(&id).unwrap().unwrap();
    let home_uid = fs::metadata(home_of(fixture)).unwrap().uid();
    let denials = sandbox_denials();
    println!("Metal outside a job: {outside:?}\nthe job: {status:?} {tail:?}\n{denials}");
    assert_eq!(
        status,
        exited(0),
        "the job lists no Metal device: {tail:?}\n{denials}"
    );
    let job = listing(&tail.stdout);
    assert!(
        POOL_UIDS.contains(&job.uid),
        "the job ran as uid {}",
        job.uid
    );
    assert_eq!(
        job.uid, home_uid,
        "the job did not run as the run's account"
    );
    assert_eq!(
        job.devices, outside.devices,
        "the job reaches other Metal devices than this Mac offers\n{denials}"
    );
    rt.remove(&id).unwrap();
}
