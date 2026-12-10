//! What a VM run is given of its job's mounts, and what it gives back
//! (`docs/design/vm-leases-linux.md`, section 9.4).
//!
//! A job's `READ_ONLY` mounts reach the guest as read-only disks of their own, one per mount,
//! made by the driver from the mount's resolved host directory ([`VmMountMode::ReadOnly`]).
//! The job's one `READ_WRITE` mount, its put mount, never reaches the guest: the guest binds
//! the directory `m/<index>` of its outputs disk at the mount's target
//! ([`VmMountMode::ReadWrite`]), and after the guest has ended the driver copies the job's
//! declared outputs from there into the put mount's host directory ([`OutputCopy`]).
//!
//! Every field here is optional on the line protocol ([`crate::protocol`]): a request without
//! them is a run with no mounts and no outputs, as before they existed, and a reader that does
//! not know them skips them.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

/// The directory of the outputs disk under which the guest binds the put mount: the put
/// mount with index `i` is the directory `m/<i>` of the disk.
pub const OUTPUTS_MOUNTS_DIR: &str = "m";

/// The path below the outputs disk of the file `rest` below the put mount with index
/// `index`: `m/<index>/<rest>`.
#[must_use]
pub fn disk_path(index: u32, rest: &str) -> String {
    format!("{OUTPUTS_MOUNTS_DIR}/{index}/{rest}")
}

/// How one mount of the job reaches the guest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum VmMountMode {
    /// A `READ_ONLY` mount: a read-only disk of its own, made from `source`.
    ReadOnly {
        /// The mount's resolved host directory, which the disk is a copy of.
        source: PathBuf,
    },
    /// The `READ_WRITE` mount, the put mount: the directory `m/<index>` of the outputs disk.
    ReadWrite,
}

/// One mount of the job, as a VM run is given it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VmMount {
    /// The mount's place in the job's mounts. It names the mount's disk (`inputs-<index>`)
    /// and its directory on the outputs disk.
    pub index: u32,
    /// Where the guest sees it: an absolute path.
    pub target: String,
    /// Whether the guest mounts it `noexec`.
    #[serde(default)]
    pub no_exec: bool,
    /// Read-only, from a host directory, or the put mount.
    #[serde(flatten)]
    pub mode: VmMountMode,
}

/// The host ids the driver writes the copied outputs with: those a container job's own
/// writes have on the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnerIds {
    /// The user id.
    pub uid: u32,
    /// The group id.
    pub gid: u32,
}

/// The outputs [`crate::VmDriver::collect`] copies into the put mount once the guest has
/// ended.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OutputCopy {
    /// The put mount's index: each output is read from `m/<index>/<path>` of the outputs
    /// disk.
    pub index: u32,
    /// Each output, as a plain relative path below the put mount's target (no `.`, `..` or
    /// empty component), in the job's order.
    pub outputs: Vec<String>,
    /// The put mount's resolved host directory, which each output is written beneath, at
    /// its path.
    pub put_dir: PathBuf,
    /// The ids the written files and the directories made for them get.
    pub owner: OwnerIds,
}

/// How the copy of one output went ([`crate::Collected::outputs`]).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OutputCopied {
    /// The output, as [`OutputCopy::outputs`] named it.
    pub path: String,
    /// Why it was not copied; `None` when it was.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Asserts the spelling of a mount on the wire: a read-only one carries its source next
    /// to `mode`, the put mount none, and `no_exec` may be left out. Catches a rename that
    /// would leave an agent and its `js-vmm` speaking past each other.
    #[test]
    fn a_mount_is_spelled_flat_with_its_mode() {
        let ro = VmMount {
            index: 0,
            target: "/work/src".to_owned(),
            no_exec: true,
            mode: VmMountMode::ReadOnly {
                source: PathBuf::from("/srv/trees/a"),
            },
        };
        assert_eq!(
            serde_json::to_value(&ro).unwrap(),
            json!({"index": 0, "target": "/work/src", "no_exec": true, "mode": "read_only",
                   "source": "/srv/trees/a"})
        );
        let put: VmMount = serde_json::from_value(
            json!({"index": 3, "target": "/work/.kbf-out", "mode": "read_write"}),
        )
        .unwrap();
        assert_eq!(
            put,
            VmMount {
                index: 3,
                target: "/work/.kbf-out".to_owned(),
                no_exec: false,
                mode: VmMountMode::ReadWrite,
            }
        );
        let sourceless = json!({"index": 1, "target": "/a", "mode": "read_only"});
        assert!(serde_json::from_value::<VmMount>(sourceless).is_err());
        let unknown = json!({"index": 1, "target": "/a", "mode": "copy_on_write"});
        assert!(serde_json::from_value::<VmMount>(unknown).is_err());
    }

    /// Asserts an output's path on the outputs disk. Catches an output looked for outside the
    /// put mount's directory of the disk.
    #[test]
    fn an_output_lies_below_its_mounts_directory_of_the_disk() {
        assert_eq!(disk_path(2, "pack"), "m/2/pack");
        assert_eq!(disk_path(0, "a/b/c"), "m/0/a/b/c");
    }

    /// Asserts a copied output is spelled without an error key, and a failed one with it.
    /// Catches a `null` an older agent would have to know.
    #[test]
    fn a_copied_output_has_no_error_key() {
        let ok = OutputCopied {
            path: "pack".to_owned(),
            error: None,
        };
        assert_eq!(serde_json::to_value(&ok).unwrap(), json!({"path": "pack"}));
        let failed = OutputCopied {
            path: "x".to_owned(),
            error: Some("missing".to_owned()),
        };
        let line = serde_json::to_string(&failed).unwrap();
        assert_eq!(line, r#"{"path":"x","error":"missing"}"#);
        assert_eq!(serde_json::from_str::<OutputCopied>(&line).unwrap(), failed);
    }
}
