# The golden `config.json` files, ported from the golden tests of crates/js-contain/src/oci/spec.rs
# (`the_config_matches_its_golden_file`), crates/js-contain/src/oci/fuse_spec_tests.rs
# (`the_fuse_config_matches_its_golden_file`, `the_device_only_config_matches_its_golden_file`) and
# crates/js-contain/src/oci/host_spec_tests.rs (`the_host_config_matches_its_golden_file`). The four files of
# crates/js-contain/tests/fixtures/ are staged as test data `fixtures/<name>`; each holds the text of the values `spec()` of
# crates/js-contain/src/container.rs's tests gives (placed as `config_of` in spec.rs places it), written by this package's
# `action_config` and komira's `config_json`.
#
# As in Rust, a contained job's seccomp entries are written as their count in the golden (`"syscalls": "26 entries"`), so the
# test does the same to the text it compares.
#
# Differences from the Rust tests:
#   - Rust parses the bytes to JSON and compares values (then the pretty text with a newline); the test compares the bytes
#     themselves, which is stricter (key order, spacing, the final newline).
#   - The entries behind the counts are pinned by test_hardening.mojo (the resolved filter of each architecture).
#
# Catches: a config whose bytes differ from the Rust writer's for the same job: a key, a value, an order of mounts, a capability
# set, a device section or a count of seccomp entries that moved; a fuse job whose golden is the plain job's, a device-only job
# that holds a capability, and a host job that is given a hostname, a mask or a filter.

from std.testing import assert_equal, assert_true

from js_contain import (
    ContainerLimits,
    ContainerSpec,
    DaemonIds,
    DeviceNode,
    EnvVar,
    HostMount,
    Isolation,
    Placement,
    SharedMount,
    config_text,
)

comptime _GOLDEN = "fixtures/"


def _read(name: String) raises -> String:
    with open(_GOLDEN + name, "r") as f:
        return f.read()


def _repeat(c: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _spec() -> ContainerSpec:
    """`spec()` of crates/js-contain/src/container.rs's tests."""
    var digest = "sha256:" + _repeat("a", 64)
    var env: List[EnvVar] = [EnvVar(String("PATH"), String("/bin"))]
    var argv: List[String] = ["tool", "--flag", "a b"]
    var mounts = List[HostMount]()
    mounts.append(HostMount(String("/scratch"), String("/scratch/lease-1-2/job"), False, True, False))
    mounts.append(HostMount(String("/tmp"), String("/scratch/.tmp-lease-1-2/tmp"), False, False, True))
    mounts.append(HostMount(String("/var/tmp"), String("/scratch/.tmp-lease-1-2/var-tmp"), False, False, True))
    mounts.append(HostMount(String("/workspace"), String("/srv/mount-root"), False, True, False))
    mounts.append(HostMount(String("/run/js-files"), String("/run/js-agent/files/1-2"), True, True, False))
    return ContainerSpec(
        name=String("lease-1-2"),
        image="docker.io/library/busybox@" + digest,
        image_digest=digest.copy(),
        dir=String("/scratch/lease-1-2"),
        mounted_root=None,
        cgroup_parent=String("/js.slice/actions/lease-1-2"),
        isolation=Isolation.CONTAINED,
        exec_root=String("/job/root"),
        input_root=String("/scratch/lease-1-2/root"),
        upper=String("/scratch/lease-1-2/upper"),
        overlay_work=String("/scratch/lease-1-2/work"),
        working_directory=String("pkg"),
        env=env^,
        argv=argv^,
        limits=ContainerLimits(pids=101, shm_mib=102, nofile=103, nproc=104, run_mib=106),
        shared=List[SharedMount](),
        mounts=mounts^,
        devices=List[DeviceNode](),
        fuse=False,
        fuse_device=False,
        listen_ports=List[UInt16](),
    )


def _placement() -> Placement:
    """`config_of`'s placement in crates/js-contain/src/oci/spec.rs."""
    return Placement(
        rootfs=String("/scratch/oci-images/aaaa/rootfs"),
        cgroup=String("/js.slice/actions/lease-1-2"),
        ids=DaemonIds(990, 991, 100000, 200000),
        arch=String("amd64"),
        init=String("/scratch/oci-bin/js-init"),
        init_dest=String("/dev/js-init"),
        route_wait_secs=0,
    )


def _summarised(text: String) raises -> String:
    """`text` with its `"syscalls": [...]` array written as its count, as the Rust golden test writes it."""
    var lines = text.split("\n")
    var out = String()
    var i = 0
    var found = False
    while i < len(lines):
        var line = String(lines[i])
        if line.endswith('"syscalls": ['):
            found = True
            var key = String('"syscalls": [')
            var indent = String(line[byte=0 : line.byte_length() - key.byte_length()])
            var entries = 0
            i += 1
            while not String(lines[i]).startswith(indent + "]"):
                if String(lines[i]) == indent + "  {":
                    entries += 1
                i += 1
            var close = String(lines[i])
            var tail = String(close[byte = indent.byte_length() + 1 : close.byte_length()])
            out += String(indent, '"syscalls": "', entries, ' entries"', tail)
        else:
            out += line
        if i < len(lines) - 1:
            out += "\n"
        i += 1
    assert_true(found, "a syscalls array was written")
    return out^


# Catches: a contained job's config that differs in any byte from the Rust writer's golden file.
def test_the_config_matches_its_golden_file() raises:
    var written = config_text(_spec(), _placement())
    assert_equal(_summarised(written), _read("oci-action-config.golden.json"))


# Catches: a fuse job given the plain job's config (no capability, no device, no `io_uring` entry), or a count of filter entries
# other than the plain job's 26 plus the one entry of the three `io_uring` calls.
def test_the_fuse_config_matches_its_golden_file() raises:
    var spec = _spec()
    spec.fuse = True
    var written = config_text(spec, _placement())
    assert_equal(_summarised(written), _read("oci-action-config-fuse.golden.json"))
    assert_true('"syscalls": "27 entries"' in _read("oci-action-config-fuse.golden.json"))


# Catches: a device-only job that holds `CAP_SYS_ADMIN` or the fuse filter, or one that is given no node or no device rule.
def test_the_device_only_config_matches_its_golden_file() raises:
    var spec = _spec()
    spec.fuse_device = True
    var written = config_text(spec, _placement())
    assert_equal(_summarised(written), _read("oci-action-config-fuse-device.golden.json"))


# Catches: a host job given a hostname, annotations, id mappings, namespaces, a mount, a mask or a seccomp filter, a capability
# set that is not every capability, or the contained job's `noNewPrivileges`.
def test_the_host_config_matches_its_golden_file() raises:
    var spec = _spec()
    spec.isolation = Isolation.HOST
    spec.exec_root = String("/scratch/runs/r1")
    spec.working_directory = String()
    spec.mounts = List[HostMount]()
    var placement = _placement()
    placement.route_wait_secs = 7
    assert_equal(config_text(spec, placement), _read("oci-host-config.golden.json"))


def main() raises:
    test_the_config_matches_its_golden_file()
    test_the_fuse_config_matches_its_golden_file()
    test_the_device_only_config_matches_its_golden_file()
    test_the_host_config_matches_its_golden_file()
    print("test_spec_goldens: PASS")
