//! The image of a guest driver's jobs (the slice test's, the jobs-mode suite's), made in the
//! guest when the test runs: the guest has no network, so no image can be pulled from outside, and
//! the jobs' program is the driver itself (the slice test's `hog` mode, the jobs-mode suite's
//! `job` mode). The one layer holds the driver's own program as `/hog`, its ELF interpreter at
//! the path the program names, and every shared library the running driver has mapped (as
//! `/proc/self/maps` lists them), each at its path, so `/hog` runs in the container as it runs in
//! the guest. `js_blackbox::vm::layer` writes it, every entry root's.

use std::collections::BTreeSet;

use js_blackbox::vm;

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
    let mut dirs = BTreeSet::new();
    for file in &files {
        let mut at = std::path::Path::new(file.trim_start_matches('/'));
        while let Some(parent) = at.parent().filter(|p| !p.as_os_str().is_empty()) {
            dirs.insert(parent.display().to_string());
            at = parent;
        }
    }
    let mut contents = vec![(HOG.trim_start_matches('/').to_owned(), exe)];
    for file in &files {
        let bytes = std::fs::read(file).map_err(|e| format!("read {file}: {e}"))?;
        contents.push((file.trim_start_matches('/').to_owned(), bytes));
    }
    let entries: Vec<(&str, &[u8])> = contents
        .iter()
        .map(|(path, bytes)| (path.as_str(), bytes.as_slice()))
        .collect();
    let dirs: Vec<String> = dirs.into_iter().collect();
    // Written by the suites' own layer writer, so every entry names root as its owner: the
    // agent refuses to unpack an entry whose owner is not a number.
    let layer = vm::layer(&dirs, &entries, &[])?;
    Ok((layer.gzip, layer.diff_id))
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
