//! The start check's KVM fact read from this host's real `/dev/kvm`, through the same
//! [`SystemFacts`] the agent starts with. The unit tests of `src/vm/check_system.rs` point it at
//! scratch files and never make the call on a KVM device.
//!
//! The test is `#[ignore]`d, so `cargo test` is unchanged on a machine without KVM. The
//! `agent-privilege` job of `.github/workflows/ci.yml` opens the runner's `/dev/kvm` to the
//! runner user and runs it there, not as root. A device that is missing or cannot be opened
//! fails the test with its error; it is never skipped.
#![cfg(target_os = "linux")]

use js_agent::vm::SystemFacts;
use js_agent::vm::check::VmHostFacts;

/// Asserts that `KVM_GET_API_VERSION` on this host's `/dev/kvm`, made through the start
/// check's real host, answers 12 (`KVM_API_VERSION`, the only version Linux answers). Catches
/// the call made without its argument: `ioctl` is variadic, so the kernel reads whatever the
/// argument's register held, and it answers `EINVAL` to this request when that is not 0, which
/// failed the start check on every Linux host.
#[test]
#[ignore = "needs a /dev/kvm this user can open: the agent-privilege job of ci.yml runs it"]
fn the_kvm_device_of_this_host_answers_api_version_12() {
    assert_eq!(SystemFacts::system().kvm_api_version(), Ok(12));
}
