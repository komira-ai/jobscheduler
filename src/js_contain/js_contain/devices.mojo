# =============================================================================
# devices.mojo: the host devices a job's container is given.
#
# The port of `crates/js-contain/src/oci/devices.rs`. The nodes of
# `ContainerSpec.devices` (the GPUs its run booked) are each written at their
# own path in `linux.devices`, and the rules of the container's device cgroup
# in `linux.resources.devices` deny every device first and then allow each
# given node, by its type, major and minor, to be read and written. A
# container given no device gets neither section. A container given the FUSE
# device (`fuse` or `fuse_device`) is given `/dev/fuse` once, after the
# booked GPUs' nodes, and gets the same sections for it.
#
# Differences from Rust: the results are komira's `Device` and `DeviceRule`.
# =============================================================================

from oci_runtime import Device, DeviceKind, DeviceRule

from .container import ContainerSpec, DeviceNode

comptime DEVICE_MODE: UInt32 = 0o666
"""The widest permission bits a container's device node is given: read and
write for everyone. A node whose own bits are narrower keeps them (the two are
intersected)."""

comptime DEVICE_ACCESS: StaticString = "rw"
"""What a rule lets the job do with a node it is given: read and write it (not
`mknod`)."""

comptime DENY_ALL: StaticString = "rwm"
"""The access of the rule every device rule list starts with: every device,
every access, denied."""


def fuse_node() -> DeviceNode:
    """The kernel's FUSE device, as a node: `/dev/fuse`, character 10:229,
    owned by root, with the widest mode a container's node is given."""
    return DeviceNode(String("/dev/fuse"), 10, 229, 0, 0, DEVICE_MODE)


def given(spec: ContainerSpec) -> List[DeviceNode]:
    """The nodes `spec`'s container is given: those of `spec.devices`, then
    the FUSE node when `spec.fuse` or `spec.fuse_device` is set."""
    var nodes = spec.devices.copy()
    if spec.fuse or spec.fuse_device:
        nodes.append(fuse_node())
    return nodes^


def nodes(spec: ContainerSpec) -> List[Device]:
    """The `linux.devices` entries of `spec`: one character device per node
    `given`, at the node's path, with its major and minor numbers, its owner
    and its permission bits within `DEVICE_MODE`."""
    var out = List[Device]()
    for node in given(spec):
        out.append(
            Device(
                path=node.path,
                kind=DeviceKind.CHAR,
                major=Int64(node.major),
                minor=Int64(node.minor),
                file_mode=Optional[UInt32](node.mode & DEVICE_MODE),
                uid=Optional[UInt32](node.uid),
                gid=Optional[UInt32](node.gid),
            )
        )
    return out^


def rules(spec: ContainerSpec) -> List[DeviceRule]:
    """The `linux.resources.devices` rules of `spec`: every device denied,
    then each node `given` allowed `DEVICE_ACCESS`."""
    var out = List[DeviceRule]()
    out.append(DeviceRule(allow=False, access=String(DENY_ALL)))
    for node in given(spec):
        out.append(
            DeviceRule(
                allow=True,
                access=String(DEVICE_ACCESS),
                kind=Optional[DeviceKind](DeviceKind.CHAR),
                major=Optional[Int64](Int64(node.major)),
                minor=Optional[Int64](Int64(node.minor)),
            )
        )
    return out^
