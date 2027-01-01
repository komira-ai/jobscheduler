# =============================================================================
# test_start.mojo: the start a placement is sent, and every reason one is not:
# what a start carries of the job and of its booking, the starts the wire
# cannot carry, the host and whole-host starts, the rootfs fields, the mount
# providers and the Xcode build.
#
# The port of the tests of crates/js-lease-server/src/job_start_tests.rs
# `a_start_carries_the_job_and_what_its_allocation_booked`,
# `a_start_carries_the_time_the_job_was_placed_in_milliseconds`,
# `a_start_the_wire_cannot_carry_says_why`,
# `a_host_job_start_carries_its_isolation_and_goes_only_to_a_host_that_reports_host_jobs`,
# `a_whole_host_start_books_the_hosts_shape_and_the_allocations_wall_limit`,
# `a_start_carries_the_layers_mounts_and_host_ports_as_the_record_holds_them`,
# `a_job_with_any_rootfs_field_is_not_sent_to_a_host_without_layered_rootfs`,
# `a_job_without_rootfs_fields_starts_on_any_host_with_none_of_their_keys`,
# `a_job_of_layers_alone_starts_with_an_empty_image`,
# `a_layer_the_wire_refuses_is_unsendable_naming_the_code_and_field`,
# `a_job_requiring_a_provider_is_not_sent_to_a_host_that_does_not_report_it`,
# `a_start_carries_the_xcode_build_its_job_names` and
# `a_job_naming_an_xcode_is_not_sent_to_a_host_that_does_not_list_it`. The
# native and sizing tests of that file are in test_start_bundle.mojo and
# test_start_sizing.mojo.
#
# Differences from the Rust tests: a start has no `==`, so the lists of layers,
# mounts and host ports are compared by their JSON; the keys a start leaves out
# of its JSON are looked up in its text; an `Unsendable` is compared by value
# and its `to_string` is `String(...)`.
# Catches: a start that drops a field or carries the job's request instead of
# the booking; a placement time in seconds or nanoseconds; a start sent with
# something the host would refuse or misread; an isolation dropped from the
# start; a whole-host start that books nothing, drops the disk or names
# invented devices; a list dropped, reordered or rewritten; a job started on an
# agent that would ignore its layers; a build dropped from the start.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import mount_provider_key
from js_jobs import (
    Booked,
    DeclaredPort,
    FileDigest,
    JobFiles,
    JobId,
    NetworkPolicy,
)
from js_jobs import Isolation as JobIsolation
from js_jobs._ordered import OrderedMap
from js_state import StoreTime
from js_types import JobNetwork, Resources
from js_wire import (
    HostPort,
    Isolation,
    JobMount,
    Layer,
    MountMode,
    NetworkCeiling,
    PortRange,
)

from js_server_passes.start import Unsendable
from js_server_passes.testing import booked_share, image
from js_server_passes.testing_start import (
    allow_list,
    build,
    build_with,
    bytes_of,
    context,
    has_key,
    host_layer,
    host_port,
    host_ports_text,
    layered,
    layers_text,
    mount_of,
    mounts_text,
    provided,
    records,
    refused,
    refused_with,
    with_xcode,
)


def test_a_start_carries_the_job_and_what_its_allocation_booked() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    var start = build(job, allocation, allow_list())
    assert_equal(start.job_id, "job-a")
    assert_equal(start.allocation_id, String(allocation.allocation_id))
    assert_equal(start.image, image())
    assert_equal(len(start.command), 2)
    assert_equal(start.command[0], "run")
    assert_equal(start.command[1], "--fast")
    assert_equal(start.env.get(String("MODE")).value(), "test")
    assert_equal(len(start.files), 1)
    assert_equal(start.files[0].name, "upload")
    assert_equal(start.files[0].contents, "https://store/put")
    assert_true(start.network == JobNetwork.AllowList)
    assert_equal(len(start.ports), 1)
    assert_equal(start.ports[0].host, UInt16(8080))
    assert_equal(start.ports[0].container, UInt16(80))
    assert_equal(start.wall_ms, UInt64(600_000))
    assert_equal(start.booked.disk_bytes.value(), UInt64(2) << 30)

    allocation.booked = Booked.shape(500, UInt64(1) << 20, 0, 0, 0)
    var wide = job.copy()
    wide.spec.network = NetworkPolicy.Open
    wide.spec.ports.clear()
    var ceiling = NetworkCeiling(JobNetwork.Open, List[PortRange]())
    var opened = build(wide, allocation, ceiling^)
    assert_true(opened.network == JobNetwork.Open)
    assert_equal(opened.booked.cpu_millis, UInt64(500))
    assert_equal(opened.booked.memory_bytes, UInt64(1) << 20)
    assert_false(Bool(opened.booked.disk_bytes))
    assert_equal(len(opened.booked.gpu_indices), 0)
    assert_false(Bool(opened.booked.open_files))


def test_a_start_carries_the_time_the_job_was_placed_in_milliseconds() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    job.placed_at = Optional[StoreTime](StoreTime(UInt64(1_800_000_123_456_789) * 1000))
    var start = build(job, allocation, allow_list())
    assert_equal(start.placed_at_ms.value(), UInt64(1_800_000_123_456))

    job.placed_at = None
    var unplaced = build(job, allocation, allow_list())
    assert_false(Bool(unplaced.placed_at_ms))


def test_a_start_the_wire_cannot_carry_says_why() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    var whole = allocation.copy()
    whole.booked = Booked.whole_host()
    assert_equal(refused(job, whole, allow_list()), Unsendable.no_host_shape())
    var gpus = allocation.copy()
    gpus.booked = Booked.shape(1000, UInt64(1) << 30, 0, 2, 0)
    assert_equal(refused(job, gpus, allow_list()), Unsendable.gpu_indices(2))
    assert_equal(refused(job, allocation, NetworkCeiling()), Unsendable.above_ceiling())
    var unforwarded = job.copy()
    unforwarded.spec.ports[0] = DeclaredPort(host=9090, container=80)
    assert_equal(refused(unforwarded, allocation, allow_list()), Unsendable.above_ceiling())
    var binary = job.copy()
    var files = binary.spec.files.contents().value().copy()
    var blob = List[UInt8]()
    blob.append(0xFF)
    blob.append(0xFE)
    _ = files.insert("blob", blob^)
    binary.spec.files = JobFiles.of_contents(files^)
    assert_equal(refused(binary, allocation, allow_list()), Unsendable.file_not_text("blob"))
    # An ended job's files are digests: there are no contents to send, and
    # none is made up.
    var digested = job.copy()
    var digests = OrderedMap[String, FileDigest]()
    _ = digests.insert("upload", FileDigest.of(bytes_of("https://store/put")))
    digested.spec.files = JobFiles.of_digests(digests^)
    assert_equal(refused(digested, allocation, allow_list()), Unsendable.files_digested())
    assert_equal(String(Unsendable.files_digested()), "the job's files hold digests, not contents")
    var endless = job.copy()
    endless.spec.wall_limit_secs = UInt64.MAX
    assert_equal(refused(endless, allocation, allow_list()), Unsendable.wall_limit())
    assert_equal(String(Unsendable.wall_limit()), "the wall limit overflows")
    var dashed = job.copy()
    dashed.id = JobId.parse("-job")
    assert_equal(
        refused(dashed, allocation, allow_list()),
        Unsendable.invalid("invalid-job", "job_id"),
    )
    assert_equal(
        String(Unsendable.invalid("invalid-job", "job_id")),
        "the start breaks the wire's rule invalid-job on job_id",
    )
    assert_equal(
        String(Unsendable.no_host_shape()),
        "the allocation books the whole host and the host's shape is not known",
    )
    assert_equal(
        String(Unsendable.gpu_indices(2)),
        "the allocation books 2 GPUs and no record names their device indices",
    )
    assert_equal(
        String(Unsendable.above_ceiling()),
        "the job's network is above what the host reports it gives",
    )
    assert_equal(String(Unsendable.file_not_text("blob")), "the file blob is not UTF-8 text")


def test_a_host_job_start_carries_its_isolation_and_goes_only_to_a_host_that_reports_host_jobs() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    var reports = context(allow_list())
    reports.host_jobs = True
    var contained = build_with(job, allocation, reports)
    assert_true(contained.isolation == Isolation.Contained)
    var on_the_machine = job.copy()
    on_the_machine.spec.constraints.isolation = JobIsolation.Host
    var host = build_with(on_the_machine, allocation, reports)
    assert_true(host.isolation == Isolation.Host)
    assert_equal(
        refused(on_the_machine, allocation, allow_list()),
        Unsendable.host_jobs_not_reported(),
    )
    assert_equal(
        String(Unsendable.host_jobs_not_reported()),
        "the job runs on the machine itself and the host does not report host-jobs",
    )


def test_a_whole_host_start_books_the_hosts_shape_and_the_allocations_wall_limit() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    allocation.booked = Booked.whole_host()
    var host = Resources.new(8000, UInt64(16) << 30, 0, None)
    var shaped = context(allow_list())
    shaped.shape = Optional[Resources](host.copy())
    var start = build_with(job, allocation, shaped)
    assert_equal(start.booked.cpu_millis, UInt64(8000))
    assert_equal(start.booked.memory_bytes, UInt64(16) << 30)
    assert_false(Bool(start.booked.disk_bytes))
    assert_equal(len(start.booked.gpu_indices), 0)
    assert_false(Bool(start.booked.open_files))
    assert_equal(start.wall_ms, UInt64(600_000))

    var with_disk = host.copy().with_disk_bytes(UInt64(5) << 30)
    allocation.wall_limit_secs = Optional[UInt64](90)
    shaped.shape = Optional[Resources](with_disk^)
    var disked = build_with(job, allocation, shaped)
    assert_equal(disked.booked.disk_bytes.value(), UInt64(5) << 30)
    assert_equal(disked.wall_ms, UInt64(90_000))

    var gpus = Resources.new(8000, UInt64(16) << 30, 2, Optional[String]("a100"))
    shaped.shape = Optional[Resources](gpus^)
    assert_equal(refused_with(job, allocation, shaped), Unsendable.gpu_indices(2))


def test_a_start_carries_the_layers_mounts_and_host_ports_as_the_record_holds_them() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    var layers = List[Layer]()
    layers.append(host_layer("/opt/tools"))
    layers.append(Layer.from_image("team/base@sha256:" + "b" * 64))
    var mounts = List[JobMount]()
    mounts.append(mount_of("/data/in", "/in"))
    var work = mount_of("/data/work", "/cache")
    work.mode = MountMode.CopyOnWrite
    work.sub_path = Optional[String]("sub/dir")
    work.no_exec = True
    mounts.append(work^)
    var host_ports = List[HostPort]()
    host_ports.append(host_port(5432))
    var remapped = host_port(7000)
    remapped.container_port = Optional[UInt16](6000)
    host_ports.append(remapped^)
    job.spec.layers = layers.copy()
    job.spec.mounts = mounts.copy()
    job.spec.host_ports = host_ports.copy()
    var start = build_with(job, allocation, layered(allow_list(), True))
    assert_equal(layers_text(start.layers), layers_text(layers))
    assert_equal(mounts_text(start.mounts), mounts_text(mounts))
    assert_equal(host_ports_text(start.host_ports), host_ports_text(host_ports))
    assert_equal(len(start.layers), 2)
    assert_equal(len(start.mounts), 2)
    assert_equal(len(start.host_ports), 2)
    assert_equal(start.image, image())


def test_a_job_with_any_rootfs_field_is_not_sent_to_a_host_without_layered_rootfs() raises:
    var made = records()
    var allocation = made[1].copy()
    var names = List[String]()
    names.append("layers")
    names.append("mounts")
    names.append("host ports")
    for which in range(3):
        var job = made[0].copy()
        if which == 0:
            job.spec.layers.append(host_layer("/opt/tools"))
        elif which == 1:
            job.spec.mounts.append(mount_of("/data/in", "/in"))
        else:
            job.spec.host_ports.append(host_port(5432))
        assert_equal(
            refused_with(job, allocation, layered(allow_list(), False)),
            Unsendable.rootfs_not_reported(),
            msg=names[which],
        )
        _ = build_with(job, allocation, layered(allow_list(), True))
    assert_equal(
        String(Unsendable.rootfs_not_reported()),
        "the job names layers, mounts or host ports and the host does not report layered-rootfs",
    )


def test_a_job_without_rootfs_fields_starts_on_any_host_with_none_of_their_keys() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    for reported in range(2):
        var start = build_with(job, allocation, layered(allow_list(), reported == 1))
        assert_equal(len(start.layers), 0)
        assert_equal(len(start.mounts), 0)
        assert_equal(len(start.host_ports), 0)
        for key in ["layers", "mounts", "host_ports"]:
            assert_false(has_key(start, String(key)), msg=String(key))


def test_a_job_of_layers_alone_starts_with_an_empty_image() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    job.spec.image = None
    job.spec.layers = List[Layer]()
    job.spec.layers.append(host_layer("/opt/rootfs"))
    job.spec.command = List[String]()
    job.spec.command.append("/bin/run")
    var start = build_with(job, allocation, layered(allow_list(), True))
    assert_equal(start.image, "")
    assert_equal(len(start.command), 2)
    assert_equal(start.command[0], "/bin/run")
    assert_equal(start.command[1], "--fast")
    assert_equal(len(start.layers), 1)
    assert_equal(layers_text(start.layers), layers_text(job.spec.layers))


def test_a_layer_the_wire_refuses_is_unsendable_naming_the_code_and_field() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    job.spec.layers = List[Layer]()
    job.spec.layers.append(host_layer("/opt/../tools"))
    assert_equal(
        refused_with(job, allocation, layered(allow_list(), True)),
        Unsendable.invalid("invalid-job", "layers.path"),
    )


def test_a_job_requiring_a_provider_is_not_sent_to_a_host_that_does_not_report_it() raises:
    var made = records()
    var plain = made[0].copy()
    var allocation = made[1].copy()
    var names = List[String]()
    names.append("cache")
    names.append("tierstore")
    var both = provided(plain, names)

    var none = layered(allow_list(), True)
    assert_equal(
        refused_with(both, allocation, none),
        Unsendable.mount_provider_not_reported(mount_provider_key("cache")),
    )
    var other = layered(allow_list(), True)
    other.mount_providers.append(mount_provider_key("other"))
    other.mount_providers.append(mount_provider_key("tierstore"))
    assert_equal(
        refused_with(both, allocation, other),
        Unsendable.mount_provider_not_reported(mount_provider_key("cache")),
    )
    var one = layered(allow_list(), True)
    one.mount_providers.append(mount_provider_key("cache"))
    assert_equal(
        refused_with(both, allocation, one),
        Unsendable.mount_provider_not_reported(mount_provider_key("tierstore")),
    )
    var every = layered(allow_list(), True)
    every.mount_providers.append(mount_provider_key("cache"))
    every.mount_providers.append(mount_provider_key("tierstore"))
    var start = build_with(both, allocation, every)
    var expected = List[Layer]()
    expected.append(Layer.from_provider("cache", "trees/0123"))
    expected.append(Layer.from_provider("tierstore", "trees/0123"))
    assert_equal(layers_text(start.layers), layers_text(expected))
    _ = build_with(plain, allocation, layered(allow_list(), True))
    var only_one = layered(allow_list(), True)
    only_one.mount_providers.append(mount_provider_key("tierstore"))
    _ = build_with(plain, allocation, only_one)
    assert_equal(
        String(Unsendable.mount_provider_not_reported(mount_provider_key("cache"))),
        "the job requires mount-provider.cache and the host does not report it",
    )


def test_a_start_carries_the_xcode_build_its_job_names() raises:
    var made = records()
    var plain = made[0].copy()
    var allocation = made[1].copy()
    var host = context(allow_list())
    host.xcodes.append("16C5032a")
    host.xcodes.append("16E140")
    var start = build_with(with_xcode(plain, "16E140"), allocation, host)
    assert_equal(start.xcode.value(), "16E140")
    var other = build_with(with_xcode(plain, "16C5032a"), allocation, host)
    assert_equal(other.xcode.value(), "16C5032a")
    assert_false(Bool(build_with(plain, allocation, host).xcode))
    assert_false(Bool(build_with(plain, allocation, context(allow_list())).xcode))


def test_a_job_naming_an_xcode_is_not_sent_to_a_host_that_does_not_list_it() raises:
    var made = records()
    var plain = made[0].copy()
    var allocation = made[1].copy()
    var named = with_xcode(plain, "16E140")
    var refusal = Unsendable.xcode_not_reported("16E140")
    assert_equal(refused_with(named, allocation, context(allow_list())), refusal)
    var others = context(allow_list())
    others.xcodes.append("16C5032a")
    others.xcodes.append("15F31d")
    assert_equal(refused_with(named, allocation, others), refusal)
    assert_equal(
        String(refusal),
        "the job requires Xcode 16E140 and the host does not report it",
    )
    var bad = with_xcode(plain, "16E 140")
    var lists = context(allow_list())
    lists.xcodes.append("16E 140")
    assert_equal(
        refused_with(bad, allocation, lists),
        Unsendable.invalid("invalid-job", "xcode"),
    )


def main() raises:
    test_a_start_carries_the_job_and_what_its_allocation_booked()
    test_a_start_carries_the_time_the_job_was_placed_in_milliseconds()
    test_a_start_the_wire_cannot_carry_says_why()
    test_a_host_job_start_carries_its_isolation_and_goes_only_to_a_host_that_reports_host_jobs()
    test_a_whole_host_start_books_the_hosts_shape_and_the_allocations_wall_limit()
    test_a_start_carries_the_layers_mounts_and_host_ports_as_the_record_holds_them()
    test_a_job_with_any_rootfs_field_is_not_sent_to_a_host_without_layered_rootfs()
    test_a_job_without_rootfs_fields_starts_on_any_host_with_none_of_their_keys()
    test_a_job_of_layers_alone_starts_with_an_empty_image()
    test_a_layer_the_wire_refuses_is_unsendable_naming_the_code_and_field()
    test_a_job_requiring_a_provider_is_not_sent_to_a_host_that_does_not_report_it()
    test_a_start_carries_the_xcode_build_its_job_names()
    test_a_job_naming_an_xcode_is_not_sent_to_a_host_that_does_not_list_it()
    print("test_start: PASS")
