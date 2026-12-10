//! `js-vmm`: the VM helper for VM leases, on macOS and on Linux.
//!
//! It holds the feasibility probes of the design's gates (`probe`, `probe-bench`), the
//! base-image builder (`image base`), and the lifecycle of a lease's VM that the host agent
//! drives ([`lease`]: clone, boot, exec through the guest agent, destroy; the real driver is
//! [`lease_system`] on macOS and `lease_linux` on Linux, which starts Firecracker through its
//! jailer). The logic that decides each verdict is plain Rust over the
//! [`system::System`] trait and runs in unit tests on any OS; the one place that calls
//! Virtualization.framework is `vz` (macOS only), reached through `real`.

pub mod app;
pub mod bench;
pub mod bundle;
pub mod cli;
pub mod e1;
pub mod e3;
pub mod ext4;
pub mod gates;
pub mod guest;
pub mod guest_command;
pub mod harvest;
pub mod hostfs;
pub mod image;
pub mod lease_system;
pub mod matrix;
pub mod offline_put;
pub mod prime;
pub mod probe;
pub mod report;
pub mod sampler;
pub mod signature;
pub mod sink;
pub mod spec;
pub mod stage;
pub mod stage_runtime;
pub mod stage_xctest;
pub mod system;
pub mod volume;
mod xattr;

#[cfg(target_os = "linux")]
pub mod lease_linux;
#[cfg(target_os = "linux")]
pub mod lease_linux_disks;
#[cfg(target_os = "linux")]
pub mod lease_linux_host;
#[cfg(target_os = "linux")]
pub mod lease_linux_mounts;
#[cfg(target_os = "linux")]
pub mod lease_linux_put;
#[cfg(target_os = "linux")]
mod lease_linux_snapshot;
#[cfg(target_os = "macos")]
mod offline;
#[cfg(target_os = "macos")]
pub mod real;
#[cfg(target_os = "macos")]
mod vz;

#[cfg(test)]
mod app_tests;
#[cfg(test)]
mod bench_tests;
#[cfg(test)]
mod e3_tests;
#[cfg(test)]
mod fake;
#[cfg(test)]
mod gates_tests;
#[cfg(all(test, target_os = "linux"))]
mod lease_linux_fake;
#[cfg(test)]
mod prime_tests;
#[cfg(test)]
mod probe_tests;
#[cfg(test)]
mod stage_tests;
