//! The admission of a start's file system beyond its image (`docs/design/job-rootfs.md`,
//! section 4.7): what can be judged from the start's text and the agent's configuration,
//! with no I/O. What lies beneath a root is looked up later, off the worker, while the start
//! waits ([`Runtime::resolve_fs`](crate::lifecycle::Runtime::resolve_fs)).

use js_agent_wire::{JobSpec, MountMode, refusal};

use super::job::Given;
use super::{Lifecycle, Refusal};

/// The most `READ_ONLY` mounts of a VM start: each is a block device of its own in the guest,
/// which has a fixed number of them (`docs/design/vm-leases-linux.md`, 3.3), as many as the
/// guest's mount table takes (`js_guest::mounts::MAX_READ_ONLY`).
const MAX_VM_READ_ONLY: usize = 8;

impl Lifecycle {
    /// Whether the layers and mounts of a start may be given here: the runtime gives them
    /// (a container start needs a runtime with [`Runtime::layered_rootfs`], else
    /// `rootfs-unsupported-here`; a VM start needs one whose VMs take mounts
    /// ([`Runtime::vm_mounts`]) and names no layer and no `COPY_ON_WRITE` mount, else
    /// `rootfs-unsupported-here`, and at most one `READ_WRITE` mount and
    /// [`MAX_VM_READ_ONLY`] `READ_ONLY` ones, else `input-not-allowed`), each host path but those the runtime takes itself
    /// ([`Runtime::owns_host_path`]) lies beneath a root of the agent's
    /// (`--mount-root`, `--mount-root-ro`), a read-write mount's beneath one it may write
    /// (`input-not-allowed`), and the image of each image layer is one the runtime may pull
    /// (`image-not-allowed`). A layer or a mount that names a provider has no path yet: the
    /// agent must have been given the provider (`--mount-provider`, else `input-not-allowed`),
    /// and the path the provider answers is held to the same roots when it comes
    /// (`providing`). A runtime that binds no mount of a named root refuses a start
    /// that names one (`invalid-mount`), so no path the lifecycle resolves by its text is
    /// ever bound there.
    ///
    /// [`Runtime::layered_rootfs`]: crate::lifecycle::Runtime::layered_rootfs
    /// [`Runtime::vm_mounts`]: crate::lifecycle::Runtime::vm_mounts
    /// [`Runtime::owns_host_path`]: crate::lifecycle::Runtime::owns_host_path
    pub(super) fn admit_fs(&self, spec: &JobSpec, given: &Given) -> Result<(), Refusal> {
        if !spec.mounts.is_empty() && !self.runtime.binds_named_mounts() {
            return Err((
                refusal::INVALID_MOUNT,
                "this runtime binds no mount of a named root: a job start names its host paths"
                    .to_owned(),
            ));
        }
        if given.fs.is_empty() {
            return Ok(());
        }
        match given.vm {
            true => self.admit_vm_fs(given)?,
            false if !self.runtime.layered_rootfs() => {
                return Err((
                    refusal::ROOTFS_UNSUPPORTED_HERE,
                    "this runtime gives a job no layers and no mounts of host paths".to_owned(),
                ));
            }
            false => {}
        }
        for source in given.fs.providers() {
            if !self.providers.has(source.provider) {
                return Err((
                    refusal::INPUT_NOT_ALLOWED,
                    format!(
                        "the start names the provider {}, which this agent was not given",
                        source.provider
                    ),
                ));
            }
        }
        // A path the runtime takes itself (a native run's put target) is its to judge.
        let sources = given.fs.host_paths().into_iter();
        for source in sources.filter(|source| !self.runtime.owns_host_path(source.path)) {
            let Some(beneath) = self.config.mounts.beneath(source.path) else {
                return Err((
                    refusal::INPUT_NOT_ALLOWED,
                    format!(
                        "{} lies beneath no --mount-root or --mount-root-ro",
                        source.path
                    ),
                ));
            };
            if source.writes && beneath.read_only {
                return Err((
                    refusal::INPUT_NOT_ALLOWED,
                    format!(
                        "{} lies beneath the root {}, which jobs may mount read-only only",
                        source.path, beneath.name
                    ),
                ));
            }
        }
        for image in given.fs.images() {
            self.runtime
                .check_layer_image(image)
                .map_err(|why| (refusal::IMAGE_NOT_ALLOWED, why))?;
        }
        Ok(())
    }

    /// What a VM start's file system may be: on a runtime whose VMs take mounts, mounts
    /// only, none `COPY_ON_WRITE`, at most one `READ_WRITE` (the put mount) and at most
    /// [`MAX_VM_READ_ONLY`] `READ_ONLY` ones, each of which is one disk of the guest.
    fn admit_vm_fs(&self, given: &Given) -> Result<(), Refusal> {
        let unsupported = |why: &str| (refusal::ROOTFS_UNSUPPORTED_HERE, why.to_owned());
        if !self.runtime.vm_mounts() {
            return Err(unsupported("this runtime's VMs take no mounts"));
        }
        if !given.fs.layers.is_empty() {
            return Err(unsupported(
                "a VM takes no layers: its image is its whole root",
            ));
        }
        let count = |mode| given.fs.mounts.iter().filter(|m| m.mode == mode).count();
        if count(MountMode::CopyOnWrite) > 0 {
            return Err(unsupported("a VM takes no copy-on-write mount"));
        }
        if count(MountMode::ReadWrite) > 1 {
            return Err((
                refusal::INPUT_NOT_ALLOWED,
                "a VM takes one read-write mount, the one its outputs are copied to".to_owned(),
            ));
        }
        if count(MountMode::ReadOnly) > MAX_VM_READ_ONLY {
            return Err((
                refusal::INPUT_NOT_ALLOWED,
                format!("a VM takes at most {MAX_VM_READ_ONLY} read-only mounts"),
            ));
        }
        Ok(())
    }
}
