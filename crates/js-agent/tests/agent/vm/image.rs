//! The guest image a Linux host's VM start must name: the runtime reads the store's
//! `base/manifest.json` at each admission and refuses, `image-unavailable`, a start whose image
//! has another digest, before any VM is cloned. The names are labels; only the digest counts.

use std::fs;
use std::sync::Arc;

use js_agent::lifecycle::{Lifecycle, NoChecks, Runtime};
use js_agent::vm::{VmPlatform, VmRuntime, WithVms};
use js_agent_wire::{Outcome, refusal};
use js_vm_lease::ExecEnd;
use js_vm_lease::fake::{Call, FakeDriver};
use serde_json::json;
use sha2::{Digest as _, Sha256};

use super::lifecycle::{listing, refused, result_of, start_of};
use super::linux::platform;
use super::vm;
use crate::lifecycle::fake::{FakeRuntime, Log, ManualClock};
use crate::lifecycle::{config_in, names, reply};
use crate::support::Scratch;

/// The manifest bytes of an image named `guest`.
const MANIFEST: &str = "{\"files\":{},\"name\":\"guest\"}\n";

/// Writes the manifest into `dir`'s store and returns the SHA-256 of its bytes, the digest of
/// the image the store holds.
fn hold_image(dir: &Scratch) -> String {
    let base = dir.path("store").join("base");
    fs::create_dir_all(&base).unwrap();
    fs::write(base.join("manifest.json"), MANIFEST).unwrap();
    hex::encode(Sha256::digest(MANIFEST.as_bytes()))
}

/// A lifecycle over the Linux VM runtime of `driver` whose store is `dir`'s.
fn life_over(dir: &Scratch, driver: &Arc<FakeDriver>) -> Lifecycle {
    let platform = VmPlatform {
        store: Some(dir.path("store")),
        ..platform(dir)
    };
    let fake = FakeRuntime::new(&Log::default(), &ManualClock::default());
    let runtime: Box<dyn Runtime> = Box::new(WithVms::new(
        VmRuntime::with_platform(driver.clone(), platform),
        Box::new(fake),
    ));
    let config = config_in(dir, false);
    let clock = Box::new(ManualClock::default());
    Lifecycle::adopt(config, runtime, Box::new(NoChecks), clock)
        .unwrap()
        .0
}

/// Asserts that a VM start refuses `image-unavailable` as `failed_to_start`, with the driver
/// asked for nothing.
fn assert_refused(life: &mut Lifecycle, driver: &FakeDriver, image: &str, why: &str) {
    let events = life.apply(&reply(vec![start_of("job-vm", &json!({ "image": image }))]));
    let (code, said) = refused(&events, "job-vm");
    assert_eq!(code, refusal::IMAGE_UNAVAILABLE, "{why}: {said}");
    let result = listing(life, "job-vm").result.unwrap();
    assert_eq!(result.outcome, Outcome::FailedToStart, "{why}");
    assert_eq!(result.detail.as_deref(), Some(refusal::IMAGE_UNAVAILABLE));
    let calls = driver.calls();
    let cloned = calls.iter().any(|call| matches!(call, Call::Clone(_)));
    assert!(!cloned, "{why}: a VM was cloned: {calls:?}");
    assert!(driver.steps_of(&vm("job-vm")).is_empty(), "{why}");
}

/// Asserts that a Linux VM start whose image has another digest than the store's, and one
/// whose image is not a guest image reference at all, are each refused `image-unavailable`,
/// `failed_to_start`, and the driver is asked for nothing (no clone). Catches a start run in
/// the store's image when it named another.
#[test]
fn a_vm_start_for_an_image_the_store_lacks_is_refused_before_any_clone() {
    let other = "0".repeat(64);
    for (image, why) in [
        (format!("guest@sha256:{other}"), "another-digest"),
        (format!("macos:15@sha256:{other}"), "not-a-reference"),
    ] {
        let dir = Scratch::new(&format!("vm-image-{why}"));
        assert_ne!(hold_image(&dir), other);
        let driver = Arc::new(FakeDriver::new());
        let mut life = life_over(&dir, &driver);
        assert_refused(&mut life, &driver, &image, why);
    }
}

/// Asserts that a start for the store's own image is refused `image-unavailable` once the
/// store lost its manifest after the agent started (the image is read again at admission), and
/// again when the manifest is garbled, each with no clone. Catches an agent that trusts the
/// image it saw at start.
#[test]
fn a_store_that_lost_its_manifest_after_start_refuses_the_start() {
    for (why, garbled) in [("lost", None), ("garbled", Some("not json"))] {
        let dir = Scratch::new(&format!("vm-image-{why}"));
        let held = hold_image(&dir);
        let driver = Arc::new(FakeDriver::new());
        let mut life = life_over(&dir, &driver);
        let manifest = dir.path("store/base/manifest.json");
        match garbled {
            Some(text) => fs::write(&manifest, text).unwrap(),
            None => fs::remove_file(&manifest).unwrap(),
        }
        assert_refused(&mut life, &driver, &format!("guest@sha256:{held}"), why);
    }
}

/// Asserts that a start naming the store's image under another name (the same digest) is
/// admitted and runs in a VM. Catches a check that compares names, which are labels.
#[test]
fn a_start_with_the_stores_image_under_another_name_is_admitted() {
    let dir = Scratch::new("vm-image-renamed");
    let held = hold_image(&dir);
    let driver = Arc::new(FakeDriver::new().answering(ExecEnd::Exited(0), "ok", ""));
    let mut life = life_over(&dir, &driver);
    let image = format!("renamed@sha256:{held}");
    let events = life.apply(&reply(vec![start_of("job-vm", &json!({ "image": image }))]));
    assert!(
        names(&events).contains(&"started job-vm".to_owned()),
        "{:?}",
        names(&events)
    );
    let result = result_of(&mut life, &driver, "job-vm");
    assert_eq!(result.outcome, Outcome::Succeeded);
}
