//! The Linux VM guest image (docs/design/vm-leases-linux.md, section 2.7): the build actions of
//! the Buck2 target `//images/vm-guest:blackbox` and its test, and the guest's first program.
//!
//! The image is one directory holding `vmlinux`, `rootfs.ext4` and `manifest.json`
//! ([`manifest`]). Every action runs on the build farm as an ordinary user, with no root, no
//! mount and no loop device, from pinned inputs only (images/vm-guest/BUCK):
//!
//! | action | module | what it does |
//! |---|---|---|
//! | `deb-tree` | [`archive`] | the files of pinned Ubuntu 24.04 packages as one directory: the kernel's toolchain, and e2fsprogs |
//! | `kernel` | [`kernel`] | the pinned kernel, configured from Firecracker's published guest config with the image's fragment over it ([`kconfig`]), built with that toolchain |
//! | `rootfs` | [`rootfs`] | the ext4 root file system: a pinned Ubuntu 24.04 root with packages and the image's own files over it ([`tree`]), made by `mkfs.ext4 -d` and given its owners, modes and devices by `debugfs` |
//! | `image` | [`manifest`] | the image directory and its reference, `<name>@sha256:<SHA-256 of the manifest>` |
//! | `check` | [`check`] | the image's test |
//! | `payload` | [`payload`] | the VM files of js-agent's amd64 package, as one directory: the driver helper, Firecracker and its jailer with their manifest, the guest image, and `SHA256SUMS` of the store; [`payload_read`] checks them in the package `cargo xtask release deb --vm` makes |
//!
//! The programs an action runs (make, mkfs.ext4, debugfs, e2fsck) go through one seam
//! ([`exec`]), so the tests run every action against fakes. [`overlay`] is the program the guest
//! runs before systemd, to put a writable layer over the shared read-only root (section 2.6).

pub mod archive;
pub mod check;
pub mod cli;
pub mod exec;
pub mod kconfig;
pub mod kernel;
pub mod manifest;
pub mod nft;
pub mod overlay;
pub mod payload;
pub mod payload_read;
pub mod rootfs;
pub mod tree;

/// What went wrong, with the file, entry or program it concerns.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// A file or directory could not be read, written or made.
    #[error("{what}: {source}")]
    Io {
        /// What was being done, and to which path.
        what: String,
        /// Why it failed.
        source: std::io::Error,
    },
    /// An input is not in the form it must have.
    #[error("{what}: {why}")]
    Malformed {
        /// The input, and where in it.
        what: String,
        /// What is wrong.
        why: String,
    },
    /// A program the action runs did not exit 0.
    #[error("{program}: {status}: {detail}")]
    Failed {
        /// The program.
        program: String,
        /// How it ended.
        status: String,
        /// The end of what it wrote, or where its output went.
        detail: String,
    },
    /// The built image does not hold what it must.
    #[error("{0}")]
    Check(String),
}

/// The [`Error::Io`] of a failed `what`, for `map_err`.
pub fn io(what: impl Into<String>) -> impl FnOnce(std::io::Error) -> Error {
    let what = what.into();
    move |source| Error::Io { what, source }
}

/// Makes `work` an empty directory: removes it with all it holds when it is there, then makes
/// it and any missing parent.
///
/// # Errors
///
/// [`Error::Io`] when it cannot be removed or made.
pub fn fresh(work: &std::path::Path) -> Result<(), Error> {
    if std::fs::symlink_metadata(work).is_ok() {
        std::fs::remove_dir_all(work).map_err(io(format!("empty {}", work.display())))?;
    }
    std::fs::create_dir_all(work).map_err(io(format!("make {}", work.display())))
}

/// The time every file the build adds is dated: 2026-09-01T00:00:00Z, in seconds after the
/// Unix epoch. The same inputs give the same image.
pub const MTIME: u64 = 1_788_220_800;
