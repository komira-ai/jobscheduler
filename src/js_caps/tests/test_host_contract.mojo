# =============================================================================
# test_host_contract.mojo: the check a pool makes of the capabilities a host
# reports at admission (`HostContract.check`).
#
# The ported unit tests of crates/js-caps/src/host.rs (a `#[cfg(test)]` module
# of that file): the_first_breach_decides,
# a_pool_without_gpus_needs_no_toolkit. The rest tests the keys and the
# mount-provider helpers of that file, and the messages of `Breach`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    Breach,
    COMPRESSOR,
    EXEC,
    FLAG_SET,
    GPU_TOOLKIT,
    HostContract,
    RUNTIME,
    TextMap,
    detected_keys,
    is_mount_provider_key,
    mount_provider_key,
)
from js_types import ExecMode


def _report(items: List[String]) -> TextMap:
    """The report whose entries `items` spell: key, value, key, value, ..."""
    var out = TextMap()
    var i = 0
    while i + 1 < len(items):
        _ = out.insert(items[i].copy(), items[i + 1].copy())
        i += 2
    return out^


def _check(pool: HostContract, report: TextMap) -> Optional[Breach]:
    """The breach `pool.check(report)` raises, or None when it passes."""
    try:
        pool.check(report)
    except e:
        return Optional[Breach](e^)
    return None


def _is(found: Optional[Breach], want: Breach) -> Bool:
    """Whether `found` holds the breach `want`."""
    return Bool(found) and found.value() == want


def test_the_first_breach_decides() raises:
    var pool = HostContract(ExecMode.Container, True)
    var whole: List[String] = [
        "runtime", "container", "exec", "container", "gpu-toolkit", "true",
    ]
    assert_false(Bool(_check(pool, _report(whole))))

    var none = _report([])
    assert_true(_is(_check(pool, none), Breach.Missing(String(RUNTIME))))

    var other_exec = _report(["runtime", "container", "exec", "sandbox-exec"])
    var breach = Breach.Mismatch(String(EXEC))
    assert_true(_is(_check(pool, other_exec), breach))
    assert_equal(breach.field(), "exec")

    var other_runtime = _report(["runtime", "sandbox-exec", "gpu-toolkit", "true"])
    breach = Breach.Mismatch(String(RUNTIME))
    assert_true(_is(_check(pool, other_runtime), breach))
    assert_equal(breach.field(), "runtime")

    var no_toolkit = _report(["runtime", "container", "exec", "container"])
    breach = Breach.Missing(String(GPU_TOOLKIT))
    assert_true(_is(_check(pool, no_toolkit), breach))
    assert_true("gpu-toolkit" in String(breach))
    assert_equal(breach.field(), "gpu-toolkit")
    var said = String(Breach.Mismatch(String(RUNTIME)))
    assert_true("another execution mode" in said)
    var unset = _report(["runtime", "container", "gpu-toolkit", "false"])
    assert_true(_is(_check(pool, unset), breach))


def test_a_pool_without_gpus_needs_no_toolkit() raises:
    var pool = HostContract(ExecMode.SandboxExec, False)
    var mac = _report(["runtime", "sandbox-exec"])
    assert_false(Bool(_check(pool, mac)))
    var container = _report(["runtime", "container"])
    assert_true(_is(_check(pool, container), Breach.Mismatch(String(RUNTIME))))


def test_a_breach_writes_the_rust_messages() raises:
    assert_equal(
        String(Breach.Missing(String(RUNTIME))),
        "the host contract needs the capability runtime",
    )
    assert_equal(
        String(Breach.Mismatch(String(EXEC))),
        "the capability exec names another execution mode than the pool's",
    )
    assert_true(Breach.Missing(String(EXEC)).is_missing())
    assert_false(Breach.Missing(String(EXEC)).is_mismatch())
    assert_true(Breach.Mismatch(String(EXEC)).is_mismatch())
    assert_false(Breach.Missing(String(EXEC)) == Breach.Mismatch(String(EXEC)))
    assert_true(Breach.Missing(String(EXEC)) != Breach.Missing(String(RUNTIME)))


def test_the_contract_compares_by_mode_and_gpus() raises:
    assert_true(HostContract(ExecMode.Container, True) == HostContract(ExecMode.Container, True))
    assert_true(HostContract(ExecMode.Container, True) != HostContract(ExecMode.Container, False))
    assert_true(HostContract(ExecMode.Container, True) != HostContract(ExecMode.SandboxExec, True))


def test_a_mount_provider_key_helpers_agree_with_the_prefix() raises:
    assert_equal(mount_provider_key("a"), "mount-provider.a")
    assert_true(is_mount_provider_key(mount_provider_key("a")))
    assert_false(is_mount_provider_key("mount-provider."))
    assert_equal(String(FLAG_SET), "true")
    assert_equal(String(COMPRESSOR), "compressor")
    assert_equal(len(detected_keys()), 27)


def main() raises:
    test_the_first_breach_decides()
    test_a_pool_without_gpus_needs_no_toolkit()
    test_a_breach_writes_the_rust_messages()
    test_the_contract_compares_by_mode_and_gpus()
    test_a_mount_provider_key_helpers_agree_with_the_prefix()
    print("test_host_contract: PASS")
