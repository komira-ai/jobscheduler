//! The registry of a VM suite whose jobs run the guest's own shell: on the guest's loopback, in
//! the driver's process, serving one image of one layer (`js_blackbox::vm::shell_layer_with`),
//! which the agent pulls over plain http through its `--image-allow-loopback` entry. The guest
//! has no network to pull one from.

use std::fs;
use std::path::Path;

use js_blackbox::vm::{SHELL_FILES, image_config, shell_layer_with};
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
    /// Builds the image from the guest's shell under `root` and the files `extra` (each its path
    /// in the image and its bytes), and serves it.
    ///
    /// # Errors
    ///
    /// A line naming a file of the shell that cannot be read, or the layer that cannot be made.
    pub fn start(root: &Path, extra: &[(String, Vec<u8>)]) -> Result<Registry, String> {
        let files = SHELL_FILES
            .iter()
            .map(|f| fs::read(root.join(f)).map_err(|e| format!("read the guest's {f}: {e}")))
            .collect::<Result<Vec<_>, _>>()?;
        let layer = shell_layer_with(&files, extra)?;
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
