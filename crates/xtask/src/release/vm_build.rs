//! What the VM files of js-agent's amd64 package are built from, read from their build.
//!
//! The package carries js-vmm, Firecracker and its jailer, and the guest image, which holds the
//! guest agent (`kbf-guest`) and the overlay's init (packaging/js-agent-vm/README.md). Buck2
//! builds them (`//packaging/js-agent-vm:files`, from `//images/vm-guest:blackbox`), and the
//! release's `release deb --vm` puts them in the package. The build files under [`DIRS`] name
//! every workspace binary they use by `release_bin("<crate>", "<binary>")`
//! (images/vm-guest/defs.bzl), the binaries' crates and the tool that builds the image alike.
//!
//! So the plan ships, from the same files the package is built from rather than from a second
//! list: every file under [`DIRS`] but markdown ([`super::is_shipped`]), and the crates
//! [`crates`] reads from the build files there, with their workspace dependencies, by the rules
//! of every shipped crate ([`super::Metadata::shipped_dirs`]).
//!
//! A `release_bin(` call is read as the name and a plain string literal. Anything else as its
//! first argument (a variable, a concatenation, an escape) cannot be resolved here and is an
//! error, not a guess. The function's definition (`def release_bin(`), a comment line and a
//! longer name ending in `release_bin` are not calls.

use super::Error;

/// The directories of the VM files' build: the guest image's rules and inputs, and the target
/// that lays out the package's VM files. A change to a file there (markdown aside) is a change of
/// the package's VM files.
pub const DIRS: [&str; 2] = ["images/vm-guest/", "packaging/js-agent-vm/"];

/// The function of the build that names a workspace binary.
const CALL: &str = "release_bin(";

/// Whether `path` is a build file under [`DIRS`] that [`crates`] reads: a `BUCK` file or a
/// Starlark `.bzl` file.
pub fn is_build_file(path: &str) -> bool {
    DIRS.iter().any(|dir| path.starts_with(dir))
        && (path.ends_with(".bzl") || path.ends_with("/BUCK"))
}

/// The workspace crates the build file `text` (at `file`, for the error) names by
/// `release_bin("<crate>", ...)`, in the order they appear.
pub fn crates(file: &str, text: &str) -> Result<Vec<String>, Error> {
    let mut found = Vec::new();
    for (at, _) in text.match_indices(CALL) {
        let before = &text[..at];
        let line_start = before.rfind('\n').map_or(0, |n| n + 1);
        // On a comment line: words, not a call. (A `#` after code on the line is not looked
        // at, as it could be in a string: a call there is read, and prose there is an error.)
        if before[line_start..].trim_start().starts_with('#') {
            continue;
        }
        // A longer name that ends in this one (`my_release_bin(`) is another function.
        if before
            .chars()
            .next_back()
            .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_')
        {
            continue;
        }
        // The definition names its parameters, not a crate.
        if before[line_start..].trim_end().ends_with("def") {
            continue;
        }
        let name = text[at + CALL.len()..]
            .trim_start()
            .strip_prefix('"')
            .and_then(|rest| rest.split_once('"'))
            // The literal is the whole argument: a `,` or the `)` follows it.
            .filter(|(_, after)| after.trim_start().starts_with([',', ')']))
            .map(|(name, _)| name)
            .filter(|name| !name.is_empty() && !name.contains('\\'));
        let Some(name) = name else {
            return Err(Error::VmBuildCrate {
                file: file.to_owned(),
                line: 1 + before.matches('\n').count(),
            });
        };
        found.push(name.to_owned());
    }
    Ok(found)
}

#[cfg(test)]
mod tests;
