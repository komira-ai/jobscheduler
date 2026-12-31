# =============================================================================
# test_walker.mojo: a queued job as a walk offers it to the engine, the
# scheduler's request for it, what it requires of a host's capabilities and the
# scheduler's booking of its allocation.
#
# The port of the behaviour of crates/js-sched-placer/src/jobs_walker.rs and
# jobs_request.rs. Rust has no test of either file on its own: jobs_matches_tests.rs,
# jobs_vm_tests.rs, jobs_os_version_tests.rs, jobs_xcode_tests.rs and the curve and
# memory tests reach them through a placement pass of an `Engine`, which is not
# ported here. The tests below assert the figures those tests read.
#
# Differences from the Rust tests: these are new tests of the same behaviour,
# built from the job tables and no scheduler; `walker` is given the `PlaceLog`
# its warning is said to.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, DeclaredPort, Exclusion, Isolation, JobRecord, Needs, NetworkPolicy, Placement, VmJob
from js_placer.log import PlaceLog
from js_placer.map import booking as map_booking, needs_of
from js_placer.memory_room import FOR_LIFE_MS
from js_placer.testing import Tables, host, spec_of
from js_placer.sizes_profile_ahead import FLAT_TERM_MS
from js_placer.walker import (
    JOB_TERM,
    Decided,
    booking,
    job_capabilities,
    job_network,
    job_request,
    providers_of,
    walker,
)
from js_sched import Prediction
from js_sizing import JobCurve
from js_types import CpuBasis, ExecMode, JobId, JobNetwork, Resources, VmImage
from js_types.sched import FarmTime, LeaseKind, Qos, WorkKey
from js_types.sched import Resources as SchedResources
from js_placer.curve_room_book import Shaped
from js_state import StoreTime

comptime GIB: UInt64 = 1 << 30


def _resources(cpu: UInt64, memory: UInt64) raises -> Resources:
    return Resources.new(cpu, memory, 0, Optional[String]()).with_disk_bytes(3 * GIB).with_open_files(40)


def _job(tables: Tables, id: String) raises -> JobRecord:
    return tables.submit_with(id, spec_of(Needs.shape(_resources(1500, 2 * GIB)), 90))


# Asserts a queued job of a share is a walker with the figures the walk reads: its
# id, its isolation, the hosts its bars keep it off, the request that names it,
# what it books, the network it asks for, its host ports sorted and each once, its
# mount providers, its wall limit, the prediction that charges it and the figures
# the curve rules fill in after. Catches a figure of the booking left out, host
# ports in the order declared, a wall limit in the wrong unit and a walker that
# starts with a curve.
def test_a_queued_job_of_a_share_is_a_walker_with_the_figures_the_walk_reads() raises:
    var tables = Tables()
    var plain = _job(tables, "job-a")
    var spec = plain.spec.copy()
    spec.constraints.isolation = Isolation.Host
    spec.network = NetworkPolicy.Open
    spec.ports.append(DeclaredPort(9000, 80))
    spec.ports.append(DeclaredPort(8000, 80))
    spec.ports.append(DeclaredPort(8000, 81))
    var job = tables.submit_with("job-b", spec^)
    var log = PlaceLog.capturing()
    var found = walker(job, FarmTime.from_millis(1_000), log)
    assert_true(Bool(found))
    var w = found.value().copy()
    assert_equal(w.job.as_str(), "job-b")
    assert_true(w.host_isolation)
    assert_equal(len(w.barred), 0)
    assert_true(w.request == job_request(job, _resources(1500, 2 * GIB)))
    assert_true(w.request.key == WorkKey.new(String("job"), String("job-b")))
    assert_true(w.booked == Booked.shape(1500, 2 * GIB, 3 * GIB, 0, 40))
    assert_true(w.network == JobNetwork.Open)
    assert_equal(len(w.host_ports), 2)
    assert_equal(w.host_ports[0], UInt16(8000))
    assert_equal(w.host_ports[1], UInt16(9000))
    assert_equal(len(w.providers), 0)
    assert_equal(w.wall_ns, UInt64(90_000_000_000))
    assert_true(w.charge == Prediction(cpu_millis=1500, memory_bytes=2 * GIB, cold=False, life_minutes=1))
    assert_false(Bool(w.curve))
    assert_equal(w.cpu_flat, UInt64(1500))
    assert_false(w.cpu_named)
    assert_true(w.memory.is_empty())
    assert_false(Bool(w.class_))
    assert_true(w.cpu_basis == CpuBasis.NoProfile())
    assert_false(Bool(w.kind_curve))
    assert_equal(len(log.lines()), 0)
    var contained = walker(plain, FarmTime.from_millis(1_000), log).value().copy()
    assert_false(contained.host_isolation)
    assert_true(contained.network == JobNetwork.None_)
    assert_equal(contained.wall_ns, UInt64(90_000_000_000))


# Asserts a job that books the whole host is no walker, and neither is one whose
# constraints are no platform requirements: the second is said to the log as a
# warning that names the job and the error. Catches a whole-host job walked as a
# share and a refused constraint walked with no request or said to nobody.
def test_a_whole_host_job_and_a_job_with_no_platform_requirements_are_no_walker() raises:
    var tables = Tables()
    var log = PlaceLog.capturing()
    var whole = tables.submit_with("job-whole", spec_of(Needs.whole_host(), 600))
    assert_false(Bool(walker(whole, FarmTime.from_millis(1_000), log)))
    assert_equal(len(log.lines()), 0)
    var odd = _job(tables, "job-odd")
    var spec = odd.spec.copy()
    _ = spec.constraints.capabilities.insert(String("no-such-key"), String("1"))
    var refused = tables.submit_with("job-refused", spec^)
    assert_false(Bool(walker(refused, FarmTime.from_millis(1_000), log)))
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_true(lines[0].startswith(" WARN a queued job's constraints are no platform requirements; it is not placed job=job-refused error="))


# Asserts the hosts a job's bars keep it off at the walk's time are the walker's
# barred hosts: a bar until a time keeps it off until then and no longer, a bar for
# life keeps it off for ever, and a back-off keeps a job of a share off no host.
# Catches a bar that outlives its end and a back-off that bars.
def test_a_walker_is_barred_from_the_hosts_its_bars_keep_it_off_at_the_walks_time() raises:
    var tables = Tables()
    var job = _job(tables, "job-bar")
    _ = job.prepare_bars.insert(host("a"), Exclusion.until(StoreTime(2_000_000_000)))
    _ = job.prepare_bars.insert(host("b"), Exclusion.for_life())
    _ = job.prepare_bars.insert(host("c"), Exclusion.backoff(StoreTime(9_000_000_000)))
    var log = PlaceLog.silent()
    var early = walker(job, FarmTime.from_millis(1_000), log).value().copy()
    assert_equal(len(early.barred), 2)
    assert_equal(early.barred[0].as_str(), "a")
    assert_equal(early.barred[1].as_str(), "b")
    var late = walker(job, FarmTime.from_millis(2_000), log).value().copy()
    assert_equal(len(late.barred), 1)
    assert_equal(late.barred[0].as_str(), "b")


# Asserts the CPU a walker is read by: what it named for its life when it named its
# CPU, else its class's curve at age 0 when it has one, else its flat figure for
# the first 62 s. Catches a named CPU read by its curve and a flat figure held for
# its life.
def test_a_walkers_cpu_term_is_its_named_figure_for_life_its_curve_or_its_flat_figure_for_62_s() raises:
    var tables = Tables()
    var job = _job(tables, "job-a")
    var w = walker(job, FarmTime.from_millis(0), PlaceLog.silent()).value().copy()
    assert_true(w.cpu_term() == JobCurve.held(1500, FLAT_TERM_MS))
    w.curve = Optional[Shaped](Shaped(JobCurve.held(700, 4_000)))
    assert_true(w.cpu_term() == JobCurve.held(700, 4_000))
    w.cpu_named = True
    assert_true(w.cpu_term() == JobCurve.held(1500, FOR_LIFE_MS))
    w.curve = Optional[Shaped]()
    assert_true(w.cpu_term() == JobCurve.held(1500, FOR_LIFE_MS))
    assert_equal(FLAT_TERM_MS, UInt64(62_000))


# Asserts the scheduler's request for a job: named by its id, at batch urgency,
# an action lease that books the resources, needing what its capabilities need,
# not hermetic, not cached and not for a whole worker, with no pin; and for a job
# that runs in a VM, a vm lease that books one VM slot besides and needs the image.
# Catches a request of the wrong kind, a hermetic request and a VM job that books
# no slot.
def test_the_request_of_a_job_is_an_action_lease_and_of_a_vm_job_a_vm_lease_with_a_slot() raises:
    var tables = Tables()
    var job = _job(tables, "job-a")
    var resources = _resources(1500, 2 * GIB)
    var request = job_request(job, resources)
    assert_true(request.key == WorkKey.new(String("job"), String("job-a")))
    assert_true(request.qos == Qos.Batch())
    assert_true(request.kind == LeaseKind.Action)
    assert_true(request.resources == map_booking(resources))
    assert_true(request.needs == needs_of(job_capabilities(job), resources))
    assert_false(request.hermetic)
    assert_true(request.do_not_cache)
    assert_false(request.whole_worker)
    assert_false(Bool(request.pin))
    var spec = job.spec.copy()
    spec.vm = Optional[VmJob](VmJob(image=VmImage.parse(String("guest@sha256:") + "b" * 64), outputs=List[String]()))
    var vm_job = tables.submit_with("job-vm", spec^)
    var vm = job_request(vm_job, resources)
    assert_true(vm.kind == LeaseKind.Vm)
    assert_true(vm.resources == map_booking(resources).with_vms(1))
    assert_true(vm.needs == needs_of(job_capabilities(vm_job), resources))
    assert_false(vm.needs == request.needs)


# Asserts what a job requires of a host's capabilities: its constraints'
# capabilities with its os, arch and exec when it names them, and the image of a VM
# job under `vm.image`; and that what it names overrides a capability of the same
# key. Catches a name left out and one that does not override.
def test_a_jobs_capabilities_are_its_constraints_with_its_os_arch_exec_and_vm_image() raises:
    var tables = Tables()
    var job = _job(tables, "job-a")
    assert_equal(len(job_capabilities(job)), 0)
    var spec = job.spec.copy()
    _ = spec.constraints.capabilities.insert(String("os"), String("windows"))
    _ = spec.constraints.capabilities.insert(String("xcode"), String("15"))
    spec.constraints.os = Optional[String]("linux")
    spec.constraints.arch = Optional[String]("x86_64")
    spec.constraints.exec = Optional[ExecMode](ExecMode.Container)
    var image = VmImage.parse(String("guest@sha256:") + "c" * 64)
    spec.vm = Optional[VmJob](VmJob(image=image.copy(), outputs=List[String]()))
    var named = tables.submit_with("job-named", spec^)
    var caps = job_capabilities(named)
    assert_equal(len(caps), 5)
    assert_equal(caps.get(String("os")).value(), "linux")
    assert_equal(caps.get(String("arch")).value(), "x86_64")
    assert_equal(caps.get(String("exec")).value(), "container")
    assert_equal(caps.get(String("xcode")).value(), "15")
    assert_equal(caps.get(String("vm.image")).value(), image.as_str())


# Asserts the mount providers a job requires are the names of its
# `mount-provider.<name>` capabilities, sorted, with the prefix taken off, and that
# a key of the prefix alone or of another key is no provider. Catches a prefix left
# on, a bare prefix counted and an unsorted list.
def test_the_mount_providers_of_a_job_are_the_names_in_its_mount_provider_capabilities() raises:
    var tables = Tables()
    var job = _job(tables, "job-a")
    assert_equal(len(providers_of(job)), 0)
    var spec = job.spec.copy()
    _ = spec.constraints.capabilities.insert(String("mount-provider.zeta"), String("up"))
    _ = spec.constraints.capabilities.insert(String("mount-provider.alpha"), String("up"))
    _ = spec.constraints.capabilities.insert(String("mount-provider."), String("up"))
    _ = spec.constraints.capabilities.insert(String("mount-providers"), String("up"))
    var named = tables.submit_with("job-named", spec^)
    var found = providers_of(named)
    assert_equal(len(found), 2)
    assert_equal(found[0], "alpha")
    assert_equal(found[1], "zeta")


# Asserts the scheduler's booking of an allocation: a share is its CPU, memory,
# GPUs and disk (no open files) and not the whole host; the whole host books
# nothing and says it is whole. Catches open files booked, a disk left out and a
# whole host that books resources.
def test_the_booking_of_a_share_is_its_cpu_memory_gpus_and_disk_and_of_a_whole_host_nothing() raises:
    var share = booking(Booked.shape(1500, 2 * GIB, 3 * GIB, 2, 40))
    assert_true(share[0] == SchedResources.new(1500, 2 * GIB).with_gpus(2).with_disk_bytes(3 * GIB))
    assert_false(share[1])
    var whole = booking(Booked.whole_host())
    assert_true(whole[0] == SchedResources.new(0, 0))
    assert_true(whole[1])


# Asserts the network level a policy asks for, the term of the leases the engine
# places for jobs, and that a decided placement keeps what it was given. Catches
# policies swapped and a term the registry's leases would share.
def test_a_policy_asks_for_its_network_level_and_a_decided_placement_keeps_its_parts() raises:
    assert_true(job_network(NetworkPolicy.Nothing) == JobNetwork.None_)
    assert_true(job_network(NetworkPolicy.AllowList) == JobNetwork.AllowList)
    assert_true(job_network(NetworkPolicy.Open) == JobNetwork.Open)
    assert_equal(JOB_TERM, UInt64(2))
    var tables = Tables()
    var placement = Placement()
    placement.wall_limit_secs = Optional[UInt64](30)
    var decided = Decided(JobId.parse("job-a"), host("a"), Booked.shape(1000, GIB, 0, 0, 0), placement^)
    assert_equal(decided.job.as_str(), "job-a")
    assert_equal(decided.host.as_str(), "a")
    assert_true(decided.booked == Booked.shape(1000, GIB, 0, 0, 0))
    assert_equal(decided.placement.wall_limit_secs.value(), UInt64(30))


def main() raises:
    test_a_queued_job_of_a_share_is_a_walker_with_the_figures_the_walk_reads()
    test_a_whole_host_job_and_a_job_with_no_platform_requirements_are_no_walker()
    test_a_walker_is_barred_from_the_hosts_its_bars_keep_it_off_at_the_walks_time()
    test_a_walkers_cpu_term_is_its_named_figure_for_life_its_curve_or_its_flat_figure_for_62_s()
    test_the_request_of_a_job_is_an_action_lease_and_of_a_vm_job_a_vm_lease_with_a_slot()
    test_a_jobs_capabilities_are_its_constraints_with_its_os_arch_exec_and_vm_image()
    test_the_mount_providers_of_a_job_are_the_names_in_its_mount_provider_capabilities()
    test_the_booking_of_a_share_is_its_cpu_memory_gpus_and_disk_and_of_a_whole_host_nothing()
    test_a_policy_asks_for_its_network_level_and_a_decided_placement_keeps_its_parts()
    print("test_walker: PASS")
