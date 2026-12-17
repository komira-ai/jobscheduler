//! The FUSE root in tierstore's place: `/dev/fuse` opened, mounted at the provider's root as
//! tierstore mounts its own (`allow_other`, `default_permissions`, by root), and served on a
//! thread of the driver's from a `js_blackbox::fuse::Tree` the scenarios fill and switch between
//! serving and dead. The kernel checks every caller's permission against the owners and modes the
//! tree answers; the tree refuses to list the root, as tierstore's does.

use std::fs::{File, OpenOptions};
use std::io::{Read as _, Write as _};
use std::os::fd::AsRawFd as _;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use js_blackbox::fuse::{BUFFER, Health, Owner, Tree, mount_data};
use nix::mount::{MsFlags, mount};

/// The FUSE root, served until the guest is destroyed.
pub struct Root {
    tree: Arc<Mutex<Tree>>,
}

impl Root {
    /// Makes `at` (a directory, made when missing), mounts a FUSE file system there served by
    /// this process, and serves it on a thread of its own.
    ///
    /// # Errors
    ///
    /// A line naming the step that failed: the directory, `/dev/fuse`, or the mount.
    pub fn mount(at: &Path) -> Result<Root, String> {
        std::fs::create_dir_all(at).map_err(|e| format!("make {}: {e}", at.display()))?;
        let device = OpenOptions::new()
            .read(true)
            .write(true)
            .open("/dev/fuse")
            .map_err(|e| format!("open /dev/fuse: {e}"))?;
        let data = mount_data(device.as_raw_fd());
        mount(
            Some("js-blackbox-trees"),
            at,
            Some("fuse"),
            MsFlags::MS_NOSUID | MsFlags::MS_NODEV,
            Some(data.as_str()),
        )
        .map_err(|e| format!("mount a FUSE file system at {}: {e}", at.display()))?;
        let tree = Arc::new(Mutex::new(Tree::new()));
        let served = Arc::clone(&tree);
        std::thread::spawn(move || serve(&device, &served));
        Ok(Root { tree })
    }

    /// The tree the root serves.
    fn tree(&self) -> MutexGuard<'_, Tree> {
        self.tree.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Adds the directory `path` (relative to the root) owned by `owner`, and the file `file` in
    /// it, owned by `owner` with the mode 0644 tierstore gives a tree's files, holding `bytes`.
    ///
    /// # Errors
    ///
    /// A line naming the path the tree refused.
    pub fn add_tree(
        &self,
        path: &str,
        owner: &Owner,
        (file, bytes): (&str, &[u8]),
    ) -> Result<(), String> {
        let mut tree = self.tree();
        tree.add_dir(path, owner)?;
        let file_owner = Owner {
            mode: 0o644,
            ..owner.clone()
        };
        tree.add_file(&format!("{path}/{file}"), &file_owner, bytes)
    }

    /// Makes the root serve, or answer `EIO` to everything.
    pub fn set_health(&self, health: Health) {
        self.tree().set_health(health);
    }
}

/// Serves the requests the kernel sends on `device` from `tree`, one at a time, until the file
/// system is gone.
fn serve(mut device: &File, tree: &Mutex<Tree>) {
    let mut request = vec![0_u8; BUFFER];
    loop {
        let len = match device.read(&mut request) {
            Ok(0) => return,
            Ok(len) => len,
            // A request the kernel took back before it was read (`ENOENT`), or a signal.
            Err(e) if matches!(e.raw_os_error(), Some(nix::libc::ENOENT | nix::libc::EINTR)) => {
                continue;
            }
            Err(e) => {
                // `ENODEV`: unmounted; anything else ends the stand-in too, said once.
                if e.raw_os_error() != Some(nix::libc::ENODEV) {
                    eprintln!("mount-provider: the FUSE root stopped serving: {e}");
                }
                return;
            }
        };
        let reply = tree
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .answer(&request[..len]);
        if let Some(reply) = reply {
            // A reply to a request the kernel has interrupted is refused (`ENOENT`): nothing to do.
            let _ = device.write_all(&reply);
        }
    }
}
