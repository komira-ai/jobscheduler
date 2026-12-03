//! The roots a job may mount from, named in the agent's own configuration, and the
//! resolution of a message's [`Mount`] against them.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use js_agent_wire::{InputRef, Mount};

use super::runtime::ResolvedMount;

/// Why a mount was not resolved. The wire code is the same for all of them
/// ([`js_agent_wire::refusal::INVALID_MOUNT`]); the variant is for the log.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum MountError {
    /// The root name is not one the agent was given.
    #[error("the mount names a root this agent does not have")]
    UnknownRoot,
    /// The path does not exist below the root, or cannot be read.
    #[error("the mount path cannot be resolved below its root")]
    Unresolvable,
    /// The path leads out of the root, by `..`, an absolute part or a symbolic link.
    #[error("the mount path leaves its root")]
    Escapes,
    /// The canonical host path holds a character that a runtime's mount option cannot
    /// carry safely: a comma, a colon, a double quote (a value is CSV-quoted with it) or a
    /// control character. A link inside a root can
    /// lead to such a path even though the message's text cannot name one.
    #[error("the mount path holds a character a mount option cannot carry")]
    BadPath,
    /// The root was given as `--mount-root-ro` and the mount asks for read-write.
    #[error("the mount asks for read-write below a root that jobs may mount read-only only")]
    ReadWriteFromReadOnlyRoot,
}

/// The mount roots of this agent: names to canonical directories, each with its path as its
/// flag gave it, which a host path may also name it by ([`MountRoots::beneath`]) and which a
/// runtime that opens the root at each start follows ([`MountRoots::given`]).
///
/// A root is canonicalised once, when the agent starts. A mount is then resolved by
/// joining its path to the root, canonicalising the result (which follows every symbolic
/// link on the way) and requiring that it is still below the root: a link or a `..` that
/// leads out is refused whatever the wire validator already said about the text. The
/// canonical path is what the runtime mounts, never the message's text.
///
/// The canonical path must also be one a runtime's mount option can carry: no comma, no
/// colon, no double quote, no control character (see [`MountError::BadPath`]). A job with a read-write mount
/// can create such a directory name, and a link to it, inside a root.
///
/// # What this does not defend against
///
/// The resolution is a check at one moment; the runtime binds the path at a later one. A
/// job that holds a read-write mount inside a root can write in that root while another
/// job's mount is being set up: it can replace `shared/x`, checked as a directory of the
/// root, by a link to `/` between the check and the bind. Roots are read-write today, so
/// the window is real, not only the operator's to open. A backend that talks to a
/// container daemon cannot close it by opening the mount by file descriptor: the daemon is
/// another process and binds the path it is given (a `/proc/self/fd` path of the agent
/// means nothing to it). Such a backend re-verifies the mount after the bind, reading back
/// where the daemon bound it ([`CliRuntime`](crate::cli_runtime::CliRuntime) does, and
/// removes a container whose mounts differ). What stays open is the time between the
/// resolution here and the daemon's bind, and a link changed back after the bind: a root
/// shared by jobs of different trust is shared at their risk. A backend that binds in its
/// own process can close it fully by opening the mount with `openat2` and
/// `RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MountRoots {
    roots: BTreeMap<String, PathBuf>,
    /// Each root's path as the flag gave it, when absolute (the canonical path otherwise): a
    /// path that is or passes through a symbolic link (an alias a mount provider swaps to its
    /// current mount) names whatever the link leads to when it is opened, not what it led to
    /// when the agent started.
    given: BTreeMap<String, PathBuf>,
    /// The names of the roots given as `--mount-root-ro`: a mount from one is read-only.
    read_only: BTreeSet<String>,
}

impl MountRoots {
    /// The roots of `entries`, as `(name, path)` pairs, each path canonicalised.
    ///
    /// # Errors
    ///
    /// A name the wire would not accept in a mount, a name given twice, or a path that is
    /// not an existing directory. The text names the offending entry.
    pub fn new(entries: &[(String, PathBuf)]) -> Result<Self, String> {
        Self::with_read_only(entries, &[])
    }

    /// The roots of `entries` (`--mount-root`) and of `read_only` (`--mount-root-ro`): the
    /// latter are roots like the former, except that a mount from one must be read-only.
    /// The names of the two lists share one namespace.
    ///
    /// # Errors
    ///
    /// As [`MountRoots::new`]; a name given in both lists is given twice.
    pub fn with_read_only(
        entries: &[(String, PathBuf)],
        read_only: &[(String, PathBuf)],
    ) -> Result<Self, String> {
        Self::of_flags(entries, read_only, false)
    }

    /// As [`MountRoots::with_read_only`], but with `waiting` a `--mount-root-ro` that is not
    /// there yet is taken where it will be (`canonical_dir`): a provider's mount point is
    /// another daemon's to make, and an agent whose runtime looks a root up only per start (a
    /// Mac's native runtime, `crate::platform::READ_ONLY_ROOTS_WAIT`) must not depend on it at
    /// its own start. The crun runtime checks every root opens when the agent starts, so its
    /// agent is refused at once, as the update hook's check of the flags is.
    ///
    /// # Errors
    ///
    /// As [`MountRoots::with_read_only`]; with `waiting`, a `--mount-root-ro` that is not there
    /// and whose parent is not an existing directory.
    pub fn of_flags(
        entries: &[(String, PathBuf)],
        read_only: &[(String, PathBuf)],
        waiting: bool,
    ) -> Result<Self, String> {
        let (mut roots, mut given) = (BTreeMap::new(), BTreeMap::new());
        let all = entries
            .iter()
            .map(|entry| (entry, "--mount-root", false))
            .chain(
                read_only
                    .iter()
                    .map(|entry| (entry, "--mount-root-ro", waiting)),
            );
        for ((name, path), flag, planned) in all {
            let probe = Mount {
                root_name: name.clone(),
                rel: "x".to_owned(),
                ro: true,
            };
            probe
                .validate()
                .map_err(|_| format!("{flag} {name:?}: not a usable root name"))?;
            let canonical = canonical_dir(path, planned)
                .ok_or_else(|| format!("{flag} {name}: not an existing directory"))?;
            if !carries(&canonical) {
                return Err(format!(
                    "{flag} {name}: the path holds a comma, a colon, a double quote or a control character"
                ));
            }
            let as_given = Some(path.clone()).filter(|path| path.is_absolute() & carries(path));
            given.insert(name.clone(), as_given.unwrap_or_else(|| canonical.clone()));
            if roots.insert(name.clone(), canonical).is_some() {
                return Err(format!("{flag} {name}: given twice"));
            }
        }
        let read_only = read_only.iter().map(|(name, _)| name.clone()).collect();
        Ok(Self {
            roots,
            given,
            read_only,
        })
    }

    /// The canonical paths of the roots given as `--mount-root`, which jobs may mount
    /// read-write.
    pub fn writable_paths(&self) -> impl Iterator<Item = &Path> {
        self.roots
            .iter()
            .filter(|(name, _)| !self.read_only.contains(*name))
            .map(|(_, path)| path.as_path())
    }

    /// The canonical paths of all the roots.
    pub fn paths(&self) -> impl Iterator<Item = &Path> {
        self.roots.values().map(PathBuf::as_path)
    }

    /// Every root's name and canonical path, by name.
    pub fn named(&self) -> impl Iterator<Item = (&str, &Path)> {
        self.roots
            .iter()
            .map(|(name, path)| (name.as_str(), path.as_path()))
    }

    /// The canonical path of the root `name`, when there is one.
    pub fn root(&self, name: &str) -> Option<&Path> {
        self.roots.get(name).map(PathBuf::as_path)
    }

    /// The path of the root `name` as its flag gave it (its canonical path, for a flag that
    /// gave a relative one), when there is one: what a runtime that resolves the root at each
    /// start opens.
    pub fn given(&self, name: &str) -> Option<&Path> {
        self.given.get(name).map(PathBuf::as_path)
    }

    /// The root that the host path `path` (absolute, as a job start names it) lies beneath:
    /// the longest of the roots' paths, canonical or as given, that is a prefix of its text,
    /// by whole components; `None` when it lies beneath none. Nothing on the host is read:
    /// what lies beneath the root, links included, is the runtime's to open
    /// ([`js_contain::job_fs::open_beneath`]), so a link that leads out is refused when the
    /// path is opened, not here.
    pub fn beneath(&self, path: &str) -> Option<Beneath<'_>> {
        let path = Path::new(path);
        let named = self.roots.iter().flat_map(|(name, root)| {
            let given = self.given.get(name).unwrap_or(root);
            [(name, root, given, root), (name, root, given, given)]
        });
        named
            .filter_map(|(name, root, given, prefix)| {
                let rest = path.strip_prefix(prefix).ok()?;
                Some((name, root, given, prefix.components().count(), rest))
            })
            .max_by_key(|(_, _, _, depth, _)| *depth)
            .map(|(name, root, given, _, rest)| Beneath {
                name,
                root,
                given,
                rest: rest.to_owned(),
                read_only: self.read_only.contains(name),
            })
    }

    /// Resolves `mount` below its root.
    ///
    /// # Errors
    ///
    /// See [`MountError`].
    pub fn resolve(&self, mount: &Mount) -> Result<ResolvedMount, MountError> {
        let root = self.root(&mount.root_name).ok_or(MountError::UnknownRoot)?;
        if !mount.ro && self.read_only.contains(&mount.root_name) {
            return Err(MountError::ReadWriteFromReadOnlyRoot);
        }
        let host = fs::canonicalize(root.join(&mount.rel)).map_err(|_| MountError::Unresolvable)?;
        if !host.starts_with(root) {
            return Err(MountError::Escapes);
        }
        if !carries(&host) {
            return Err(MountError::BadPath);
        }
        Ok(ResolvedMount {
            host,
            target: format!("/mnt/{}/{}", mount.root_name, mount.rel),
            ro: mount.ro,
        })
    }

    /// Resolves the native input `input` below its root, read-only, with the input's `dest`
    /// as its target; `None` for a `stage` or a `tree` input, which names no root.
    ///
    /// # Errors
    ///
    /// See [`MountError`].
    pub fn resolve_input(&self, input: &InputRef) -> Option<Result<ResolvedMount, MountError>> {
        let InputRef::Mount {
            root_name,
            rel,
            dest,
        } = input
        else {
            return None;
        };
        let mount = Mount {
            root_name: root_name.clone(),
            rel: rel.clone(),
            ro: true,
        };
        let resolved = self.resolve(&mount).map(|resolved| ResolvedMount {
            target: dest.clone(),
            ..resolved
        });
        Some(resolved)
    }
}

/// Where a host path lies among the roots ([`MountRoots::beneath`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Beneath<'a> {
    /// The root's name.
    pub name: &'a str,
    /// The root's canonical path, as the agent found it when it started.
    pub root: &'a Path,
    /// The root's path as its flag gave it: what a runtime that resolves the root at each
    /// start opens.
    pub given: &'a Path,
    /// The rest of the path below the root: relative, empty for the root itself.
    pub rest: PathBuf,
    /// The root was given as `--mount-root-ro`: nothing beneath it may be mounted
    /// read-write.
    pub read_only: bool,
}

/// The canonical path of the directory `path`, or `None` when it is no directory. With
/// `planned`, a `path` that is not there at all (not even a link) is the canonical path of
/// its parent, which must be an existing directory, joined with its last name: the place a
/// directory made later (a mount point another daemon makes) will be at, as a canonical path
/// spells it once it is there.
pub(crate) fn canonical_dir(path: &Path, planned: bool) -> Option<PathBuf> {
    match fs::canonicalize(path) {
        Ok(found) => found.is_dir().then_some(found),
        Err(_) if planned && fs::symlink_metadata(path).is_err() => {
            let name = path.file_name()?;
            let parent = fs::canonicalize(path.parent().unwrap_or(path)).ok()?;
            parent.is_dir().then(|| parent.join(name))
        }
        Err(_) => None,
    }
}

/// Whether a runtime's mount option can carry `path` as it is: text with no comma (the
/// option separator), no colon (the separator of the short mount form), no double quote
/// (the quote of a value in the option list) and no control character. A path that is
/// not text cannot be.
fn carries(path: &Path) -> bool {
    path.to_str().is_some_and(|text| {
        !text
            .chars()
            .any(|c| matches!(c, ',' | ':' | '"') || c.is_control())
    })
}
