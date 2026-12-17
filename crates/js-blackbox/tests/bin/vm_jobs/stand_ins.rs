//! What the guest has no network for, in the driver's process: a registry on the guest's
//! loopback serving the suite's one image (the guest's shell, `js_blackbox::vm::shell_layer`),
//! which the agent pulls over plain http through its `--image-allow-loopback` entry, and a
//! stand-in of tierstore's mount provider on a Unix socket, which answers a tree below its root
//! for each source it is asked to mount.

use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

use js_blackbox::vm::{SHELL_FILES, image_config, shell_layer};
use js_testkit::mount_provider::FakeProvider;
use js_testkit::oci_registry::{Artifact, Fixture};
use tokio::runtime::Runtime;

/// The repository the image is served under.
const REPOSITORY: &str = "blackbox/shell";

/// The registry and the image it serves, until it is dropped.
pub struct Registry {
    /// The entry the agent's `--image-allow-loopback` names: `127.0.0.1:<port>/blackbox/`.
    pub allow: String,
    /// The image a job names: `127.0.0.1:<port>/blackbox/shell@sha256:<hex>`.
    pub image: String,
    // Dropped before its runtime.
    _fixture: Fixture,
    _runtime: Runtime,
}

impl Registry {
    /// Builds the image from the guest's shell under `root` and serves it.
    ///
    /// # Errors
    ///
    /// A line naming a file of the shell that cannot be read, or the layer that cannot be made.
    pub fn start(root: &Path) -> Result<Registry, String> {
        let files = SHELL_FILES
            .iter()
            .map(|f| fs::read(root.join(f)).map_err(|e| format!("read the guest's {f}: {e}")))
            .collect::<Result<Vec<_>, _>>()?;
        let layer = shell_layer(&files)?;
        let artifact = Artifact::image(vec![layer.gzip], &image_config(&layer.diff_id));
        let runtime = Runtime::new().map_err(|e| format!("the registry's runtime: {e}"))?;
        let fixture = runtime.block_on(Fixture::start_plain());
        fixture.publish(&artifact);
        let at = fixture.at("127.0.0.1");
        Ok(Registry {
            allow: format!("{at}/blackbox/"),
            image: format!("{at}/{REPOSITORY}@{}", artifact.digest),
            _fixture: fixture,
            _runtime: runtime,
        })
    }
}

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
