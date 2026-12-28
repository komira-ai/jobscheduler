//! The guest's swap, as a farm host has one: the package caps its jobs' slice below the host's
//! memory, and the job service places no job on a host that is capped so and reports no swap, with
//! zswap on, behind its jobs (`memory-no-swap`).

use std::fs::{self, File};

use crate::system;

/// The swap's image, sparse, on the guest's writable root.
const SWAP: &str = "/var/lib/js-blackbox-swap.img";

/// The swap's size.
const SWAP_BYTES: u64 = 256 << 20;

/// The kernel's switch for zswap, which the guest's kernel leaves off.
const ZSWAP_ENABLED: &str = "/sys/module/zswap/parameters/enabled";

/// Turns zswap on and adds a swap: an image on a loop device, since a file on the guest's overlay
/// root cannot be swapped to itself.
///
/// # Errors
///
/// A line naming the step that failed.
pub fn swap() -> Result<(), String> {
    fs::write(ZSWAP_ENABLED, "Y").map_err(|e| format!("write {ZSWAP_ENABLED}: {e}"))?;
    File::create(SWAP)
        .and_then(|image| image.set_len(SWAP_BYTES))
        .map_err(|e| format!("make {SWAP}: {e}"))?;
    let attached = system::run("/usr/sbin/losetup", &["--find", "--show", SWAP])?;
    system::run("/usr/sbin/mkswap", &[attached.trim()])?;
    system::run("/usr/sbin/swapon", &[attached.trim()]).map(|_| ())
}
