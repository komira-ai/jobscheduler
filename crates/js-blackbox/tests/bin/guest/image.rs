//! The image of a guest driver's jobs (the slice test's, the jobs-mode suite's), made in the
//! guest when the test runs: the guest has no network, so no image can be pulled from outside, and
//! the jobs' program is the driver itself (the slice test's `hog` mode, the jobs-mode suite's
//! `job` mode). The one layer holds the driver's own program as `/hog`, its ELF interpreter at
//! the path the program names, and every shared library the running driver has mapped (as
//! `/proc/self/maps` lists them), each at its path, so `/hog` runs in the container as it runs in
//! the guest.

use std::collections::BTreeSet;
use std::io::Write as _;

use flate2::Compression;
use flate2::write::GzEncoder;
use sha2::{Digest as _, Sha256};

/// Where the driver's program is in the image.
pub const HOG: &str = "/hog";

/// The image's one layer, gzip-compressed, and its diff id (`sha256:<hex>` of the tar).
///
/// # Errors
///
/// A line naming the file that could not be read or written into the layer.
pub fn layer() -> Result<(Vec<u8>, String), String> {
    let exe = std::fs::read("/proc/self/exe").map_err(|e| format!("read /proc/self/exe: {e}"))?;
    let maps = std::fs::read_to_string("/proc/self/maps")
        .map_err(|e| format!("read /proc/self/maps: {e}"))?;
    let mut files: BTreeSet<String> = maps
        .lines()
        .filter_map(|line| line.split_whitespace().nth(5))
        .filter(|path| path.starts_with('/') && path.contains(".so"))
        .map(str::to_owned)
        .collect();
    if let Some(interpreter) = interpreter(&exe) {
        files.insert(interpreter);
    }
    let mut tar = tar::Builder::new(Vec::new());
    let mut dirs = BTreeSet::new();
    for file in &files {
        let mut at = std::path::Path::new(file.trim_start_matches('/'));
        while let Some(parent) = at.parent().filter(|p| !p.as_os_str().is_empty()) {
            dirs.insert(parent.to_owned());
            at = parent;
        }
    }
    for dir in &dirs {
        let mut head = tar::Header::new_gnu();
        head.set_entry_type(tar::EntryType::Directory);
        head.set_mode(0o755);
        head.set_size(0);
        tar.append_data(&mut head, dir, std::io::empty())
            .map_err(|e| format!("layer {}: {e}", dir.display()))?;
    }
    let mut add = |path: &str, bytes: &[u8]| {
        let mut head = tar::Header::new_gnu();
        head.set_entry_type(tar::EntryType::Regular);
        head.set_mode(0o755);
        head.set_size(bytes.len() as u64);
        tar.append_data(&mut head, path.trim_start_matches('/'), bytes)
            .map_err(|e| format!("layer {path}: {e}"))
    };
    add(HOG, &exe)?;
    for file in &files {
        let bytes = std::fs::read(file).map_err(|e| format!("read {file}: {e}"))?;
        add(file, &bytes)?;
    }
    let plain = tar.into_inner().map_err(|e| format!("layer: {e}"))?;
    let diff_id = format!("sha256:{}", hex::encode(Sha256::digest(&plain)));
    let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
    gz.write_all(&plain)
        .map_err(|e| format!("gzip the layer: {e}"))?;
    let packed = gz.finish().map_err(|e| format!("gzip the layer: {e}"))?;
    Ok((packed, diff_id))
}

/// The interpreter (`PT_INTERP`) a 64-bit little-endian ELF program names, or `None` for anything
/// else.
fn interpreter(elf: &[u8]) -> Option<String> {
    let word = |at: usize, len: usize| -> Option<u64> {
        let bytes = elf.get(at..at + len)?;
        Some(bytes.iter().rev().fold(0, |n, b| (n << 8) | u64::from(*b)))
    };
    if elf.get(0..4)? != b"\x7fELF" || elf.get(4..6)? != [2, 1] {
        return None;
    }
    let table = usize::try_from(word(0x20, 8)?).ok()?;
    let size = usize::try_from(word(0x36, 2)?).ok()?;
    let count = usize::try_from(word(0x38, 2)?).ok()?;
    (0..count).find_map(|i| {
        let entry = table + i * size;
        if word(entry, 4)? != 3 {
            return None;
        }
        let at = usize::try_from(word(entry + 8, 8)?).ok()?;
        let len = usize::try_from(word(entry + 32, 8)?).ok()?;
        let name = elf.get(at..at + len)?;
        Some(
            String::from_utf8_lossy(name)
                .trim_end_matches('\0')
                .to_owned(),
        )
    })
}
