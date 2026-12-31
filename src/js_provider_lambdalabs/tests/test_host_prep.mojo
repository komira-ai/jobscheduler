# =============================================================================
# test_host_prep.mojo: the steps that prepare Lambda's stock image: against
# the golden files, at the size bounds and at the edge of the disk.
#
# The port of the step tests of crates/js-provider-lambdalabs/tests/offline/
# host_prep.rs, through `host.steps` (the pure function the provider's
# `host_prep` calls; the call through a provider is in
# test_provider_catalog.mojo): the_default_steps_match_their_golden_file,
# the_scratch_mount_is_persisted_in_fstab, the_configured_size_is_the_only_
# difference and a_disk_that_cannot_hold_the_image_and_the_reserve_gets_a_
# logged_failure. The size and region bounds of that Rust file are in
# test_config.mojo. The shown form of the steps is Rust's `Debug` of a
# `Vec<String>`, one argument list per line, as the golden files hold it.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import BootStep
from js_types._debug import debug_quoted

from js_provider_lambdalabs.config import DEFAULT_SCRATCH_GIB
from js_provider_lambdalabs.host import DISK_RESERVE_GIB, SCRATCH_IMAGE, steps

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _GIB: UInt64 = 1 << 30


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _shown(plan: List[BootStep]) raises -> String:
    """The steps, one argument list per line. Every step must be a program
    run: a step of any other kind would be a secret or a download, and these
    have neither."""
    var out = String("")
    for step in plan:
        if not step.is_run():
            raise Error("not a run step: " + String(step))
        out += "["
        for i in range(len(step.args)):
            if i > 0:
                out += ", "
            out += debug_quoted(step.args[i])
        out += "]\n"
    return out^


def _lines(text: String) -> List[String]:
    var out = List[String]()
    for line in text.split("\n"):
        if line.byte_length() > 0:
            out.append(String(line))
    return out^


def _at(lines: List[String], start: String) raises -> Int:
    """The place of the first line that starts with `start`."""
    for i in range(len(lines)):
        if lines[i].startswith(start):
            return i
    raise Error("no line starts with " + start)


def test_the_default_steps_match_their_golden_file() raises:
    """The whole list for the default size on a roomy disk: the driver and
    container checks first, then the image made, formatted and mounted on the
    loop device with `nodev,nosuid,noatime`, then the mount root closed to
    others. A change is a change to the golden file."""
    assert_equal(DEFAULT_SCRATCH_GIB, 200)
    assert_equal(_shown(steps(DEFAULT_SCRATCH_GIB, 512 * _GIB)), _fixture("host_prep_default.txt"))


def test_the_scratch_mount_is_persisted_in_fstab() raises:
    """The mount is written to `/etc/fstab` with `nofail`, after the file
    system is made and before the mount step, so that the scratch file system
    is there again after a reboot."""
    var lines = _lines(_shown(steps(DEFAULT_SCRATCH_GIB, 512 * _GIB)))
    var line = (
        '["sed", "-i", "-e", "$a /var/lib/js-agent/scratch.img /var/lib/js-agent/scratch ext4'
        ' loop,nodev,nosuid,noatime,nofail 0 0", "/etc/fstab"]'
    )
    assert_equal(lines[_at(lines, '["sed"')], line)
    assert_true(_at(lines, '["mkfs.ext4"') < _at(lines, '["sed"'))
    assert_true(_at(lines, '["sed"') < _at(lines, '["mount"'))
    assert_equal(String(SCRATCH_IMAGE), "/var/lib/js-agent/scratch.img")


def test_the_configured_size_is_the_only_difference() raises:
    """A 300 GiB scratch size reaches the allocation, and nothing else in the
    list changes."""
    var wanted = _fixture("host_prep_default.txt").replace("200G", "300G")
    assert_equal(_shown(steps(UInt32(300), 512 * _GIB)), wanted)


def test_a_disk_that_cannot_hold_the_image_and_the_reserve_gets_a_logged_failure() raises:
    """A disk of exactly the scratch size plus the reserve gets the nine full
    steps; one GiB less gets the two of the failure, and those are the golden
    file; one byte short of the edge is a GiB short, as sizes round down."""
    var needed = UInt64(DEFAULT_SCRATCH_GIB) + UInt64(DISK_RESERVE_GIB)
    assert_equal(DISK_RESERVE_GIB, 50)
    assert_equal(len(steps(DEFAULT_SCRATCH_GIB, needed * _GIB)), 9)
    assert_equal(len(steps(DEFAULT_SCRATCH_GIB, (needed - 1) * _GIB)), 2)
    assert_equal(_shown(steps(DEFAULT_SCRATCH_GIB, UInt64(240) * _GIB)), _fixture("host_prep_small_disk.txt"))
    assert_equal(len(steps(DEFAULT_SCRATCH_GIB, needed * _GIB - 1)), 2)
    assert_equal(len(steps(DEFAULT_SCRATCH_GIB, 0)), 2)


def test_every_step_is_a_program_run() raises:
    """Every step of the full list and of the failure is a program run with
    arguments: none is a secret file or a download."""
    for step in steps(DEFAULT_SCRATCH_GIB, 512 * _GIB):
        assert_true(step.is_run())
        assert_true(len(step.args) > 0)
    for step in steps(DEFAULT_SCRATCH_GIB, UInt64(240) * _GIB):
        assert_true(step.is_run())


def main() raises:
    test_the_default_steps_match_their_golden_file()
    test_the_scratch_mount_is_persisted_in_fstab()
    test_the_configured_size_is_the_only_difference()
    test_a_disk_that_cannot_hold_the_image_and_the_reserve_gets_a_logged_failure()
    test_every_step_is_a_program_run()
    print("test_host_prep: PASS")
