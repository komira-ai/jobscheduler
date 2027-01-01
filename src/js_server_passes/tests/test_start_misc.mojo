# =============================================================================
# test_start_misc.mojo: the capability `fuse-device` of a job and the open files
# an allocation is charged, as a start carries them.
#
# The port of crates/js-lease-server/src/job_start_fuse_tests.rs
# (`a_job_that_asked_for_the_device_alone_starts_with_fuse_device_and_never_fuse`)
# and job_start_open_files_tests.rs
# (`a_start_carries_the_open_files_its_allocation_is_charged`).
#
# Differences from the Rust tests: the keys of the wire form are looked up in
# the start's JSON text.
# Catches: the device request dropped between the tables and the wire (the job
# would run without `/dev/fuse`), the device-only request sent as the
# capability mode, and a device given to every job; a charge booked by the
# store and never told to the host, which would hold the job to its slot's
# share.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import FLAG_SET, FUSE_DEVICE, FUSE_JOBS
from js_jobs import Booked
from js_wire import Isolation

from js_server_passes.testing_start import allow_list, build, has_key, records


def test_a_job_that_asked_for_the_device_alone_starts_with_fuse_device_and_never_fuse() raises:
    var made = records()
    var job = made[0].copy()
    _ = job.spec.constraints.capabilities.insert(String(FUSE_DEVICE), String(FLAG_SET))
    var start = build(job, made[1], allow_list())
    assert_true(start.fuse_device)
    assert_false(start.fuse)
    assert_true(start.isolation == Isolation.Contained)
    start.validate()
    assert_true(start.encode().find('"fuse_device":true').or_else(-1) >= 0)
    assert_false(has_key(start, "fuse"))

    var plain = records()
    var unasked = build(plain[0], plain[1], allow_list())
    assert_false(unasked.fuse_device)
    assert_false(unasked.fuse)

    var other = records()
    var holder = other[0].copy()
    _ = holder.spec.constraints.capabilities.insert(String(FUSE_JOBS), String(FLAG_SET))
    var mode = build(holder, other[1], allow_list())
    assert_false(mode.fuse_device)
    assert_false(mode.fuse)


def test_a_start_carries_the_open_files_its_allocation_is_charged() raises:
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    allocation.booked = Booked.shape(500, UInt64(1) << 20, 0, 0, 16_384)
    var start = build(job, allocation, allow_list())
    assert_equal(start.booked.open_files.value(), UInt64(16_384))
    allocation.booked = Booked.shape(500, UInt64(1) << 20, 0, 0, 0)
    var none = build(job, allocation, allow_list())
    assert_false(Bool(none.booked.open_files))


def main() raises:
    test_a_job_that_asked_for_the_device_alone_starts_with_fuse_device_and_never_fuse()
    test_a_start_carries_the_open_files_its_allocation_is_charged()
    print("test_start_misc: PASS")
