//! What the guest has no network for, in the driver's process, beside the registry of its image
//! (guest/registry.rs): a stand-in of tierstore's mount provider on a Unix socket, which answers a
//! tree below its root for each source it is asked to mount.

use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

use js_testkit::mount_provider::FakeProvider;

/// The stand-in provider, until it is dropped.
pub struct Provider {
    /// The fake, which the scenarios script.
    pub fake: FakeProvider,
    /// The root its trees lie below (the agent's `--mount-root-ro=trees=`).
    pub trees: PathBuf,
}

impl Provider {
    /// Serves the fake on a socket in `dir` (made 0755, root's: the agent holds the socket's
    /// directory to that), with its trees below `trees`, the root of every path the fake
    /// answers (`/trees/<agent>/<run>/<index>`).
    ///
    /// # Errors
    ///
    /// A line naming the directory that cannot be made, or the socket that cannot be bound.
    pub fn start(dir: &Path, trees: &Path) -> Result<Provider, String> {
        for d in [dir, trees] {
            fs::create_dir_all(d).map_err(|e| format!("make {}: {e}", d.display()))?;
            fs::set_permissions(d, fs::Permissions::from_mode(0o755))
                .map_err(|e| format!("chmod {}: {e}", d.display()))?;
        }
        let fake = FakeProvider::start(dir)
            .map_err(|e| format!("the stand-in provider on {}: {e}", dir.display()))?;
        Ok(Provider {
            fake,
            trees: trees.to_owned(),
        })
    }
}
