# =============================================================================
# layout.mojo: where a runtime keeps the leases it makes, as the adoption reads
# it: the cgroup mount and the cgroup the leases' cgroups are made in, the
# store's scratch directory, and the directory the leases are made in beside
# the runs' directories.
#
# The port of `cgroup_dir` of `crates/js-agent/src/crun/dirs.rs` and of
# `LeaseCgroup::at(mount, actions, name)` as the runtime makes it
# (`crates/js-agent/src/crun/adopt.rs`), over the lease directories of
# `lease_dirs`.
#
# Differences from Rust: the layout is one value the runtime's settings make
# (`CrunSettings.layout`), not fields of the runtime and of the `Oci`.
# =============================================================================

from cgroup import CgroupError
from js_contain import LeaseCgroup

from .lease_dirs import LeaseDirs
from .lease_dirs import lease_dirs as make_lease_dirs
from .paths import join_path


struct Layout(Copyable, Movable):
    """Where a runtime keeps the leases it makes."""

    var mount: String
    """The cgroup mount."""
    var actions: String
    """The cgroup the leases' cgroups are made in, relative to the mount
    (`/js.slice/actions`): its last component is `actions`."""
    var scratch: String
    """The scratch directory of the store: the ledger is in it, and so are the
    leases of an agent from before they were beside the runs."""
    var leases_in: Optional[String]
    """The directory the leases are made in, beside the runs' directories;
    none: in the scratch directory."""

    def __init__(
        out self,
        var mount: String,
        var actions: String,
        var scratch: String,
        var leases_in: Optional[String] = None,
    ):
        self.mount = mount^
        self.actions = actions^
        self.scratch = scratch^
        self.leases_in = leases_in^

    def leases_beside(self) -> Bool:
        """Whether the leases are made beside the runs' directories."""
        return Bool(self.leases_in)

    def lease_dirs(self, name: String) -> LeaseDirs:
        """The directories of the lease `name`: `<leases_in>/.lease-<name>`, or
        `<scratch>/<name>` with no `leases_in`."""
        return make_lease_dirs(self.scratch, self.leases_in, name)

    def cgroup_for(self, name: String) raises CgroupError -> LeaseCgroup:
        """The cgroup this layout names for the lease `name`: `<actions>/<name>`
        under the mount. Nothing is touched.

        Raises:
            `CgroupError` for a name a cgroup cannot have.
        """
        return LeaseCgroup.at(self.mount, self.actions, name)

    def derived_cgroup(self, name: String) -> Optional[LeaseCgroup]:
        """`cgroup_for`, none for a name a cgroup cannot have."""
        return self.cgroup_in(self.actions, name)

    def cgroup_in(self, parent: String, name: String) -> Optional[LeaseCgroup]:
        """The lease cgroup `name` below `parent` (relative to the mount)."""
        try:
            return Optional[LeaseCgroup](LeaseCgroup.at(self.mount, parent, name))
        except:
            return None


def cgroup_dir(mount: String, name: String) -> String:
    """The directory of the cgroup `name` (relative to `mount`, starting with
    `/`)."""
    var rest = name.copy()
    while rest.startswith("/"):
        var tail = String(rest[byte=1 : rest.byte_length()])
        rest = tail^
    if rest.byte_length() == 0:
        return mount.copy()
    return join_path(mount, rest)
