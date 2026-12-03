//! The Apple GPUs of a Mac: the display adapters `system_profiler` lists, and, when it lists
//! no Apple one, the Metal devices of the machine.
//!
//! `system_profiler SPDisplaysDataType` lists the GPU of an Apple silicon Mac, but it lists
//! no display adapter in a macOS virtual machine, whose one GPU (Metal's `Apple Paravirtual
//! device`) runs Metal work as the host's GPU does. Metal's own list of the machine's devices
//! (`MTLCopyAllDevices`) holds that GPU, so a Mac whose `system_profiler` counts no Apple GPU
//! counts the Metal devices whose name begins with `Apple` instead. The listing is a
//! [`MetalDevices`] the caller gives, so a test lists the devices it needs and never the
//! machine's.

use serde_json::Value;

use super::{APPLE_GPU_CLASS, Gpus};

/// The names of the Metal devices of the machine, as `MTLDevice.name` gives them:
/// [`system_metal_devices`] outside a test.
pub type MetalDevices = fn() -> Vec<String>;

/// The names of this machine's Metal devices (`MTLCopyAllDevices`): none off a Mac.
#[cfg(target_os = "macos")]
#[must_use]
pub fn system_metal_devices() -> Vec<String> {
    use objc2_metal::MTLDevice as _;
    objc2_metal::MTLCopyAllDevices()
        .to_vec()
        .iter()
        .map(|device| device.name().to_string())
        .collect()
}

/// The names of this machine's Metal devices: none off a Mac, which has no Metal.
#[cfg(not(target_os = "macos"))]
#[must_use]
pub fn system_metal_devices() -> Vec<String> {
    Vec::new()
}

/// The Apple GPUs in `system_profiler SPDisplaysDataType -json`: one for each display
/// adapter whose vendor is Apple; when there is none, one for each Metal device `metal`
/// lists whose name begins with `Apple`. A Mac with another vendor's GPU offers none.
pub(super) fn apple(text: &str, metal: MetalDevices) -> Result<Gpus, String> {
    serde_json::from_str::<Value>(text)
        .map_err(|_| "system_profiler printed no JSON".to_owned())
        .and_then(|json| {
            json.get("SPDisplaysDataType")
                .and_then(Value::as_array)
                .map(|adapters| adapters.iter().filter(|a| is_apple(a)).count() as u64)
                .ok_or_else(|| "system_profiler printed no SPDisplaysDataType list".to_owned())
        })
        .map(|profiled| match profiled {
            0 => metal()
                .iter()
                .filter(|name| name.starts_with("Apple"))
                .count() as u64,
            count => count,
        })
        .map(|count| Gpus {
            count,
            class: (count > 0).then(|| APPLE_GPU_CLASS.to_owned()),
            devices: Vec::new(),
        })
}

fn is_apple(adapter: &Value) -> bool {
    adapter
        .get("spdisplays_vendor")
        .and_then(Value::as_str)
        .is_some_and(|vendor| vendor.contains("Apple"))
}

#[cfg(all(test, not(target_os = "macos")))]
mod tests {
    use super::*;

    /// Asserts that off a Mac the machine lists no Metal device, so a Linux agent that is
    /// handed a Mac's probes never counts a GPU it does not have.
    #[test]
    fn off_a_mac_the_machine_lists_no_metal_device() {
        assert_eq!(system_metal_devices(), Vec::<String>::new());
    }
}
